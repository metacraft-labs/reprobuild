## The M69 Phase-A system-scope profile model + parser.
##
## Per the M69 phasing, Phase A's `repro infra apply` operates on a
## hand-authored `system.nim` profile — exactly as M63 applied a
## home profile before M61-style profile-editing existed. The
## `repro system add/remove/list/...` profile-editing family is
## deferred to a later phase.
##
## The profile is a small declarative format: one resource per
## stanza, `kind { key = value ... }`. It is parsed by a PURE
## function (`parseSystemProfile`) so the parser is unit-tested
## cross-platform. Each parsed `SystemResource` maps to exactly one
## typed `PrivilegedOperation` (the M81 closed set, extended by M69).
##
## Phase A supports the four Windows system-scope resources; Phase B
## adds the fifth, `windows.vsInstaller`:
##
##   windows.registryValue { key=... name=... kind=... value=... }
##   windows.optionalFeature { name=... }
##   windows.capability { name=... }
##   windows.service { name=... startType=... state=... }
##   windows.vsInstaller { edition=... channel=... installPath=...
##                         workloads=[...] components=[...] strict=... }
##
## `fs.systemFile`, `env.systemVariable`, the POSIX surface, and
## `macos.systemDefault` are deferred — the parser rejects them with a
## clear "deferred to a later phase" diagnostic.

import std/[algorithm, net, sets, strutils, tables]

import repro_elevation
import repro_core/system_file_holding
import repro_dsl_stdlib/packages/apt_closure

import ./errors
import ./service_floor
import ./systemd_syntax
from ./service_floor_v1 as floorV1 import nil
from ./service_floor_v2 as floorV2 import nil
from ./service_floor_v3 as floorV3 import nil

export service_floor.EServiceFloor, service_floor.ServiceFloorHardening,
  service_floor.FloorVersion, service_floor.WholeFloorException,
  service_floor.commandStoreObjects, service_floor.referencedStoreObjects,
  service_floor.storeObjectOf, service_floor.isSafeSecretComponent,
  service_floor.credentialServiceOf

const InfraAddonMutation {.strdefine: "reproAddonMutation".} = ""
  ## A falsifying build of the add-on's gates (``repro_addon/mutations``);
  ## "" in every product build. Read here because the floor is rendered by
  ## this module, below the add-on.

type
  SystemResourceKind* = enum
    srkWindowsRegistryValue = "windows.registryValue"
    srkWindowsOptionalFeature = "windows.optionalFeature"
    srkWindowsCapability = "windows.capability"
    srkWindowsService = "windows.service"
    srkWindowsScheduledTask = "windows.scheduledTask"
    srkWindowsVsInstaller = "windows.vsInstaller"
    srkWindowsFirewallRule = "windows.firewallRule"
    srkWindowsAcl = "windows.acl"
    srkMacosSystemDefault = "macos.systemDefault"
    srkSystemdSystemUnit = "systemd.systemUnit"
    srkLaunchdSystemDaemon = "launchd.systemDaemon"
    srkFsSystemFile = "fs.systemFile"
    srkFsSystemDirectory = "fs.systemDirectory"
    srkEnvSystemVariable = "env.systemVariable"
    srkPasswdUser = "passwd.user"
    srkOsTimezone = "os.timezone"
    srkOsHostname = "os.hostname"
    srkLinuxSysctl = "linux.sysctl"
    srkLinuxUdevRule = "linux.udevRule"
    srkLinuxPolkitRule = "linux.polkitRule"
    srkLinuxTmpfilesRule = "linux.tmpfilesRule"
    srkLinuxSudoersRule = "linux.sudoersRule"
    srkPasswdGroup = "passwd.group"
    srkLinuxNixDaemonSetting = "linux.nixDaemonSetting"
    srkSystemdSystemTimer = "systemd.systemTimer"
    srkLinuxFirewallRule = "linux.firewallRule"
    srkLinuxNixosSystemModule = "linux.nixosSystemModule"
    srkMacosDarwinSystemModule = "macos.darwinSystemModule"
    srkLinuxFhsSandbox = "linux.fhsSandbox"
    srkLinuxDpkgDiversion = "linux.dpkgDiversion"
    srkSystemdUnitState = "systemd.unitState"
    srkLinuxAddOnTool = "linux.addOnTool"
    srkSystemdSystemDropIn = "systemd.systemDropIn"
    srkLinuxSysusersEntry = "linux.sysusersEntry"
    srkLinuxNetworkLink = "linux.networkLink"

  StateDisposition* = enum
    ## What a conversion to ReproOS does with a declared state directory
    ## (ReproOS-Add-On-Mode §11.1 step 2).
    sdKeep = "keep"
      ## The directory is on a disk the conversion keeps: it is not
      ## copied, and is checked by digest before and after.
    sdCarry = "carry"
      ## Backed up before the conversion, restored before the service's
      ## first start on the converted host, and verified by digest.

  StateDirectoryDecl* = object
    ## One `stateDirectories` entry of a `systemd.systemUnit`, written
    ## `"<keep|carry>:<absolute path>"`.
    disposition*: StateDisposition
    path*: string

  ResourceDependency* = tuple[kind: string, name: string]
    ## A single `depends_on` edge: `"kind:name"` parsed into its two
    ## components. The match against another resource in the same
    ## profile uses `kind == $resource.kind` AND a kind-specific name
    ## comparison (`name == resource.<primary-name-field>`), so the
    ## syntax stays uniform across every resource kind.

  SystemResource* = object
    ## One declared system-scope resource. `address` is the stable
    ## plan call-site identity; it defaults to a derivation of the
    ## real-world target when the stanza omits an explicit `address`.
    ##
    ## `dependsOn` carries the user-declared dependency edges from the
    ## stanza's optional `depends_on = ["kind:name", ...]` attribute
    ## (M82 Phase B). The planner combines these EXPLICIT edges with
    ## IMPLICIT edges inferred from the shared
    ## `producer_consumer_map.ProducerConsumerMap` to build the apply
    ## dependency graph and topologically order the emitted plan.
    ## Empty seq is the common case — most resources have no declared
    ## dependencies.
    address*: string
    dependsOn*: seq[ResourceDependency]
    case kind*: SystemResourceKind
    of srkWindowsRegistryValue:
      regKey*: string                ## "HKLM\\..."
      regName*: string
      regValueKind*: SystemRegistryValueKind
      regValueLiteral*: string
    of srkWindowsOptionalFeature:
      featureName*: string
      featureEnabled*: bool          ## desired: enabled (default true)
    of srkWindowsCapability:
      capabilityName*: string
      capabilityInstalled*: bool     ## desired: installed (default true)
    of srkWindowsService:
      serviceName*: string
      serviceStartType*: string
      serviceRunning*: bool
      serviceDisplayName*: string
        ## Windows-System-Resources Phase B: optional service
        ## `DISPLAY_NAME`. Empty (default) means "derived from `name`"
        ## — the driver does NOT reconfigure the display name.
      serviceBinPath*: string
        ## Phase B: optional service `BINARY_PATH_NAME`. Empty
        ## (default) means "reuse the SCM's current `sc qc` value" —
        ## the driver does NOT reconfigure the binPath. A non-empty
        ## value drives `sc.exe config <name> binPath= "<value>"`.
      serviceRecoveryActions*: seq[WindowsServiceRecoverySpec]
        ## Phase B: optional failure-recovery policy. Empty seq
        ## (default) means "leave the SCM's failure policy untouched";
        ## a non-empty seq drives `sc.exe failure <name> actions= ...`.
        ## The driver consumes up to three (action, delayMs) slots in
        ## declaration order.
      serviceRecoveryResetSeconds*: int
        ## Phase B: optional failure-count reset window. `0` (default)
        ## means "do not emit `reset= ` to `sc.exe failure`"; a
        ## positive value drives `sc.exe failure <name> reset= <secs>`.
    of srkWindowsScheduledTask:
      ## Windows-System-Resources Phase C: a Task Scheduler entry.
      ## Identity is the fully-qualified `wstTaskName`; the schedule +
      ## principal + executable + enabled flag are observable live
      ## state. `wst*` field prefix avoids collisions with the
      ## `serviceX` / `sd*` / `sda*` families already in this object.
      wstTaskName*: string
      wstExecutable*: string
      wstArguments*: seq[string]
      wstWorkingDirectory*: string
      wstRunAsUser*: string
      wstRunWithHighestPrivileges*: bool
      wstSchedule*: ScheduledTaskScheduleSpec
        ## Discriminated trigger union — the `repro_elevation`
        ## `ScheduledTaskScheduleSpec` mirrors the front-end
        ## `repro_profile.types.ScheduleSpec` byte-for-byte (closed
        ## set of variants + lower-case wire tokens); the dep-inversion
        ## stays clean because `repro_elevation` does NOT import
        ## `repro_profile`.
      wstEnabled*: bool
    of srkWindowsVsInstaller:
      vsEdition*: string
      vsChannel*: string
      vsInstallPath*: string
      vsWorkloads*: seq[string]
      vsComponents*: seq[string]
      vsStrict*: bool
    of srkWindowsFirewallRule:
      fwName*: string
      fwDisplayName*: string
      fwProtocol*: string
      fwDirection*: string
      fwAction*: string
      fwLocalPort*: string
      fwEnabled*: bool
    of srkWindowsAcl:
      aclPath*: string
      aclOwner*: string
      aclEntries*: seq[string]
      aclInheritanceMode*: string         ## "" => "enabled"
    of srkMacosSystemDefault:
      sdDomain*: string
      sdKey*: string
      sdValueType*: string             ## `defaults` type flag, e.g. -string
      sdValueLiteral*: string
      sdRestartTarget*: string
    of srkSystemdSystemUnit:
      suName*: string                  ## unit file name, e.g. foo.service
      suContent*: string
      suEnabled*: bool                 ## desired: enabled --now (default true)
      suAptClosureLock*: string        ## a `package(apt)` closure lock, or ""
                                       ## (Add-On spec §8.3; `apt_closure`)
      suRestartHeld*: bool             ## `restartIfChanged = false` (§7.3)
      suCollision*: string
        ## Add-on mode's opt-in when a package already provides the unit
        ## (ReproOS-Add-On-Mode §4.3): "" (refuse), `dropIn` (write the
        ## content as a drop-in of the package's unit, so the package's
        ## unit stays visible) or `replace` (an /etc unit of the same name
        ## shadows the package's; recorded in the ledger). Outside add-on
        ## mode the field is carried and ignored.
      suDropInName*: string
        ## With `collision = dropIn`: the drop-in is
        ## `/etc/systemd/system/<unit>.d/50-repro-<dropInName>.conf`.
        ## Defaults to `addon`. One path segment of `[A-Za-z0-9._-]`.
      suStopHeld*: bool
        ## `stopOnRemoval = false` (ReproOS Add-On Mode §7.3): when the
        ## unit leaves the profile its file is removed but the running
        ## instance is left alone (it ends when it ends). Default: a
        ## removed unit is stopped first.
      suReloadIfChanged*: bool
        ## `reloadIfChanged = true` (§7.3): when only a resource the unit
        ## `depends_on` changed (its unit file, drop-ins and closure are
        ## unchanged), the running instance is reloaded (`ExecReload=`)
        ## instead of restarted.
      suExclusive*: bool
        ## `exclusive = true` (§7.3): two instances of this service must
        ## never run at once (a validator client signing with one key).
        ## The switch stops and confirms the old instance has exited
        ## before the new one starts, and refuses the apply
        ## (`EAddOnExclusiveOverlap`) when it cannot. A unit whose
        ## rendered file carries `X-Repro-Exclusive=true` is exclusive
        ## too, so an adopted hand-written unit can declare it.
      suHealthCheck*: string
        ## `healthCheck = "<check>"` (ReproOS-Add-On-Mode §7.5): what must
        ## hold after the add-on switch starts the unit, within the
        ## profile's `confirmTimeout`, for the generation to be committed;
        ## otherwise the switch reverts to the previous generation. One of
        ## `active`, `tcp:<loopback>:<port>`, `http://<loopback>:<port>/…`
        ## or `exec:/repro/store/…` (see `parseHealthCheck`). Outside
        ## add-on mode the field is carried and ignored.
      suCredentials*: seq[string]
        ## `credentials = ["<name>", ...]` (ReproOS-Add-On-Mode §10.3): the
        ## secrets this unit reads through systemd credentials. Each name
        ## must be declared by a `secrets.secretFile` of the unit's
        ## service (`credentialServiceOf`), and renders as
        ## `LoadCredential=<name>:/run/repro/secrets/<service>/<name>` in
        ## the unit's `[Service]` section (`renderedSystemUnitContent`), so
        ## the service reads it from `$CREDENTIALS_DIRECTORY` and its
        ## account never gets access to the shared directory.
      suHardening*: string
        ## `hardening = "serviceFloor"` (ReproOS-Add-On-Mode §10.1): the
        ## unit gets the hardening floor (`service_floor`). "" means the
        ## realisation's default: the floor on an add-on host (the parse
        ## with `addOnDefaults`, `applyAddOnServiceFloor`), none elsewhere.
      suFloorVersion*: string
        ## `floorVersion = "<n>"`: the floor version the unit was rendered
        ## with (`service_floor.FloorVersion` today). Written into every
        ## stored generation (`renderProfileText`); "" in a new profile and
        ## in a generation an engine before version 3 stored (1 or 2, which
        ## the add-on decides from the generation's ledger,
        ## `addon_apply.parseStoredUserProfile`). A new add-on profile
        ## cannot name an older version (spec §10.1, *Stored generations
        ## and floor versions*).
      suFloorExceptions*: seq[string]
        ## `floorExceptions = ["<Setting>: <reason>", ...]`: the floor
        ## settings this unit weakens, each with its reason (CONF-2);
        ## printed in every plan (`floorExceptionPlanLines`).
      suStateDirectories*: seq[StateDirectoryDecl]
        ## `stateDirectories = ["keep:/var/lib/x", "carry:/var/lib/y"]`
        ## (ReproOS-Add-On-Mode §11.1): the directories holding this
        ## service's state, and for each what a conversion to ReproOS does
        ## with it. Metadata only: nothing is rendered into the unit and
        ## no apply writes the directory (`parseStateDirectory`,
        ## `checkStateDirectories`).
    of srkLaunchdSystemDaemon:
      sdaLabel*: string
      sdaProgramArgs*: seq[string]
      sdaRunAtLoad*: bool
    of srkFsSystemFile:
      sfPath*: string
      sfContent*: string
      sfSourceUrl*: string
        ## External content source: URL fetched at apply time on the
        ## controller side. Empty when the file is content-inline or
        ## sourced from a local path. When non-empty, `sfSha256` MUST
        ## also be set (the validator enforces this).
      sfSha256*: string
        ## Lowercase 64-char hex BLAKE3 digest of the bytes the
        ## controller expects `sfSourceUrl` to serve. The driver
        ## compares the fetched bytes' digest against this string and
        ## raises `EProtocol` on mismatch BEFORE asking the broker to
        ## write.
      sfSourceLocal*: string
        ## External content source: path on the controller side
        ## re-read on every apply (so a between-step edit between two
        ## applies of the same plan lands).
        ##
        ## These three external-source fields are mutually exclusive
        ## with each other AND with `sfContent`: at most one of
        ## `sfContent` / `sfSourceUrl` / `sfSourceLocal` may be
        ## non-empty. The validator rejects an over-specified profile
        ## with `ESystemProfileInvalid`.
      sfCollision*: string
        ## Add-on mode's opt-in when a package owns the path
        ## (ReproOS-Add-On-Mode §4.3): "" (refuse) or `divert` (a local
        ## dpkg diversion sends the package's copy to `<path>.distrib`
        ## first, recorded and undone on removal). Outside add-on mode the
        ## field is carried and ignored.
      sfMode*: string
        ## The file's exact permission bits, four octal digits (`0640`);
        ## "" keeps the replaced regular file's bits, else 0644. Never a
        ## setuid, setgid or sticky bit, never writable by others
        ## (`repro_core/system_file_holding`).
      sfGroup*: string
        ## The owning group's name (`root:<group>`); "" means `root:root`.
        ## Resolved to a gid by the driver when it writes the file.
      sfForm*: string
        ## `link`, `copy` or "": how a ReproOS add-on host materialises
        ## the file (ReproOS-Add-On-Mode §7.2 step 5). A file declaring
        ## `sfMode` or `sfGroup` is a copy; elsewhere carried and ignored.
    of srkFsSystemDirectory:
      dirPath*: string
      dirAclPresent*: bool                ## false => ACL is unmanaged
      dirAclOwner*: string                ## "" leaves ownership unchanged
      dirAclEntries*: seq[string]         ## icacls /grant-form ACE specs
      dirAclInheritance*: string          ## "" => "enabled"
    of srkEnvSystemVariable:
      evName*: string
      evContribution*: seq[string]
      evIsPathList*: bool              ## PATH-list contribution semantics
    of srkPasswdUser:
      puName*: string
      puHome*: string
      puShell*: string
      puGroups*: seq[string]
    of srkOsTimezone:
      tzIana*: string
    of srkOsHostname:
      hostnameName*: string
    of srkLinuxSysctl:
      sysctlKey*: string
      sysctlValue*: string
      sysctlFilename*: string             ## "" => auto-derived
    of srkLinuxUdevRule:
      udevName*: string                   ## basename, must end `.rules`
      udevContent*: string
    of srkLinuxPolkitRule:
      polkitName*: string                 ## basename, must end `.rules`
      polkitContent*: string
    of srkLinuxTmpfilesRule:
      tmpfilesName*: string               ## basename, must end `.conf`
      tmpfilesContent*: string
      tmpfilesApplyNow*: bool             ## `systemd-tmpfiles --create` now
    of srkLinuxSudoersRule:
      sudoersName*: string                ## basename, no extension
      sudoersContent*: string
    of srkPasswdGroup:
      pgName*: string                     ## group name
      pgGid*: string                      ## "" => unpinned
      pgMembers*: seq[string]             ## additive-only members
    of srkLinuxNixDaemonSetting:
      nixKey*: string
      nixValue*: string
      nixFilename*: string                ## "" => auto-derived
    of srkSystemdSystemTimer:
      stName*: string                     ## unit file name, must end `.timer`
      stContent*: string
      stEnabled*: bool                    ## desired: enabled (default true)
      stRunning*: bool                    ## desired: active (default true)
    of srkLinuxFirewallRule:
      lfwChain*: string                   ## "<family> <table> <chain>"
      lfwName*: string                    ## stable marker
      lfwProtocol*: string                ## tcp/udp/icmp/icmpv6
      lfwDirection*: string               ## inbound/outbound (informational)
      lfwLocalPort*: string               ## port number / range
      lfwAction*: string                  ## accept/drop/reject
    of srkLinuxNixosSystemModule:
      nixosModuleName*: string            ## basename, must end `.nix`
      nixosModuleContent*: string         ## verbatim Nix expression
    of srkMacosDarwinSystemModule:
      darwinModuleName*: string           ## basename, must end `.nix`
      darwinModuleContent*: string        ## verbatim Nix expression
    of srkLinuxFhsSandbox:
      fsbBinPath*: string                 ## absolute path inside the FHS view
      fsbFhsTreeRoots*: seq[string]       ## realized prefixes composed into /
      fsbArgv*: seq[string]               ## additional argv after fsbBinPath
    of srkLinuxDpkgDiversion:
      ddPath*: string                     ## the package-owned path diverted
    of srkSystemdUnitState:
      usName*: string                     ## a unit the add-on does NOT own
      usEnabled*: bool                    ## desired: enabled (default true)
      usRunning*: bool                    ## desired: active (default true)
    of srkLinuxAddOnTool:
      atCommand*: string                  ## wrapper name under /etc/repro/bin
      atAptClosureLock*: string           ## the closure the command runs from
      atProgram*: string                  ## FHS path inside the closure
    of srkSystemdSystemDropIn:
      ## A drop-in for a unit the profile does NOT own (a distribution
      ## unit), ReproOS Add-On Mode §4.1 `dropIn` class:
      ## `/etc/systemd/system/<diUnit>.d/50-repro-<diName>.conf`. A
      ## changed drop-in restarts an active `diUnit` (§7.3) unless
      ## `restartIfChanged = false`.
      diUnit*: string                     ## the unit it modifies
      diName*: string                     ## `<name>` of `50-repro-<name>.conf`
      diContent*: string
      diRestartHeld*: bool                ## `restartIfChanged = false`
    of srkLinuxSysusersEntry:
      ## A system account or group for a service, declared as one
      ## sysusers.d(5) entry in `/etc/sysusers.d/repro-<seName>.conf` and
      ## applied with `systemd-sysusers <file>` (§4.1 `sysusers` class).
      ## `passwd.user` / `passwd.group` stay for accounts that need
      ## `useradd` semantics. An account the add-on created is never
      ## deleted (a reused UID would hand its files to a new owner).
      seName*: string
      seKind*: string                     ## "user" (default) or "group"
      seId*: string                       ## pinned UID / GID, "" => chosen
      seDescription*: string              ## GECOS, users only
      seHome*: string                     ## "" => systemd's default (/)
      seShell*: string                    ## "" => systemd's default (nologin)
    of srkLinuxNetworkLink:
      ## An ADDITIONAL link the distribution does not manage
      ## (ReproOS-Add-On-Mode §4.5, the `network` class): an `ipvlan`
      ## (L2) or `macvlan` child of a parent interface matched by its
      ## MAC, or a `dummy` link, with static addresses and optionally
      ## per-link DNS servers for routing-only domains. Realised by the
      ## add-on switch itself, under the network guard, as one
      ## NetworkManager keyfile `repro-<nlName>.nmconnection`; it never
      ## reaches the infra drivers (`toPrivilegedOperation` refuses it).
      nlName*: string                     ## the link's interface name
      nlKind*: string                     ## ipvlan | macvlan | dummy
      nlParentMac*: string                ## the parent's MAC, lowercase;
                                          ## "" for a dummy link
      nlAddresses*: seq[string]           ## static addresses, CIDR form
      nlDnsServers*: seq[string]          ## per-link DNS servers
      nlDnsDomains*: seq[string]          ## the domains they serve,
                                          ## `~<domain>` (routing-only)
      nlUndeclarable*: seq[tuple[field, value: string]]
        ## Items §4.5 says a link may NOT declare (a gateway, DHCP, a
        ## parent setting, a global DNS server or search domain, a
        ## dependency on a foreign connection), kept as written so the
        ## add-on's plan refuses each by name with `EAddOnOutOfScope`
        ## rather than the parser dropping it silently. Never rendered:
        ## a profile carrying one is never applied, so never stored.

  AddOnSettings* = object
    ## The profile-wide `addOn { ... }` stanza of ReproOS add-on mode
    ## (ReproOS-Add-On-Mode §4.4). It is not a resource: it declares what
    ## the profile's resources may touch, and every plan shows it.
    declared*: bool
      ## True when the profile carries an `addOn` stanza at all.
    managedEtcPrefixes*: seq[string]
      ## The `/etc` prefixes the profile intends to own, as written
      ## (`/etc/vaultwarden/` for a subtree, `/etc/issue.net` for one
      ## file). `/etc/repro/` is always managed and never needs listing.
      ## `fs.systemFile` and `linux.dpkgDiversion` paths outside them are
      ## refused in add-on mode with `EAddOnOutOfScope`.
    confirmTimeoutSec*: int
      ## `confirmTimeout = <seconds>` (§7.5): how long the switch waits,
      ## from the moment its start step finished, for every unit's
      ## `healthCheck` to pass. 0 when not declared: the default applies
      ## (`DefaultConfirmTimeoutSec`).
    omarchyAccount*: string
      ## `omarchyAccount = "<name>"` (§4.3.2, §8.5; §13 decision 94): the
      ## account Omarchy runs as, whose home (read from the password
      ## database, never `$HOME`) holds Omarchy's hook directory. Required
      ## on an Omarchy base and refused on any other (checked against the
      ## host by `repro_addon/omarchy.omarchyAccountRefusal`); "" when not
      ## declared.
    rootSnapshot*: RootSnapshotSetting
      ## `rootSnapshot = "required" | "ifConfigured" | "off"` (§7.2, §8.5;
      ## §13 decisions 90, 101): whether the switch takes a snapper
      ## snapshot of `/` of its own before its pending marker. Defaults to
      ## `ifConfigured` when not declared (`rootSnapshotDeclared` false).
    rootSnapshotDeclared*: bool
      ## True when the stanza names `rootSnapshot` (a second one is
      ## refused, and the rendered stanza carries it only then).
    networkGuard*: NetworkGuardSettings
      ## The nested `networkGuard { ... }` stanza (§4.5, §8.5): required,
      ## with at least one `keep` entry or `outOfBand` link, when the
      ## profile declares a `linux.networkLink`.

  NetworkGuardKeep* = object
    ## One `keep` entry: an interface that must still hold an address in
    ## `prefix` for the guard to disarm (§4.5 step 3, §8.5).
    iface*: string
    prefix*: string            ## CIDR, IPv4 or IPv6, as written

  NetworkGuardSettings* = object
    ## `addOn { networkGuard { timeout = ...  keep = [...]  outOfBand =
    ## [...] } }` (ReproOS-Add-On-Mode §8.5; §13 decisions 96, 97, 101).
    declared*: bool
    timeoutSec*: int
      ## The guard timer's `--on-active`, 30 to 3600 seconds; 0 when not
      ## declared, so the default (`DefaultNetworkGuardTimeoutSec`)
      ## applies and the rendered stanza omits it.
    keep*: seq[NetworkGuardKeep]
    outOfBand*: seq[string]    ## link names

  RootSnapshotSetting* = enum
    ## The values of `addOn { rootSnapshot = ... }` (§7.2, §8.5).
    rsIfConfigured = "ifConfigured"
      ## snapshot when snapper has a configuration for `/`; otherwise the
      ## plan says that no second way back exists (the default, §13
      ## decision 101)
    rsRequired = "required"
      ## refuse the apply, before anything is written, when no snapper
      ## configuration covers `/` or `snapper create` fails
    rsOff = "off"
      ## never take one

  SecretFileDecl* = object
    ## A `secrets.secretFile { service = "<s>"  name = "<n>" }` declaration
    ## (ReproOS-Add-On-Mode §8.3, §10.3). The generation needs the sealed
    ## entry `<s>/<n>` of the host's retained envelope materialised as
    ## `/run/repro/secrets/<s>/<n>`; a unit of the service `<s>` reads it
    ## by naming `<n>` in its `credentials`. It is not a resource: it has
    ## no driver, no ledger entry and nothing under `/etc` -- the secret
    ## itself never appears in a profile, only the name of the entry that
    ## carries it -- so it is carried beside the resources, like the
    ## `addOn` stanza, and the add-on's secrets layer
    ## (`repro_addon/addon_secrets`) gives it its meaning.
    service*: string
    name*: string

  SystemProfile* = object
    ## The parsed `system.nim` — an ordered list of resources. The
    ## order is the apply order.
    resources*: seq[SystemResource]
    addOn*: AddOnSettings
    secretFiles*: seq[SecretFileDecl]
      ## The `secrets.secretFile` declarations, in profile order.

proc realWorldIdentity*(r: SystemResource): string =
  ## Stable identity of the real-world object the resource targets.
  case r.kind
  of srkWindowsRegistryValue:
    r.regKey & "\\" & r.regName
  of srkWindowsOptionalFeature:
    "feature:" & r.featureName
  of srkWindowsCapability:
    "capability:" & r.capabilityName
  of srkWindowsService:
    "service:" & r.serviceName
  of srkWindowsScheduledTask:
    "scheduledTask:" & r.wstTaskName
  of srkWindowsVsInstaller:
    "vsInstaller:" & r.vsEdition &
      (if r.vsInstallPath.len > 0: "@" & r.vsInstallPath else: "")
  of srkWindowsFirewallRule:
    "firewallRule:" & r.fwName
  of srkWindowsAcl:
    "acl:" & r.aclPath
  of srkMacosSystemDefault:
    "systemDefault:" & r.sdDomain & ":" & r.sdKey
  of srkSystemdSystemUnit:
    "systemUnit:" & r.suName
  of srkLaunchdSystemDaemon:
    "systemDaemon:" & r.sdaLabel
  of srkFsSystemFile:
    "systemFile:" & r.sfPath
  of srkFsSystemDirectory:
    "systemDirectory:" & r.dirPath
  of srkEnvSystemVariable:
    "systemVariable:" & r.evName
  of srkPasswdUser:
    "user:" & r.puName
  of srkOsTimezone:
    "timezone:" & r.tzIana
  of srkOsHostname:
    "hostname:" & r.hostnameName
  of srkLinuxSysctl:
    "sysctl:" & r.sysctlKey
  of srkLinuxUdevRule:
    "udevRule:" & r.udevName
  of srkLinuxPolkitRule:
    "polkitRule:" & r.polkitName
  of srkLinuxTmpfilesRule:
    "tmpfilesRule:" & r.tmpfilesName
  of srkLinuxSudoersRule:
    "sudoersRule:" & r.sudoersName
  of srkPasswdGroup:
    "group:" & r.pgName
  of srkLinuxNixDaemonSetting:
    "nixDaemonSetting:" & r.nixKey
  of srkSystemdSystemTimer:
    "systemTimer:" & r.stName
  of srkLinuxFirewallRule:
    "firewallRule:" & r.lfwName
  of srkLinuxNixosSystemModule:
    "nixosSystemModule:" & r.nixosModuleName
  of srkMacosDarwinSystemModule:
    "darwinSystemModule:" & r.darwinModuleName
  of srkLinuxFhsSandbox:
    "fhsSandbox:" & r.fsbBinPath
  of srkLinuxDpkgDiversion:
    "dpkgDiversion:" & r.ddPath
  of srkSystemdUnitState:
    "unitState:" & r.usName
  of srkLinuxAddOnTool:
    "addOnTool:" & r.atCommand
  of srkSystemdSystemDropIn:
    "systemDropIn:" & r.diUnit & "/" & r.diName
  of srkLinuxSysusersEntry:
    "sysusersEntry:" & r.seName
  of srkLinuxNetworkLink:
    "networkLink:" & r.nlName

proc resourceKindTag*(r: SystemResource): string =
  ## The string form of the resource's kind — the LEFT half of the
  ## `"kind:name"` pair used in `depends_on` and in the producer ->
  ## consumer map (M82 Phase B). Matches `$r.kind` exactly because the
  ## enum string values ARE the profile-syntax kind tags (e.g.
  ## `"windows.capability"`); this proc names the convention.
  $r.kind

proc resourceName*(r: SystemResource): string =
  ## The "primary name" of the resource — the RIGHT half of the
  ## `"kind:name"` pair used in `depends_on` and in the producer ->
  ## consumer map (M82 Phase B). For most kinds this is the natural
  ## name attribute (e.g. `windows.capability.name`,
  ## `windows.service.name`); for the registry kind it is the
  ## fully-qualified `<key>\<valueName>` since neither sub-field alone
  ## identifies the resource. `windows.vsInstaller` uses its edition.
  case r.kind
  of srkWindowsRegistryValue:
    r.regKey & "\\" & r.regName
  of srkWindowsOptionalFeature: r.featureName
  of srkWindowsCapability: r.capabilityName
  of srkWindowsService: r.serviceName
  of srkWindowsScheduledTask: r.wstTaskName
  of srkWindowsVsInstaller: r.vsEdition
  of srkWindowsFirewallRule: r.fwName
  of srkWindowsAcl: r.aclPath
  of srkMacosSystemDefault: r.sdDomain & ":" & r.sdKey
  of srkSystemdSystemUnit: r.suName
  of srkLaunchdSystemDaemon: r.sdaLabel
  of srkFsSystemFile: r.sfPath
  of srkFsSystemDirectory: r.dirPath
  of srkEnvSystemVariable: r.evName
  of srkPasswdUser: r.puName
  of srkOsTimezone: r.tzIana
  of srkOsHostname: r.hostnameName
  of srkLinuxSysctl: r.sysctlKey
  of srkLinuxUdevRule: r.udevName
  of srkLinuxPolkitRule: r.polkitName
  of srkLinuxTmpfilesRule: r.tmpfilesName
  of srkLinuxSudoersRule: r.sudoersName
  of srkPasswdGroup: r.pgName
  of srkLinuxNixDaemonSetting: r.nixKey
  of srkSystemdSystemTimer: r.stName
  of srkLinuxFirewallRule: r.lfwName
  of srkLinuxNixosSystemModule: r.nixosModuleName
  of srkMacosDarwinSystemModule: r.darwinModuleName
  of srkLinuxFhsSandbox: r.fsbBinPath
  of srkLinuxDpkgDiversion: r.ddPath
  of srkSystemdUnitState: r.usName
  of srkLinuxAddOnTool: r.atCommand
  of srkSystemdSystemDropIn: r.diUnit & "/" & r.diName
  of srkLinuxSysusersEntry: r.seName
  of srkLinuxNetworkLink: r.nlName

# ---------------------------------------------------------------------------
# The declarative-format parser. Pure — no filesystem access.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Quoting. A field value is a double-quoted string whose only escape is a
# DOUBLED quote: `""` inside the quotes stands for one `"` character, as in
# a Nim raw string literal (`r"a""b"` is `a"b`;
# https://nim-lang.org/docs/manual.html#lexical-analysis-raw-string-literals).
# Nothing else is decoded: a backslash, a `#`, a `{` / `}` and a newline are
# all literal, so a Windows path (`HKLM\SOFTWARE\...`), a unit file and a
# shell script are written verbatim.
#
# Why this escape and not `\"`: the format has always been written with
# single, undecoded backslashes, and every stored generation embeds its
# profile text (`GenerationEnvelope.profileText`, which `repro system
# rollback` re-parses). A backslash escape would change the meaning of text
# already on disk (`"\\server\share"`). No value could contain a `"` before
# this rule existed, so a doubled quote never occurred inside a value and
# every existing text parses to exactly what it did. The scanners that track
# quote state (`stripComments`, the brace walk, the assignment splitter and
# `parseListLiteral`) toggle once per `"`, so a doubled quote leaves their
# state unchanged and needs no special case; only `unquote` decodes it.
# ---------------------------------------------------------------------------

proc quoteSystemValue*(value: string): string =
  ## Render `value` as a quoted field value of the `system.nim` text form.
  ## Every byte string round-trips: `unquote(quoteSystemValue(v)) == v`.
  ## This is the ONE encoder: the editor (`intent.renderStanza`) and the
  ## compiled-profile renderer (`renderSystemProfileToText`) both call it.
  "\"" & value.replace("\"", "\"\"") & "\""

proc stripComments*(text: string): string =
  ## Blank out every `#`-comment in `text`, carrying the quote state across
  ## newlines, so a `#` inside a quoted value — on its first line or any
  ## later one — is value text, not a comment.
  ##
  ## A comment's characters are replaced by spaces rather than removed, so
  ## an offset into the result is an offset into `text`; the editor maps
  ## stanza bounds back to lines through `systemProfileStanzaLineSpans`.
  ##
  ## This replaces a per-line pass that restarted with `inQuote = false` on
  ## every line. It dropped `#` lines from a multi-line value and cut a
  ## value at an in-value `#` (`ExecStart=/bin/echo a#b` became
  ## `ExecStart=/bin/echo a`), and reported nothing (reprobuild-pm issue
  ## 2026-10-30-system-profile-text-parser-drops-hash-text-inside-multi-line-quoted-values).
  result = newString(text.len)
  var inQuote = false
  var inComment = false
  for i, c in text:
    if inComment:
      if c in {'\n', '\r'}:
        inComment = false
        result[i] = c
      else:
        result[i] = ' '
    elif c == '"':
      inQuote = not inQuote
      result[i] = c
    elif c == '#' and not inQuote:
      inComment = true
      result[i] = ' '
    else:
      result[i] = c

proc unquote(v: string): string =
  ## The value a field's raw text denotes. A quoted value loses its
  ## surrounding quotes and has each doubled quote decoded (see
  ## `quoteSystemValue`); a bare token (`true`, a list) is returned stripped.
  let t = v.strip()
  if t.len >= 2 and t[0] == '"' and t[^1] == '"':
    return t[1 ..< t.len - 1].replace("\"\"", "\"")
  return t

proc parseBoolField(name, raw: string): bool =
  case raw.strip().toLowerAscii()
  of "true", "yes", "on", "1": true
  of "false", "no", "off", "0": false
  else:
    raiseSystemProfileInvalid("field '" & name & "' is not a boolean: '" &
      raw & "'")

proc splitFieldAssignments(body: string): seq[string] =
  ## Split a brace body into `key = value` assignment tokens. An
  ## assignment ends at a newline OR at the start of the next
  ## `<ident> =` — so `{ name = "X" }` and multi-line bodies both
  ## parse. A quoted value may itself contain spaces; a `[...]` list
  ## value may itself span lines and carry commas, so the splitter
  ## tracks bracket depth and never splits inside a list. Comment
  ## stripping happens globally upstream.
  var assignments: seq[string]
  var token = ""
  var inQuote = false
  var bracketDepth = 0

  proc flush() =
    if token.strip().len > 0:
      assignments.add(token.strip())
    token = ""

  var i = 0
  while i < body.len:
    let c = body[i]
    if c == '"':
      inQuote = not inQuote
      token.add(c)
      inc i
    elif inQuote:
      token.add(c)
      inc i
    elif c == '[':
      inc bracketDepth
      token.add(c)
      inc i
    elif c == ']':
      if bracketDepth > 0: dec bracketDepth
      token.add(c)
      inc i
    elif bracketDepth > 0:
      # Inside a list literal: copy verbatim (commas, newlines, all).
      token.add(c)
      inc i
    elif c in {'\r', '\n'} and token.strip().len > 0:
      # A newline ends an assignment (the multi-line stanza form).
      flush()
      inc i
    elif c in {' ', '\t'} and token.strip().len > 0 and token.contains('='):
      # The compact single-line stanza form: an unquoted run of
      # `<ws>* <ident> <ws>* =` begins a new assignment.
      var j = i
      while j < body.len and body[j] in {' ', '\t'}: inc j
      var k = j
      while k < body.len and (body[k].isAlphaNumeric or body[k] == '_'):
        inc k
      var m = k
      while m < body.len and body[m] in {' ', '\t'}: inc m
      if k > j and m < body.len and body[m] == '=':
        flush()
        i = j
      else:
        token.add(c)
        inc i
    else:
      token.add(c)
      inc i
  flush()
  return assignments

proc parseListLiteral*(raw: string): seq[string] =
  ## Parse a `[a, b, c]` list literal into its string elements. Each
  ## element may be a bare identifier or a double-quoted string;
  ## whitespace and newlines around elements are stripped. An empty
  ## `[]` yields an empty seq. Used by `windows.vsInstaller`'s
  ## `workloads` / `components` fields.
  let t = raw.strip()
  if t.len < 2 or t[0] != '[' or t[^1] != ']':
    raiseSystemProfileInvalid("expected a '[...]' list literal, got: '" &
      raw & "'")
  let inner = t[1 ..< t.len - 1]
  var elem = ""
  var inQuote = false

  proc flushElem(items: var seq[string]) =
    let v = elem.strip()
    if v.len > 0:
      items.add(unquote(v))
    elem = ""

  for c in inner:
    if c == '"':
      inQuote = not inQuote
      elem.add(c)
    elif c == ',' and not inQuote:
      flushElem(result)
    else:
      elem.add(c)
  flushElem(result)

proc parseDependsOn(kindTag, raw: string): seq[ResourceDependency] =
  ## Parse a `depends_on = ["kind:name", "kind:name", ...]` list value
  ## into its typed dependency edges (M82 Phase B). Each entry must be
  ## `kind:name` with a non-empty `kind` and a non-empty `name`; the
  ## FIRST `:` separates the two, so a name containing a `:` (e.g. an
  ## HKLM key path) still parses correctly. The shared
  ## `parseListLiteral` does the surface-level `[...] -> seq[string]`
  ## split; this proc validates each entry's shape and raises
  ## `ESystemProfileInvalid` with a clear message on a malformed entry
  ## (the offending text is echoed back so the operator can find it).
  let items = parseListLiteral(raw)
  for item in items:
    let t = item.strip()
    if t.len == 0:
      raiseSystemProfileInvalid("resource '" & kindTag &
        "' has an empty 'depends_on' entry")
    let colon = t.find(':')
    if colon <= 0 or colon == t.len - 1:
      raiseSystemProfileInvalid("resource '" & kindTag &
        "' has a malformed 'depends_on' entry '" & t &
        "' — expected 'kind:name' (e.g. " &
        "'windows.capability:OpenSSH.Server~~~~0.0.1.0')")
    let depKind = t[0 ..< colon].strip()
    let depName = t[colon + 1 .. ^1].strip()
    if depKind.len == 0 or depName.len == 0:
      raiseSystemProfileInvalid("resource '" & kindTag &
        "' has a malformed 'depends_on' entry '" & t &
        "' — both kind and name must be non-empty")
    result.add((kind: depKind, name: depName))

const
  SecretsRunRoot* = "/run/repro/secrets"
    ## Where the add-on materialises plaintext secrets (a ramfs, §10.3).
  SecretsBootUnit* = "repro-addon-secrets.service"
    ## The add-on's boot-time secrets step (``generation0``): a bounded
    ## oneshot, off the recovery's path, that re-materialises the current
    ## generation's secrets (ReproOS Add-On Mode §7.7, §10.3).
  SecretsOrderingUnit* = SecretsBootUnit
    ## The unit a unit that loads credentials is ordered after (and
    ## wants), so it never starts at boot before its secrets exist. It is
    ## the bounded secrets step, NOT the re-assert unit: units with
    ## credentials are wanted by multi-user.target, so whatever they are
    ## ordered after is on the base's boot path, and the recovery (which
    ## may confirm health checks for many minutes) must never be (§7.7).
    ## On a host without it (full ReproOS) `Wants=`/`After=` on a unit
    ## that does not exist pull in and order nothing.

proc secretEntryPath*(service, name: string): string =
  ## The sealed entry a `secrets.secretFile` names: `<service>/<name>`, the
  ## same relative path it is materialised at under `SecretsRunRoot`. The
  ## entry itself names the one service that may load it (CRED-3).
  service & "/" & name

proc credentialLines*(unitName: string; credentials: openArray[string]):
    seq[string] =
  ## The `[Service]` lines the `credentials` of `unitName` render to.
  let svc = credentialServiceOf(unitName)
  for c in credentials:
    result.add("LoadCredential=" & c & ":" & SecretsRunRoot & "/" & svc &
               "/" & c)

proc withKeepMounts(r: SystemResource; content: string): string =
  ## A unit whose state directories include a *kept* one (on a disk a
  ## conversion keeps, ReproOS-Add-On-Mode §11.1) gets
  ## `RequiresMountsFor=` on each kept path in its `[Unit]` section, so it
  ## does not start while the disk is not mounted: with the disk missing
  ## (an fstab line with `nofail`), the service would otherwise start on an
  ## empty directory of the root file system and write fresh state there
  ## (https://www.freedesktop.org/software/systemd/man/latest/systemd.unit.html#RequiresMountsFor=).
  var kept: seq[string]
  for d in r.suStateDirectories:
    if d.disposition == sdKeep: kept.add(d.path)
  if kept.len == 0: return content
  when InfraAddonMutation == "keep-without-mount-requirement":
    return content
  let line = "RequiresMountsFor=" & kept.join(" ")
  var outLines: seq[string]
  var done = false
  for l in content.split('\n'):
    outLines.add(l)
    if not done and l.strip() == "[Unit]":
      outLines.add(line)
      done = true
  if not done:
    outLines = @["[Unit]", line, ""] & outLines
  outLines.join("\n")

proc renderedUnitBeforeFloor*(r: SystemResource; keepMounts = true): string =
  ## The unit-file bytes a `systemd.systemUnit` resource installs, before
  ## the hardening floor (`renderedSystemUnitContent`). Without
  ## a closure lock that is `suContent` verbatim. With one, the unit's
  ## `[Service]` section gains the closure's `BindReadOnlyPaths=` /
  ## `InaccessiblePaths=` lines (Add-On spec §8.3 item 5), naming the
  ## prefix the lock pins under the Add-On store root — the path the host's
  ## driver realises before it writes the unit. A malformed lock or a unit
  ## that cannot carry the binding is an `ESystemProfileInvalid`.
  ##
  ## With `credentials`, the `[Service]` section also gains one
  ## `LoadCredential=` line per credential (`credentialLines`) and the
  ## `[Unit]` section a `Wants=` and an `After=` on the boot-time secrets
  ## step (`SecretsOrderingUnit`), ReproOS-Add-On-Mode §7.7, §10.3.
  doAssert r.kind == srkSystemdSystemUnit
  var content = r.suContent
  if r.suAptClosureLock.len > 0:
    try:
      content = renderUnitForAptClosureLock(r.suContent, r.suAptClosureLock,
        unitName = r.suName)
    except EAptClosureLock, EAptClosureUnit:
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName & "': " &
        getCurrentExceptionMsg())
  if r.suCredentials.len == 0:
    return (if keepMounts: withKeepMounts(r, content) else: content)
  if credentialServiceOf(r.suName).len == 0:
    raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
      "' names credentials, but only a plain `<service>.service` unit " &
      "(no template instance) can load them")
  var seenCred: seq[string]
  for c in r.suCredentials:
    if not isSafeSecretComponent(c):
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
        "' credential '" & c & "' must be one path segment of letters, " &
        "digits, '.', '-' or '_', at most 64 bytes, not starting with '.'")
    if c in seenCred:
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
        "' names the credential '" & c & "' twice")
    seenCred.add(c)
  var outLines: seq[string]
  var inService = false
  var serviceSeen = false
  var unitSeen = false
  for l in content.split('\n'):
    let t = l.strip()
    if t.startsWith("[") and t.endsWith("]"):
      if inService:
        # Close the [Service] section with the credential lines, before the
        # next section starts (blank lines stay where they were).
        var tail: seq[string]
        while outLines.len > 0 and outLines[^1].strip().len == 0:
          tail.add(outLines.pop())
        outLines.add(credentialLines(r.suName, r.suCredentials))
        for i in countdown(tail.high, 0): outLines.add(tail[i])
      inService = t == "[Service]"
      if inService: serviceSeen = true
      outLines.add(l)
      if t == "[Unit]" and not unitSeen:
        unitSeen = true
        outLines.add("Wants=" & SecretsOrderingUnit)
        outLines.add("After=" & SecretsOrderingUnit)
      continue
    outLines.add(l)
  if inService:
    var tail: seq[string]
    while outLines.len > 0 and outLines[^1].strip().len == 0:
      tail.add(outLines.pop())
    outLines.add(credentialLines(r.suName, r.suCredentials))
    for i in countdown(tail.high, 0): outLines.add(tail[i])
  if not serviceSeen:
    raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
      "' names credentials but has no [Service] section")
  if not unitSeen:
    outLines = @["[Unit]", "Wants=" & SecretsOrderingUnit,
                 "After=" & SecretsOrderingUnit, ""] & outLines
  (if keepMounts: withKeepMounts(r, outLines.join("\n"))
   else: outLines.join("\n"))

proc effectiveHardening*(r: SystemResource): string =
  ## The hardening the unit is rendered with: its `hardening` field, which
  ## the add-on's parse defaults to `serviceFloor` (`applyAddOnServiceFloor`).
  r.suHardening

proc renderedSystemUnitContent*(r: SystemResource): string =
  ## The unit-file bytes a `systemd.systemUnit` resource installs: its
  ## content with the closure binding and credential lines
  ## (`renderedUnitBeforeFloor`), then, under `hardening = "serviceFloor"`,
  ## the hardening floor appended to its `[Service]` section
  ## (`service_floor`, ReproOS-Add-On-Mode §10.1). A unit the floor cannot
  ## be applied to as written, and an exception that names no floor
  ## setting or gives no reason, are `ESystemProfileInvalid`.
  result = renderedUnitBeforeFloor(r)
  case r.suHardening
  of "":
    return
  of ServiceFloorHardening:
    discard
  else:
    raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
      "' hardening '" & r.suHardening & "' is not known (the one value is " &
      "\"" & ServiceFloorHardening & "\")")
  case r.suFloorVersion
  of "", FloorVersion, "4":
    discard
  of "3":
    # 778e8207f2 to 221ac312b6: exactly their rendering (frozen v3).
    try:
      let ex = floorV3.parseFloorExceptions(r.suName, r.suFloorExceptions)
      var whole = false
      for e in ex:
        if e.setting == floorV3.WholeFloorException: whole = true
      if not floorV3.hasServiceSection(result):
        if whole: return
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' (floor version 3) has no [Service] section")
      return floorV3.appendToServiceSection(result,
        floorV3.renderServiceFloorLines(r.suName, result, ex))
    except floorV3.EServiceFloor as e:
      raiseSystemProfileInvalid(e.msg)
  of "2", "2-prekeep":
    # A generation the engines from aa72782154 to d03bb6759e stored:
    # exactly their rendering (the frozen `service_floor_v2`). Those
    # before fca5ed3486 rendered no `RequiresMountsFor=` for a kept state
    # directory (`2-prekeep`; A9 review round 3, finding 8).
    if r.suFloorVersion == "2-prekeep":
      result = renderedUnitBeforeFloor(r, keepMounts = false)
    try:
      let ex = floorV2.parseFloorExceptions(r.suName, r.suFloorExceptions)
      var whole = false
      for e in ex:
        if e.setting == floorV2.WholeFloorException: whole = true
      if not floorV2.hasServiceSection(result):
        if whole: return
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' (floor version 2) has no [Service] section")
      return floorV2.appendToServiceSection(result,
        floorV2.renderServiceFloorLines(r.suName, result, ex))
    except floorV2.EServiceFloor as e:
      raiseSystemProfileInvalid(e.msg)
  of "1":
    # A generation the first floored engine (1a598170c0) stored; it
    # predates kept state directories, so no `RequiresMountsFor=` either.
    result = renderedUnitBeforeFloor(r, keepMounts = false)
    try:
      if not floorV1.hasServiceSection(result):
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' (floor version 1) has no [Service] section")
      let ex = floorV1.parseFloorExceptions(r.suName, r.suFloorExceptions)
      return floorV1.appendToServiceSection(result,
        floorV1.renderServiceFloorLines(r.suName, result, ex))
    except floorV1.EServiceFloor as e:
      raiseSystemProfileInvalid(e.msg)
  else:
    raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
      "' floorVersion '" & r.suFloorVersion & "' is not known (versions 1 " &
      "to " & FloorVersion & ")")
  try:
    let ex = parseFloorExceptions(r.suName, r.suFloorExceptions)
    var wholeWaiver = false
    for e in ex:
      if e.setting == WholeFloorException: wholeWaiver = true
    if not hasServiceSection(result):
      # A `.socket` (or any other unit) with command lines runs them with
      # no [Service] the floor could confine; without either there is
      # nothing to harden, and asking for the floor is a mistake.
      if wholeWaiver: return
      if hasExecLines(result):
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' runs command lines outside a [Service] section, which the " &
          "serviceFloor cannot confine; move them into a service, or name " &
          "the exception \"serviceFloor: <why>\"")
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
        "' asks for the serviceFloor but has no [Service] section")
    let lines = renderServiceFloorLines(r.suName, result, ex,
      dropExec = InfraAddonMutation == "floor-without-noexec",
      dropMdwe = InfraAddonMutation == "floor-without-mdwe",
      allowMemfd = InfraAddonMutation == "floor-allows-memfd")
    result = appendToServiceSection(result, lines)
    # §13 decision 144 (floor version 5): ordered after the boot
    # re-assertion. Version 4 renders the same floor lines without it,
    # byte for byte what the engines of that version stored.
    if r.suFloorVersion != "4" and not wholeWaiver and
        InfraAddonMutation != "floored-not-after-reassert":
      result = withBootOrdering(result)
  except EServiceFloor as e:
    raiseSystemProfileInvalid(e.msg)

proc floorAppliesByDefault*(r: SystemResource): bool =
  ## Whether the add-on's default puts this unit under the floor: a unit
  ## with no `hardening` of its own that has a `[Service]` section and is
  ## the add-on's to define. A `collision = "dropIn"` unit is not: its
  ## content is a drop-in over a distribution package's unit, whose
  ## command lines are the package's (spec §10.1, amended with A9).
  ## A unit without a `[Service]` section that carries command lines (a
  ## `.socket`'s `ExecStartPre=`) is selected too, so the floor refuses it
  ## rather than letting it run commands unconfined.
  r.kind == srkSystemdSystemUnit and r.suHardening.len == 0 and
    r.suCollision != "dropIn" and
    (hasServiceSection(r.suContent) or hasExecLines(r.suContent))

proc addDropInDirNames(name: string; acc: var seq[string]) =
  ## ``unit_file_find_dirs()`` of systemd v257 (``src/shared/dropin.c``,
  ## https://github.com/systemd/systemd/blob/v257/src/shared/dropin.c) for
  ## one unit-path directory, followed step by step: the name itself, then,
  ## for an instance, its template's chain, then the chain of the name's
  ## dashed prefix. The prefix is the part before ``@`` with its last
  ## dash-separated component cut (a trailing dash is chopped once first),
  ## and it keeps the instance (``unit_name_build_from_type(prefix,
  ## instance, type)``). Highest priority first.
  acc.add(name)
  let dot = name.rfind('.')
  if dot <= 0: return
  let typ = name[dot .. ^1]
  let n = name[0 ..< dot]
  let at = n.find('@')
  let isInstance = at > 0 and at + 1 < n.len
  if isInstance:
    addDropInDirNames(n[0 .. at] & typ, acc)    # the template, `foo@.type`
  var prefix = if at >= 0: n[0 ..< at] else: n
  var chopped = false
  while true:
    let dash = prefix.rfind('-')
    if dash <= 0: return                         # no dash, or a leading one
    if dash + 1 < prefix.len or chopped:
      prefix = prefix[0 .. dash]
      break
    prefix = prefix[0 ..< dash]                  # a trailing dash, once
    chopped = true
  var built = if isInstance: prefix & "@" & n[at + 1 .. ^1] else: prefix
  when InfraAddonMutation == "dropins-skip-instance-prefix":
    built = prefix                               # the instance dropped
  addDropInDirNames(built & typ, acc)

proc dropInDirNames*(name: string): seq[string] =
  ## The unit names whose ``<name>.d/`` systemd reads for the unit ``name``,
  ## highest priority first (``addDropInDirNames``): for
  ## ``foo-bar@x.service`` that is ``foo-bar@x.service``,
  ## ``foo-bar@.service``, ``foo-.service``, ``foo-@x.service`` and
  ## ``foo-@.service``. The type-wide ``service.d/`` comes after them all;
  ## it is not a unit name, so it is not in the list.
  addDropInDirNames(name, result)

proc systemdReadsDropInDir*(dir, unit: string): bool =
  ## Whether systemd reads the directory named for ``dir`` (a unit name, or
  ## the type alone: ``<dir>.d/`` for drop-ins, ``<dir>.wants/`` and the
  ## other dependency directories alike) for ``unit`` or -- ``unit`` a
  ## template ``foo@.service`` -- for any of its instances: one of
  ## ``dropInDirNames``, or the type-wide ``service`` (systemd.unit(5),
  ## "Description"; ``unit_file_find_dropin_paths()`` in systemd v257's
  ## ``src/shared/dropin.c``, the same list for every suffix). The one
  ## reading every caller shares: the profile's ``dropInApplies``, the
  ## switch's scan of drop-ins it did not write, and the carried-state
  ## reach.
  let dot = unit.rfind('.')
  if dot <= 0: return false
  let typ = unit[dot .. ^1]
  if dir == typ[1 .. ^1] or dir in dropInDirNames(unit): return true
  let stem = unit[0 ..< dot]
  if not stem.endsWith("@") or not dir.endsWith(typ): return false
  # A template: the directories systemd reads for the instance ``dir``
  # names (``foo-bar@1.service`` and ``foo-@1.service`` for
  # ``foo-bar@.service``) or, for a ``dir`` without an instance, for any
  # instance (``foo-@.service``, which every instance reads): the names in
  # the list that carry no instance are the same for every instance.
  let dstem = dir[0 ..< dir.len - typ.len]
  let at = dstem.find('@')
  let inst = if at >= 0 and at + 1 < dstem.len: dstem[at + 1 .. ^1] else: "i"
  dir in dropInDirNames(stem & inst & typ)

proc dropInApplies*(dropInUnit, unitName: string): bool =
  ## Whether systemd reads the drop-ins of `dropInUnit` for `unitName`
  ## (``systemdReadsDropInDir``): the unit's own name, an instance's
  ## template, and the dashed prefixes, an instance's keeping the instance
  ## (``foo-.service`` and ``foo-@x.service`` for ``foo-bar@x.service``).
  ## For a template `unitName`, which the floor covers for every instance,
  ## the drop-ins systemd reads for any of its instances apply as well
  ## (`foo-bar@1.service.d/`, `foo-@1.service.d/` and `foo-@.service.d/`
  ## for `foo-bar@.service`; A9 review round 3, finding 4). The type-wide
  ## `service.d/` is not a unit name the profile can name.
  when InfraAddonMutation == "floor-ignores-prefix-dropins":
    return dropInUnit == unitName
  when InfraAddonMutation in ["floor-static-r3-disabled", "floor-unchecked"]:
    # Round 3's reading: no instance's directories for a template.
    return dropInUnit in dropInDirNames(unitName)
  let dot = unitName.rfind('.')
  if dot > 0 and dropInUnit == unitName[dot + 1 .. ^1]: return false
  systemdReadsDropInDir(dropInUnit, unitName)

proc checkFloorDropIns*(p: SystemProfile) =
  ## A `systemd.systemDropIn` of a unit under the floor is judged by the
  ## effective unit (spec §10.1): systemd reads it after the floor's lines,
  ## so any floor setting it assigns, a command outside the unit's closure
  ## or a guarded weakening needs the unit's named exception
  ## (`service_floor.dropInFloorRefusal`). Refused as
  ## `ESystemProfileInvalid`.
  when InfraAddonMutation == "floor-ignores-drop-ins":
    return
  for d in p.resources:
    # A `systemd.systemDropIn`, and a `systemUnit` with `collision =
    # "dropIn"`, which the add-on installs as a drop-in of the unit it names
    # (A9 review round 3, finding 5).
    var target, content = ""
    if d.kind == srkSystemdSystemDropIn:
      target = d.diUnit
      content = d.diContent
    elif d.kind == srkSystemdSystemUnit and d.suCollision == "dropIn":
      when InfraAddonMutation in ["floor-static-r3-disabled", "floor-unchecked"]:
        continue
      target = d.suName
      content = d.suContent
    else:
      continue
    for u in p.resources:
      if u.kind != srkSystemdSystemUnit or u.suCollision == "dropIn" or
          not dropInApplies(target, u.suName) or
          u.suHardening != ServiceFloorHardening:
        continue
      try:
        let ex = parseFloorExceptions(u.suName, u.suFloorExceptions)
        let why = dropInFloorRefusal(u.suName, renderedUnitBeforeFloor(u),
                                     content, ex)
        if why.len > 0:
          raiseSystemProfileInvalid("systemd.systemDropIn '" & d.address &
            "' of the floored unit " & u.suName & ": " & why)
      except EServiceFloor as e:
        raiseSystemProfileInvalid(e.msg)

proc unitContentDeclaresExclusive*(content: string): bool =
  ## `X-Repro-Exclusive=true|yes|1` in the `[Unit]` section (ReproOS Add-On
  ## Mode §7.3: "a unit whose X- metadata says exclusive = true"). systemd
  ## ignores `X-` keys, so the marker travels in the unit file itself and
  ## an adopted hand-written unit can carry it.
  var inUnit = false
  for raw in content.splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      inUnit = line == "[Unit]"
      continue
    if not inUnit or line.len == 0 or line[0] in {'#', ';'}:
      continue
    let eq = line.find('=')
    if eq < 0: continue
    if line[0 ..< eq].strip() == "X-Repro-Exclusive":
      return line[eq + 1 .. ^1].strip().toLowerAscii() in ["true", "yes", "1", "on"]
  false

proc isExclusiveUnit*(r: SystemResource): bool =
  ## The resource's `exclusive` field, or the marker in its content.
  r.kind == srkSystemdSystemUnit and
    (r.suExclusive or unitContentDeclaresExclusive(r.suContent))


proc floorWaivedWhole*(r: SystemResource): bool =
  ## The unit names the whole-floor waiver (``serviceFloor: <why>``): it has
  ## no floor, and no floor rule applies to it.
  for e in r.suFloorExceptions:
    if e.strip().startsWith(WholeFloorException & ":"): return true

const
  NonAcceptListenKeys = ["ListenDatagram", "ListenNetlink", "ListenFIFO",
    "ListenSpecial", "ListenMessageQueue", "ListenUSBFunction"]
    ## The ``[Socket]`` listeners ``Accept=yes`` cannot serve per
    ## connection: a datagram or raw socket (``socket_address_can_accept``
    ## takes only ``SOCK_STREAM`` and ``SOCK_SEQPACKET``) or no socket at
    ## all (``have_non_accept_socket()`` in ``src/core/socket.c``). With
    ## one of them ``socket_add_extras`` records the plain service as
    ## triggered as well, but ``socket_verify`` then refuses to load an
    ## ``Accept=yes`` socket ("sockets are non-accepting"); ordering after
    ## both units is harmless for a unit that cannot start either way.
  AcceptListenKeys = ["ListenStream", "ListenSequentialPacket"]

proc systemdBoolean(v: string): int =
  ## ``parse_boolean()`` (``src/basic/parse-util.c``): 1, 0, or -1 for a
  ## value it refuses (the assignment is then ignored).
  case v.toLowerAscii()
  of "1", "yes", "y", "true", "t", "on": 1
  of "0", "no", "n", "false", "f", "off": 0
  else: -1

proc unitNamePrintf(value, unit: string; ok: var bool): string =
  ## ``unit_name_printf()`` (``src/core/unit-printf.c``) for the specifiers
  ## the unit's own name determines: ``%n`` (the name), ``%N`` (without
  ## the suffix), ``%p`` (the prefix), ``%i`` (the instance), ``%j`` (the
  ## prefix's last dash component) and ``%%``. Every other specifier it
  ## takes is the host's or the manager's (``%H``, ``%m``, ``%u``, ...), not
  ## the profile's, so ``ok`` turns false and the caller treats the target
  ## as unknown.
  ok = true
  let dot = unit.rfind('.')
  let n = if dot > 0: unit[0 ..< dot] else: unit
  let at = n.find('@')
  let prefix = if at >= 0: n[0 ..< at] else: n
  let instance = if at >= 0: n[at + 1 .. ^1] else: ""
  let dash = prefix.rfind('-')
  let last = if dash >= 0: prefix[dash + 1 .. ^1] else: prefix
  var i = 0
  while i < value.len:
    if value[i] != '%':
      result.add(value[i])
      inc i
      continue
    if i + 1 >= value.len:
      ok = false
      return
    case value[i + 1]
    of 'n': result.add(unit)
    of 'N': result.add(n)
    of 'p': result.add(prefix)
    of 'i': result.add(instance)
    of 'j': result.add(last)
    of '%': result.add('%')
    else:
      ok = false
      return
    i += 2

proc validTriggerTarget(name: string; serviceOnly: bool): bool =
  ## A name the manager loads as a unit: a known unit type, not a template
  ## (``manager_load_unit`` refuses one), and for a socket's ``Service=`` a
  ## ``.service`` (``config_parse_socket_service``).
  # systemd's `\xNN` escapes are valid in a unit name, which
  # `isSafeUnitName` (the profile's own, stricter, names) refuses.
  if name.len == 0 or not isSafeUnitName(name.replace('\\', '_')) or
      isTemplateUnit(name):
    return false
  if serviceOnly: name.endsWith(".service")
  else: hasKnownUnitSuffix(name)

proc triggeredUnits*(name: string; texts: openArray[string]): seq[string] =
  ## The units a ``.socket`` / ``.timer`` / ``.path`` unit ``name``
  ## triggers, read as systemd reads it: ``texts`` are its unit file and
  ## then its drop-ins in the order systemd parses them. Empty when
  ## ``name`` is not a trigger unit. An entry is "" when the target names a
  ## specifier only the host resolves.
  ##
  ## Lines are ``config_parse``'s (``systemd_syntax.systemdLogicalLines``:
  ## comments, continuations) split as ``parse_line`` splits them, blanks
  ## around ``=`` stripped (systemd.syntax(7)). Sources (systemd v257,
  ## https://github.com/systemd/systemd/blob/v257/src/core/load-fragment.c
  ## and ``src/core/socket.c``):
  ##
  ## - a socket: ``Service=`` (``config_parse_socket_service``) -- the last
  ##   assignment that names a loadable ``.service`` wins; an empty or other
  ##   value is ignored, not a reset. Without one it triggers its namesake
  ##   ``<stem>.service``. With ``Accept=yes`` (systemd.socket(5);
  ##   ``config_parse_bool``, the last valid value) it triggers the template
  ##   ``<prefix>@.service`` instead, and its namesake as well when a
  ##   listener cannot accept (``NonAcceptListenKeys``; an empty
  ##   ``Listen*=`` clears the listeners) -- the dependency
  ##   ``socket_add_extras`` records, on a socket ``socket_verify`` then
  ##   refuses. systemd also refuses an ``Accept=yes`` socket with an
  ##   explicit ``Service=``; the explicit service is reported then.
  ## - a timer or a path unit: ``Unit=`` (``config_parse_trigger_unit``) --
  ##   the FIRST assignment naming a loadable unit other than itself wins
  ##   ("Multiple units to trigger specified, ignoring"); without one the
  ##   namesake ``<stem>.service``.
  let dot = name.rfind('.')
  if dot <= 0: return
  let (section, key) =
    case name[dot + 1 .. ^1]
    of "socket": ("Socket", "Service")
    of "timer": ("Timer", "Unit")
    of "path": ("Path", "Unit")
    else: return
  let isSocket = section == "Socket"
  var explicit = ""
  var explicitSet = false
  var accept = false
  var nonAccept = false
  var listeners: seq[string]
  for text in texts:
    var current = ""
    for line in systemdLogicalLines(text):
      let t = line.strip()
      if t.len == 0 or t[0] in {'#', ';'}: continue
      if t[0] == '[':
        current = if t.endsWith("]"): t[1 ..< t.len - 1] else: ""
        continue
      if current != section: continue
      let eq = t.find('=')
      if eq <= 0: continue
      when InfraAddonMutation == "trigger-key-blanks-unread":
        # FALSIFYING MUTATION (§13 decision 154): `Key = value` unread.
        let k = t[0 ..< eq]
      else:
        let k = t[0 ..< eq].strip()
      let v = t[eq + 1 .. ^1].strip()
      if k == key:
        if explicitSet and not isSocket: continue
        var ok = true
        let target = unitNamePrintf(v, name, ok)
        if not ok:
          explicit = ""
          explicitSet = true
        elif validTriggerTarget(target, serviceOnly = isSocket) and
            target != name:
          explicit = target
          explicitSet = true
      elif isSocket and k == "Accept":
        let b = systemdBoolean(v)
        when InfraAddonMutation != "trigger-accept-unread":
          # FALSIFYING MUTATION (when absent, §13 decision 154): an
          # Accept=yes spelling is not read, so the socket triggers its
          # namesake instead of its template.
          if b >= 0: accept = b == 1
      elif isSocket and k.startsWith("Listen"):
        if v.len == 0: listeners.setLen(0)
        elif k in NonAcceptListenKeys or k in AcceptListenKeys:
          listeners.add(k)
  for l in listeners:
    if l in NonAcceptListenKeys: nonAccept = true
  let stem = name[0 ..< dot]
  if explicitSet:
    return @[explicit]
  if isSocket and accept:
    let at = stem.find('@')
    result.add((if at >= 0: stem[0 ..< at] else: stem) & "@.service")
    if nonAccept: result.add(stem & ".service")
    return
  @[stem & ".service"]

proc ownUnitName(r: SystemResource): string =
  ## The unit file name ``r`` installs as a unit of the profile: a
  ## ``systemd.systemUnit`` (not a drop-in) or a ``systemd.systemTimer``;
  ## "" for any other resource.
  case r.kind
  of srkSystemdSystemUnit:
    if r.suCollision != "dropIn": r.suName else: ""
  of srkSystemdSystemTimer: r.stName
  else: ""

proc dropInTargetName(r: SystemResource): string =
  ## The unit a drop-in of the profile changes: a ``systemd.systemUnit``
  ## with ``collision = "dropIn"`` or a ``systemd.systemDropIn``; "" for
  ## any other resource, and for a type-wide drop-in (``service.d``),
  ## which names no unit.
  case r.kind
  of srkSystemdSystemUnit:
    if r.suCollision == "dropIn": r.suName else: ""
  of srkSystemdSystemDropIn:
    when InfraAddonMutation == "boot-hold-systemdropin-unchecked":
      # FALSIFYING MUTATION: the systemd.systemDropIn form is not counted.
      ""
    else:
      if '.' in r.diUnit and not r.diUnit.startsWith("."): r.diUnit else: ""
  else: ""

proc ownUnitContent(r: SystemResource): string =
  ## The bytes of the unit file ``r`` installs (``ownUnitName``).
  case r.kind
  of srkSystemdSystemUnit: r.suContent
  of srkSystemdSystemTimer: r.stContent
  else: ""

proc ownUnitEnabled(r: SystemResource): bool =
  ## Whether the unit ``r`` installs (``ownUnitName``) is to be enabled, so
  ## that its ``[Install]`` links pull it in.
  case r.kind
  of srkSystemdSystemUnit: r.suEnabled
  of srkSystemdSystemTimer: r.stEnabled
  else: false

proc profileUnitOf(p: SystemProfile; name: string): int =
  ## The index of the profile's own unit ``name`` (or of the template an
  ## instance ``name`` is of), -1 when the profile does not define it. A
  ## ``systemd.systemTimer`` is as much a unit of the profile as a
  ## ``systemd.systemUnit`` (``ownUnitName``).
  for i, r in p.resources:
    if ownUnitName(r) == name and name.len > 0: return i
  let at = name.find('@')
  let dot = name.rfind('.')
  if at > 0 and dot > at:
    let tmpl = name[0 .. at] & name[dot .. ^1]
    for i, r in p.resources:
      if ownUnitName(r) == tmpl: return i
  -1

iterator profileTriggers(p: SystemProfile; skipTimerResources = false): string =
  ## The names of the profile's own socket, timer and path units
  ## (``ownUnitName``): each ``systemd.systemUnit`` of such a type and each
  ## ``systemd.systemTimer``. ``skipTimerResources`` exists only for the
  ## falsifying builds, each of which drops the timer resources from one
  ## caller.
  for r in p.resources:
    let n = ownUnitName(r)
    if skipTimerResources and r.kind == srkSystemdSystemTimer: continue
    if n.endsWith(".socket") or n.endsWith(".timer") or n.endsWith(".path"):
      yield n

proc profileDropInsOf*(p: SystemProfile; name: string): seq[string] =
  ## The contents of the profile's drop-ins that apply to unit ``name``
  ## (``dropInApplies``): each ``systemd.systemDropIn``, and each
  ## ``systemUnit`` with ``collision = "dropIn"``, as systemd reads them.
  ## Every one is ``/etc/systemd/system/<unit>.d/50-repro-<name>.conf``;
  ## ``conf_files_list_strv()`` (``src/basic/conf-files.c``) keeps, of the
  ## files that share a file name, only the one in the highest-priority
  ## directory (``dropInDirNames``; the type-wide ``<type>.d/`` last), and
  ## parses the survivors in file-name order (systemd.unit(5),
  ## "Description").
  var dirs = dropInDirNames(name)
  let dot = name.rfind('.')
  if dot > 0: dirs.add(name[dot + 1 .. ^1])
  var best = initTable[string, (int, int, string)]()  # file -> (rank, idx, text)
  for i, d in p.resources:
    var unit, file, content = ""
    if d.kind == srkSystemdSystemDropIn:
      (unit, file, content) = (d.diUnit, d.diName, d.diContent)
    elif d.kind == srkSystemdSystemUnit and d.suCollision == "dropIn":
      (unit, file, content) = (d.suName,
        (if d.suDropInName.len > 0: d.suDropInName else: "addon"), d.suContent)
    else:
      continue
    # ``dropInApplies`` is the floor's reading, wider for a template (it
    # also takes its instances' directories) and narrowed by the floor's
    # falsifying builds; ``dirs`` is what systemd reads for ``name`` itself.
    if not (dropInApplies(unit, name) or unit in dirs): continue
    let f = AddOnDropInPrefix & file & ".conf"
    var rank = dirs.find(unit)
    if rank < 0: rank = dirs.len
    if f notin best or rank < best[f][0]:
      best[f] = (rank, i, content)
  var files: seq[string]
  for f in best.keys: files.add(f)
  files.sort()
  for f in files: result.add(best[f][2])

proc unitFilesOf(p: SystemProfile; name: string): seq[string] =
  ## The profile's bytes systemd reads for ``name``: its unit and every
  ## drop-in of the profile that applies to it, in parse order.
  let i = profileUnitOf(p, name)
  if i >= 0: result.add(ownUnitContent(p.resources[i]))
  result.add(profileDropInsOf(p, name))

proc activatorFilesOf(p: SystemProfile; name: string): seq[string] =
  ## The bytes the floor's activator checks read for the trigger ``name``:
  ## its unit file and the profile's drop-ins onto it (``unitFilesOf``),
  ## because systemd reads ``Service=`` / ``Unit=`` from both
  ## (systemd.unit(5), "Description").
  when InfraAddonMutation == "activator-own-file-only":
    # The falsifier: the unit's own file alone.
    let i = profileUnitOf(p, name)
    if i >= 0: result.add(ownUnitContent(p.resources[i]))
  else:
    result = unitFilesOf(p, name)

proc activatedService(p: SystemProfile; name: string;
                      isFloored: proc (unit: string): bool): string =
  ## The service the socket, timer or path unit ``name`` of the profile
  ## starts (``triggeredUnits`` over ``activatorFilesOf``): the first
  ## floored unit it triggers when it triggers one, otherwise the first
  ## unit it triggers (the template for an ``Accept=yes`` socket); "" when
  ## it triggers none.
  let units = triggeredUnits(name, activatorFilesOf(p, name))
  for u in units:
    if isFloored(u): return u
  if units.len > 0: units[0] else: ""

proc checkFloorActivators*(p: SystemProfile) =
  ## The units that activate a floored service, and the drop-ins onto them,
  ## under the floor's rules for activators (A9 review round 5, finding 2;
  ## `service_floor.activatorRefusal`); a service's `Sockets=` names only the
  ## profile's own sockets; no drop-in onto any socket, timer or path unit
  ## carries a command line; and no floored unit's `EnvironmentFile=` lies
  ## in another floored unit's writable place (finding 1).
  when InfraAddonMutation in ["floor-round5-static-off",
      "floor-static-r3-disabled", "floor-unchecked"]:
    return
  var floored = initHashSet[string]()
  var sockets = initHashSet[string]()
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suCollision == "dropIn": continue
    if r.suHardening == ServiceFloorHardening: floored.incl(r.suName)
    if r.suName.endsWith(".socket"): sockets.incl(r.suName)
  proc isFloored(target: string): bool =
    if target in floored: return true
    let at = target.find('@')
    let dot = target.rfind('.')
    at > 0 and dot > at and (target[0 .. at] & target[dot .. ^1]) in floored
  var activators = initHashSet[string]()
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suCollision == "dropIn": continue
    if r.suHardening == ServiceFloorHardening:
      for d in sectionDirectives(r.suContent, ["Service"]):
        if d.key == "Sockets":
          for t in d.value.splitWhitespace():
            if t notin sockets:
              raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
                "': Sockets=" & t & " is not a socket unit of this profile; " &
                "a socket the base defines hands the service what it opens " &
                "as root")
            activators.incl(t)
  for name in profileTriggers(p,
      InfraAddonMutation == "activator-timer-resources-skipped"):
    # Its unit file and the profile's drop-ins onto it decide what it
    # starts, as they decide it for the planner and `checkFloorReach`.
    if isFloored(activatedService(p, name, isFloored)):
      activators.incl(name)
  # Spec §10.1 round 12, "A listener below a place its service can write",
  # as §13 decision 139 extends it: the places any unit sharing the
  # activated service's stem can write -- the service, a template of that
  # stem and its instances, and every drop-in the profile writes onto one
  # of them -- since the listener rule lets each of them name /run/<stem>.
  proc writableOf(service: string): seq[string] =
    let at = service.find('@')
    let dot = service.rfind('.')
    let tpl = if at > 0 and dot > at: service[0 .. at] & service[dot .. ^1] else: service
    let stem = unitStem(service)
    for r in p.resources:
      if r.kind == srkSystemdSystemUnit:
        let mine =
          when InfraAddonMutation == "listener-writable-own-unit-only":
            r.suCollision != "dropIn" and r.suName in [service, tpl]
          else: unitStem(r.suName) == stem
        if mine:
          result.add(floorWritablePlaces(serviceDirectives(r.suContent)))
      elif r.kind == srkSystemdSystemDropIn:
        when InfraAddonMutation != "listener-writable-own-unit-only":
          if unitStem(r.diUnit) == stem:
            result.add(floorWritablePlaces(serviceDirectives(r.diContent)))
  for r in p.resources:
    let name = ownUnitName(r)
    if name.len > 0 and name in activators:
      let svc = activatedService(p, name, isFloored)
      let why = activatorRefusal(name, ownUnitContent(r), dropIn = false,
                                 service = svc, serviceWritable = writableOf(svc))
      if why.len > 0:
        raiseSystemProfileInvalid($r.kind & " '" & name &
          "' activates a floored service: " & why)
      # §13 decision 163: ordered after sysinit.target, its file and the
      # profile's drop-ins onto it read together.
      when InfraAddonMutation != "activator-boot-order-parse-unchecked":
        let early = activatorBootOrderOfFiles(name, activatorFilesOf(p, name))
        if early.len > 0:
          raiseSystemProfileInvalid($r.kind & " '" & name &
            "' activates a floored service: " & early)
  for d in p.resources:
    var target, content = ""
    if d.kind == srkSystemdSystemDropIn:
      target = d.diUnit
      content = d.diContent
    elif d.kind == srkSystemdSystemUnit and d.suCollision == "dropIn":
      target = d.suName
      content = d.suContent
    else:
      continue
    if not (target.endsWith(".socket") or target.endsWith(".timer") or
            target.endsWith(".path")):
      continue
    if hasExecLines(content):
      raiseSystemProfileInvalid("the drop-in '" & d.address & "' onto " &
        target & " carries a command line, which the manager runs as root " &
        "outside every floor")
    var applies = false
    var service = ""
    for a in activators:
      if dropInApplies(target, a):
        applies = true
        service = activatedService(p, a, isFloored)
    if applies:
      let why = activatorRefusal(target, content, dropIn = true, service = service,
                                 serviceWritable = writableOf(service))
      if why.len > 0:
        raiseSystemProfileInvalid("the drop-in '" & d.address & "' onto " &
          target & ", which activates a floored service: " & why)
  # EnvironmentFile= is default-deny (§13 decision 50): a store path, a file
  # the profile installs, or the service's own secrets.
  var ownFiles: seq[string]
  for f in p.resources:
    if f.kind == srkFsSystemFile: ownFiles.add(f.sfPath)
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suHardening != ServiceFloorHardening or
        floorWaivedWhole(r):
      continue
    for d in sectionDirectives(r.suContent, ["Service"]):
      if d.key != "EnvironmentFile": continue
      for t in d.value.splitWhitespace():
        let why = environmentFileRefusal(r.suName, t, ownFiles)
        if why.len > 0:
          raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
            "': EnvironmentFile=" & t & ": " & why)
  # EnvironmentFile= against every other floored unit's writable places.
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suHardening != ServiceFloorHardening:
      continue
    for d in sectionDirectives(r.suContent, ["Service"]):
      if d.key != "EnvironmentFile": continue
      for t in d.value.splitWhitespace():
        let np = normalisedPath(t.strip(leading = true, trailing = false,
                                        chars = {'-'}))
        for o in p.resources:
          if o.kind != srkSystemdSystemUnit or
              o.suHardening != ServiceFloorHardening or o.suName == r.suName:
            continue
          for w in floorWritablePlaces(serviceDirectives(o.suContent)):
            if placeCovers(w, np):
              raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
                "': EnvironmentFile=" & np & " lies in " & o.suName &
                "'s writable place " & w & "; the manager reads it as root")

proc profileStartsOf*(p: SystemProfile; name: string): seq[string] =
  ## The units starting ``name`` starts, as far as the profile says: its
  ## ``[Unit]`` starting dependencies (``StartingDependencyKeys``) in its
  ## files, the units of the profile its ``[Install]`` names pull in when
  ## enabled (``WantedBy=``, ``RequiredBy=``, ``UpheldBy=`` naming it), and
  ## for a socket, timer or path unit the unit it activates. A unit the
  ## profile does not define starts nothing the profile can see; the
  ## effective-unit check follows it on the host.
  let files = unitFilesOf(p, name)
  for c in files:
    for d in sectionDirectives(c, ["Unit"]):
      if d.key in StartingDependencyKeys:
        for t in d.value.splitWhitespace(): result.add(t)
  for r in p.resources:
    let own = ownUnitName(r)
    if own.len == 0 or not ownUnitEnabled(r): continue
    for d in sectionDirectives(ownUnitContent(r), ["Install"]):
      if d.key in ["WantedBy", "RequiredBy", "UpheldBy"] and
          name in d.value.splitWhitespace():
        result.add(own)
  if files.len > 0 and (name.endsWith(".socket") or name.endsWith(".timer") or
                        name.endsWith(".path")):
    for u in triggeredUnits(name, files):
      if u.len > 0: result.add(u)

proc checkFloorReach*(p: SystemProfile) =
  ## No floored unit, and no unit that activates one, reaches a system-state
  ## unit (``SystemStateTargets``) by any route the profile defines (§13
  ## decision 49; A9 review round 7, finding 4), and every unit of the
  ## profile on such a route queues its ``OnFailure=``/``OnSuccess=`` units
  ## only with ``replace`` or ``fail`` and allows no isolation.
  when InfraAddonMutation in ["floor-static-r3-disabled", "floor-unchecked",
                              "floor-round5-static-off"]:
    return
  var roots: seq[string]
  for r in p.resources:
    if r.kind == srkSystemdSystemUnit and r.suCollision != "dropIn" and
        r.suHardening == ServiceFloorHardening and not floorWaivedWhole(r):
      roots.add(r.suName)
  if roots.len == 0: return
  let floored = roots
  proc isFloored(unit: string): bool =
    for f in floored:
      if unit == f or dropInApplies(unit, f): return true
  for name in profileTriggers(p,
      InfraAddonMutation == "reach-timer-resources-skipped"):
    # What it starts, from its unit file and the profile's drop-ins onto
    # it (``activatedService``).
    if isFloored(activatedService(p, name, isFloored)) and name notin roots:
      roots.add(name)
  for root in roots:
    # The root names the resource that declares it (a timer may be a
    # systemd.systemTimer).
    let ri = profileUnitOf(p, root)
    let label = (if ri >= 0: $p.resources[ri].kind else: $srkSystemdSystemUnit) &
      " '" & root & "'"
    # Conflicts= may name only the profile's own units (§13 decision 55).
    for c in unitFilesOf(p, root):
      let why = conflictsRefusal(root, c,
        proc (u: string): bool = profileUnitOf(p, u) >= 0)
      if why.len > 0:
        raiseSystemProfileInvalid(label & ": " & why)
    let route = systemStateRoute([root],
      proc (u: string): seq[string] = profileStartsOf(p, u))
    if route.len > 0:
      raiseSystemProfileInvalid(label & " starts " &
        route[^1] & " (" & route.join(" -> ") & "), which changes the " &
        "whole system's state; a floored unit, and a unit that activates " &
        "one, may not reach it by any route")
    # The job modes and isolation of every profile unit it reaches.
    # Over the floor's one reach (``walkReach``, shared with the effective
    # check: A9 review round 9, finding 2).
    let reach = reachedUnits([root],
      proc (u: string): seq[string] = profileStartsOf(p, u))
    if not reach.complete:
      raiseSystemProfileInvalid(label & ": it " &
        "reaches more than " & $RouteLimit & " units; not judged, refused")
    for u in @[root] & reach.units:
      for c in unitFilesOf(p, u):
        # A profile unit the floored unit reaches stops what its own
        # Conflicts= names when it starts, too (A9 review round 8, the
        # reviewer's open question; §13 decision 55).
        when InfraAddonMutation != "reached-conflicts-unchecked":
          if u != root:
            let why = conflictsRefusal(u, c,
              proc (x: string): bool = profileUnitOf(p, x) >= 0)
            if why.len > 0:
              raiseSystemProfileInvalid("systemd.systemUnit '" & u & "' (" &
                "reached from " & root & "): " & why)
        for d in sectionDirectives(c, ["Unit"]):
          if d.key in JobModeKeys and d.value.strip() notin SafeJobModes:
            raiseSystemProfileInvalid("systemd.systemUnit '" & u & "' (" &
              "reached from " & root & "): " & d.key & "=" & d.value &
              " changes the system's state beyond the unit (only " &
              SafeJobModes.join(" or ") & ")")
          if d.key == "AllowIsolate" and d.value.strip().toLowerAscii() in
              ["yes", "true", "1", "on"]:
            raiseSystemProfileInvalid("systemd.systemUnit '" & u & "' (" &
              "reached from " & root & "): AllowIsolate=yes lets a job " &
              "stop every unit the target does not want")

proc namesUnit(value, name: string): bool =
  ## ``value`` (a list of unit names) names ``name``, or an instance of the
  ## template ``name`` (``a@.service`` for ``a@1.service``).
  let at = name.find('@')
  let dot = name.rfind('.')
  let tmpl = at > 0 and dot == at + 1
  for t in value.splitWhitespace():
    if t == name: return true
    if tmpl and t.startsWith(name[0 .. at]) and t.endsWith(name[dot .. ^1]):
      return true

proc unitDefaultDependencies(files: openArray[string]): bool =
  ## Whether a unit read from ``files`` has default dependencies (the last
  ## ``DefaultDependencies=`` wins; systemd.unit(5)).
  result = true
  for c in files:
    for d in sectionDirectives(c, ["Unit"]):
      if d.key == "DefaultDependencies":
        result = d.value.strip().toLowerAscii() notin ["no", "false", "0", "off"]

proc profileOrderedBeforeOf*(p: SystemProfile; name: string): seq[string] =
  ## The units ``name`` is ordered before, as far as the profile says
  ## (systemd.unit(5): ``Before=`` and ``After=`` are each other's
  ## inverse): the ``Before=`` of its files; every profile unit whose files
  ## order it ``After=`` ``name``; and a target of the profile that pulls
  ## ``name`` in (its ``Wants=``/``Requires=``, or ``name``'s
  ## ``WantedBy=``/``RequiredBy=``), which systemd orders after it when
  ## both have default dependencies and nothing orders them the other way
  ## (systemd.target(5), "Implicit Dependencies"); and, for a socket, timer
  ## or path unit of the profile with default dependencies, its boot target
  ## (``sockets.target``, ``timers.target``, ``paths.target``). A unit the
  ## profile does not define is ordered before nothing the profile can see; the
  ## effective-unit check reads it from systemd.
  let files = unitFilesOf(p, name)
  var after: seq[string]
  for c in files:
    for d in sectionDirectives(c, ["Unit"]):
      if d.key == "Before":
        for t in d.value.splitWhitespace(): result.add(t)
      elif d.key == "After":
        for t in d.value.splitWhitespace(): after.add(t)
  let own = files.len > 0
  # Its [Install] pulls it in only when it is enabled.
  let at = profileUnitOf(p, name)
  # (``ownUnitEnabled``: the unit may be a systemd.systemTimer resource.)
  let enabled = at >= 0 and ownUnitEnabled(p.resources[at])
  # A socket, timer or path unit of the profile with default dependencies
  # is ordered before its boot target, which ``basic.target`` -- and so the
  # re-assertion -- is ordered after (systemd.socket(5), systemd.timer(5),
  # systemd.path(5), "Default Dependencies"). Only for a unit the profile
  # defines: a base unit's ``DefaultDependencies=`` is not the profile's to
  # read, and the effective half reads its ordering from systemd.
  if at >= 0 and unitDefaultDependencies(files):
    for (suffix, target) in [(".socket", "sockets.target"),
                             (".timer", "timers.target"),
                             (".path", "paths.target")]:
      if name.endsWith(suffix) and target notin result: result.add(target)
  for r in p.resources:
    # Every unit of the profile, a systemd.systemTimer as much as a
    # systemd.systemUnit (``ownUnitName``).
    let otherName = ownUnitName(r)
    if otherName.len == 0 or otherName == name: continue
    let other = unitFilesOf(p, otherName)
    var pulls, orderedAfter, orderedBefore = false
    for c in other:
      for d in sectionDirectives(c, ["Unit"]):
        if d.key == "After" and namesUnit(d.value, name): orderedAfter = true
        if d.key == "Before" and namesUnit(d.value, name): orderedBefore = true
        if d.key in ["Wants", "Requires"] and namesUnit(d.value, name):
          pulls = true
    if enabled:
      for c in files:
        for d in sectionDirectives(c, ["Install"]):
          if d.key in ["WantedBy", "RequiredBy"] and
              otherName in d.value.splitWhitespace():
            pulls = true
    if orderedAfter:
      result.add(otherName)
    elif pulls and own and otherName.endsWith(".target") and
        not orderedBefore and otherName notin after and
        unitDefaultDependencies(other) and unitDefaultDependencies(files):
      result.add(otherName)

proc checkFloorBootOrdering*(p: SystemProfile) =
  ## Spec §10.1, "A floored unit's own ordering": no unit the floor orders
  ## after the boot re-assertion (``FloorBootOrdering``, §13 decision 144)
  ## is ordered, by any chain the profile defines, before the
  ## re-assertion or before a unit it waits for (``ReassertWaitsFor``):
  ## that is an ordering cycle, which systemd breaks at every boot by
  ## deleting a job of its own choosing (issue 2026-11-15, a floored
  ## unit's own ordering can form a cycle with the boot re-assertion).
  ## The effective-unit check walks the whole order systemd reports.
  when InfraAddonMutation in ["floor-static-r3-disabled", "floor-unchecked",
                              "floor-round5-static-off"]:
    return
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suCollision == "dropIn" or
        r.suHardening != ServiceFloorHardening or floorWaivedWhole(r):
      continue
    if ("\n" & FloorBootOrdering & "\n") notin renderedSystemUnitContent(r):
      continue
    let route = bootOrderingCycleRoute(r.suName,
      proc (u: string): seq[string] = profileOrderedBeforeOf(p, u),
      ReassertWaitsFor)
    if route.len > 0:
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName & "' " &
        bootOrderingCycleReason(route))

proc profileUnitLate(p: SystemProfile; name: string;
                     late: HashSet[string]): bool =
  ## Whether the profile's unit ``name`` is ordered after
  ## ``sysinit.target``: by default dependencies (a service, socket, timer
  ## or path unit; systemd.service(5), systemd.socket(5), systemd.timer(5),
  ## systemd.path(5), "Default Dependencies"), or by an ``After=`` naming a
  ## boot target after it, the boot-hold unit, or a unit ``late`` holds.
  let files = unitFilesOf(p, name)
  if files.len == 0: return false
  let dot = name.rfind('.')
  let typ = if dot >= 0: name[dot + 1 .. ^1] else: ""
  if typ in ["service", "socket", "timer", "path"] and
      unitDefaultDependencies(files):
    return true
  for c in files:
    for d in sectionDirectives(c, ["Unit"]):
      if d.key == "After":
        for t in d.value.splitWhitespace():
          if t in ["sysinit.target", "basic.target", "sockets.target",
                   "timers.target", "paths.target", "multi-user.target",
                   "graphical.target", BootHoldUnitName] or t in late:
            return true
  false

proc checkBootHoldOrdering*(p: SystemProfile) =
  ## The owner's decision of 2026-11-16 (§13 decision 172; A9 review
  ## round 17, finding 2): no unit of the profile ordered after
  ## ``sysinit.target`` -- so after the boot-hold unit -- is ordered, by
  ## any chain the profile defines, before a unit that runs before
  ## ``sysinit.target`` (``runsBeforeSysinit``): the boot-hold unit, the
  ## local file systems and the services it follows, and the base's
  ## ``sysinit.target`` units. That is an ordering cycle through
  ## ``sysinit.target``; through the boot-hold unit when it reaches what
  ## the boot-hold unit follows. Every unit, floored or not: a cycle with
  ## the boot-hold unit is the boot's, whoever closes it. The effective
  ## half walks the order systemd reports.
  when InfraAddonMutation in ["boot-hold-cycle-parse-unchecked",
                              "floor-unchecked"]:
    return
  var names: seq[string]
  for r in p.resources:
    let n = ownUnitName(r)
    if n.len > 0 and n notin names: names.add(n)
  # The units the profile's drop-ins change count as the profile's units
  # (the owner's decision of 2026-11-17 on A9 review round 19, finding 3:
  # "Yes, check drop-ins"): a drop-in on a base unit can name the
  # boot-hold unit in Conflicts=, or close the cycle by a Before=, as much
  # as a unit of the profile can.
  when InfraAddonMutation != "boot-hold-dropins-unchecked":
    for r in p.resources:
      let n = dropInTargetName(r)
      if n.len > 0 and n notin names: names.add(n)
  # Which units are ordered after sysinit.target, followed through the
  # profile's own After= (a fixpoint: at most one pass per unit). A base
  # unit that itself runs before sysinit.target (``runsBeforeSysinit``) is
  # not: its base file orders it there, and a drop-in on it ordering it
  # before another such unit is its own business.
  var late = initHashSet[string]()
  var grew = true
  while grew:
    grew = false
    for n in names:
      if n notin late and not runsBeforeSysinit(n) and
          profileUnitLate(p, n, late):
        late.incl(n)
        grew = true
  # A unit that would stop the boot-hold unit stops sysinit.target and
  # every unit that requires it (systemd.unit(5): Requires= propagates a
  # stop): Conflicts= naming it (starting the unit stops it), or
  # PropagatesStopTo= naming it (A9 review round 18, L4) -- or naming
  # sysinit.target itself, which stops the same units (round 19).
  when InfraAddonMutation != "boot-hold-stop-deps-unchecked":
    for n in names:
      for c in unitFilesOf(p, n):
        for d in sectionDirectives(c, ["Unit"]):
          if d.key notin ["Conflicts", "PropagatesStopTo"]: continue
          for t in d.value.splitWhitespace():
            if t == BootHoldUnitName or
                (t == "sysinit.target" and
                 InfraAddonMutation != "sysinit-stop-deps-unchecked"):
              raiseSystemProfileInvalid("systemd unit '" & n & "' names " &
                t & " in " & d.key & "=, which would stop it; " &
                (if t == BootHoldUnitName:
                   "sysinit.target requires it, so that stop would stop " &
                   "sysinit.target and every unit that requires it"
                 else: "every unit of the boot requires it, so that stop " &
                   "would stop them, the boot-hold unit among them") &
                ". Drop it from " & d.key & "=")
  for n in names:
    if n notin late: continue
    let route = earlyOrderingRoute(n,
      proc (u: string): seq[string] = profileOrderedBeforeOf(p, u))
    if route.len > 0:
      raiseSystemProfileInvalid("systemd unit '" & n & "' " &
        earlyOrderingReason(route))

proc applyAddOnServiceFloor*(p: var SystemProfile) =
  ## The add-on realisation's default (ReproOS-Add-On-Mode §10.1): every
  ## unit `floorAppliesByDefault` selects gets `hardening = "serviceFloor"`.
  ## Validates each such unit (`renderedSystemUnitContent`).
  for r in p.resources.mitems:
    if floorAppliesByDefault(r):
      r.suHardening = ServiceFloorHardening
      discard renderedSystemUnitContent(r)
  checkFloorDropIns(p)
  checkFloorActivators(p)
  checkFloorReach(p)
  checkFloorBootOrdering(p)
  checkBootHoldOrdering(p)

proc floorExceptionPlanLines*(p: SystemProfile): seq[string] =
  ## Every floor exception of the profile's units under the floor, one
  ## `<unit>: <Setting>: <reason>` line each: what every plan prints
  ## (CONF-2, "a named exception, shown in every plan").
  for r in p.resources:
    if r.kind == srkSystemdSystemUnit and r.suHardening.len > 0 and
        r.suFloorExceptions.len > 0:
      try: result.add(floorExceptionLines(r.suName, r.suFloorExceptions))
      except EServiceFloor as e: raiseSystemProfileInvalid(e.msg)


proc legacyClosureRenderings*(r: SystemResource): seq[string] =
  ## The bytes `renderedSystemUnitContent` gave this unit when an older
  ## closure realiser bound it (``legacyAptClosurePrefixPaths``): the same
  ## unit, the same package bytes, bound at the older prefix path. Empty
  ## for a unit without a closure. ReproOS-Add-On-Mode §9 "Migration": a
  ## unit an agent wrote this way is relocated, not refused.
  if r.kind != srkSystemdSystemUnit or r.suAptClosureLock.len == 0: return
  let rendered = renderedSystemUnitContent(r)
  let lock = parseAptClosureLock(r.suAptClosureLock)
  let current = aptClosurePrefixPath(AddOnSystemStoreRoot, lock)
  for legacy in legacyAptClosurePrefixPaths(AddOnSystemStoreRoot, lock):
    if legacy != current:
      result.add(rendered.replace(current & "/", legacy & "/"))

proc checkUnitStateResource*(r: SystemResource) =
  ## The refusals both the text parser and the DSL adapter apply to a
  ## `systemd.unitState` (ReproOS Add-On Mode §4.1): the name must be a
  ## unit name systemd would accept, since the resource owns nothing it
  ## could validate against.
  doAssert r.kind == srkSystemdUnitState
  if not isSafeUnitName(r.usName) or not hasKnownUnitSuffix(r.usName):
    raiseSystemProfileInvalid("systemd.unitState name '" & r.usName &
      "' is not a safe unit name with a unit-type suffix " &
      "(e.g. avahi-daemon.service)")

proc checkAddOnToolResource*(r: SystemResource) =
  ## The refusals both paths apply to a `linux.addOnTool` (§4.1): a safe
  ## command name (it becomes a file under `/etc/repro/bin`), an absolute
  ## program path inside the closure, and a lock that parses — at plan
  ## time, not on the host at apply time.
  doAssert r.kind == srkLinuxAddOnTool
  if not isSafeAddOnToolCommand(r.atCommand):
    raiseSystemProfileInvalid("linux.addOnTool command '" & r.atCommand &
      "' is not a safe command name (letters, digits, '.', '-', '_', '+')")
  if not isPosixAbsolutePath(r.atProgram):
    raiseSystemProfileInvalid("linux.addOnTool '" & r.atCommand &
      "': program '" & r.atProgram & "' must be an absolute path inside " &
      "the closure (e.g. /usr/bin/" & r.atCommand & ")")
  try:
    discard parseAptClosureLock(r.atAptClosureLock)
  except EAptClosureLock:
    raiseSystemProfileInvalid("linux.addOnTool '" & r.atCommand & "': " &
      getCurrentExceptionMsg())

proc checkDropInResource*(r: SystemResource) =
  ## The refusals both profile paths apply to a `systemd.systemDropIn`
  ## (ReproOS Add-On Mode §4.1): a unit name systemd would accept and a
  ## fragment name that is one safe path segment, so the drop-in cannot
  ## land outside `/etc/systemd/system/<unit>.d/`.
  doAssert r.kind == srkSystemdSystemDropIn
  if not isSafeUnitName(r.diUnit) or not hasKnownUnitSuffix(r.diUnit):
    raiseSystemProfileInvalid("systemd.systemDropIn unit '" & r.diUnit &
      "' is not a safe unit name with a unit-type suffix " &
      "(e.g. cron.service)")
  if not isSafeFragmentName(r.diName):
    raiseSystemProfileInvalid("systemd.systemDropIn name '" & r.diName &
      "' must be one path segment of letters, digits, '.', '-' or '_'")

proc checkSysusersEntryResource*(r: SystemResource) =
  ## The refusals both profile paths apply to a `linux.sysusersEntry`
  ## (§4.1): a name sysusers.d(5) accepts, a kind of `user` or `group`, a
  ## numeric id when pinned, and no field that could break out of its
  ## line in the fragment (a newline, a quote in the description).
  doAssert r.kind == srkLinuxSysusersEntry
  if not isSafePosixUserOrGroupName(r.seName):
    raiseSystemProfileInvalid("linux.sysusersEntry name '" & r.seName &
      "' is not a safe account name (letters, digits, '.', '-', '_'; " &
      "must start with a letter or '_')")
  if r.seKind notin ["user", "group"]:
    raiseSystemProfileInvalid("linux.sysusersEntry '" & r.seName &
      "' kind '" & r.seKind & "' is not one of user / group")
  if r.seId.len > 0 and not isSafeGid(r.seId):
    raiseSystemProfileInvalid("linux.sysusersEntry '" & r.seName &
      "' id '" & r.seId & "' is not a numeric id")
  for (field, value) in [("description", r.seDescription), ("home", r.seHome),
                         ("shell", r.seShell)]:
    if '\n' in value or '\r' in value or '"' in value or
        (value.len > 0 and value.splitWhitespace().len != 1 and
         field != "description"):
      raiseSystemProfileInvalid("linux.sysusersEntry '" & r.seName & "' " &
        field & " may not contain a newline, a double quote" &
        (if field != "description": " or whitespace" else: ""))
  if r.seKind == "group" and (r.seDescription.len > 0 or r.seHome.len > 0 or
                              r.seShell.len > 0):
    raiseSystemProfileInvalid("linux.sysusersEntry '" & r.seName &
      "' is a group: description, home and shell apply to users only")
  for (field, value) in [("home", r.seHome), ("shell", r.seShell)]:
    if value.len > 0 and not isPosixAbsolutePath(value):
      raiseSystemProfileInvalid("linux.sysusersEntry '" & r.seName & "' " &
        field & " '" & value & "' must be an absolute path")

proc sysusersEntryContent*(r: SystemResource): string =
  ## The fragment bytes a `linux.sysusersEntry` installs
  ## (`sysusersFragmentContent`): what the driver writes and digests.
  doAssert r.kind == srkLinuxSysusersEntry
  sysusersFragmentContent(r.seKind, r.seName, r.seId, r.seDescription,
                          r.seHome, r.seShell)

proc checkUnitStateConflicts*(resources: openArray[SystemResource]) =
  ## A unit name may not be declared both as a `systemd.unitState` (a unit
  ## the add-on does NOT own) and as a `systemd.systemUnit` (one it writes):
  ## the two would converge the same unit from opposite ownership stances
  ## (ReproOS Add-On Mode §4.1). Both profile paths call this once the
  ## resource list is complete.
  ##
  ## A ``systemd.systemTimer`` writes its unit file as much as a
  ## ``systemd.systemUnit`` does (``ownUnitName``), so it is owned too, and
  ## one unit file may not be declared by both kinds at once: they would
  ## write the same path with different bytes.
  var owned: seq[string]
  var ownedKind = initTable[string, SystemResourceKind]()
  for r in resources:
    if r.kind == srkSystemdSystemUnit:
      owned.add(r.suName)
    let own = ownUnitName(r)
    if own.len > 0:
      if own in ownedKind and ownedKind[own] != r.kind:
        raiseSystemProfileInvalid("unit '" & own & "' is declared both " &
          "as " & $ownedKind[own] & " and as " & $r.kind & "; one unit " &
          "file is written by one resource")
      ownedKind[own] = r.kind
      if r.kind == srkSystemdSystemTimer: owned.add(own)
  for r in resources:
    if r.kind == srkSystemdUnitState and r.usName in owned:
      raiseSystemProfileInvalid("unit '" & r.usName & "' is declared both " &
        "as systemd.unitState (not owned) and as a unit the profile " &
        "writes (owned); drop the systemd.unitState resource — a unit the " &
        "profile writes is enabled through its own `enabled` field")

proc checkPasswdPrimaryGroups*(resources: openArray[SystemResource]) =
  ## A `passwd.user` that lists its own name in `groups` gets that group as
  ## its primary group (`useradd --gid`), which the driver does only for a
  ## group the profile itself declares: the profile must carry a
  ## `passwd.group` of the same name (System-Profile-And-Infra-Apply.md,
  ## `passwd.user`). Without it the account would join, as its primary, a
  ## group that happens to exist on the host and that nothing in the
  ## profile owns.
  var groups: seq[string]
  for r in resources:
    if r.kind == srkPasswdGroup:
      groups.add(r.pgName)
  for r in resources:
    if r.kind == srkPasswdUser and
        r.puName in r.puGroups and r.puName notin groups:
      raiseSystemProfileInvalid("passwd.user '" & r.puName & "' lists " &
        "its own name in groups, which makes '" & r.puName & "' its " &
        "primary group; declare passwd.group '" & r.puName & "' in the " &
        "same profile, or drop it from groups")

proc checkPasswdMembershipOwners*(resources: openArray[SystemResource]) =
  ## One resource owns a membership. A `passwd.group` may not list as a
  ## member an account the same profile declares as a `passwd.user`: that
  ## account's memberships are its own `groups`
  ## (System-Profile-And-Infra-Apply.md, `passwd.group`).
  ##
  ## - Where the user's `groups` omit the group, the two undo each other.
  ##   `groups` is authoritative: whenever the user is applied (created, or
  ##   updated for any reason), `usermod --groups` replaces the whole
  ##   supplementary set and drops the group, while the user's post-apply
  ##   check, masked to what it declares, still passes. `members` is a
  ##   subset requirement: the group's next apply adds the member back. An
  ##   apply that reports success has left the host short of its profile.
  ## - Where the user's `groups` name the group too, the membership is
  ##   declared twice, and on a host that has neither account the first
  ##   apply fails one of the pair in either order: the group's `usermod
  ##   -aG` needs the user, and the user's `useradd --groups` needs the
  ##   group.
  ##
  ## Not run on a stored generation (`stored`): one installed before this
  ## refusal is not judged again.
  ##
  ## (reprobuild-pm issue
  ## 2026-11-12-passwd-user-and-passwd-group-can-fight-each-other-and-never-converge.)
  var users = initHashSet[string]()
  for r in resources:
    if r.kind == srkPasswdUser:
      users.incl(r.puName)
  for r in resources:
    if r.kind != srkPasswdGroup: continue
    for m in r.pgMembers:
      if m in users:
        raiseSystemProfileInvalid("passwd.group '" & r.pgName & "' lists " &
          "member '" & m & "', which the profile declares as passwd.user '" &
          m & "'; that account's memberships are its own groups (its " &
          "whole supplementary set), so name '" & r.pgName & "' in " &
          "passwd.user '" & m & "' groups, declared after passwd.group '" &
          r.pgName & "' so the group exists when the account is created, " &
          "and drop '" & m & "' from the group's members")

# ---------------------------------------------------------------------------
# ReproOS add-on mode's profile surface (ReproOS-Add-On-Mode §4.3, §4.4):
# the per-resource `collision` opt-in and the profile-wide `addOn` stanza.
# They are parsed here, with the rest of the format, so a hand-written
# profile and one the add-on composes are read by the same code; the
# add-on layer (`repro_addon`) gives them their meaning.
# ---------------------------------------------------------------------------

const
  AddOnStanzaTag* = "addOn"
  SecretFileStanzaTag* = "secrets.secretFile"
    ## The `secrets.secretFile` declaration (`SecretFileDecl`). Like the
    ## `addOn` stanza it is not a resource stanza.
  OverrideBaseLayerCollision* = "overrideBaseLayer"
    ## The `collision` value acknowledging a path or unit a configuration
    ## layer above the distribution writes (Omarchy, ReproOS-Add-On-Mode
    ## §4.3.2), valid on a file and on a unit.
  UnitCollisionOptIns* = ["dropIn", "replace", OverrideBaseLayerCollision]
    ## `collision` values a `systemd.systemUnit` may declare: `dropIn` and
    ## `replace` for a unit a package provides (ReproOS-Add-On-Mode §4.3),
    ## `overrideBaseLayer` for one a configuration layer above the
    ## distribution installs (Omarchy, §4.3.2).
  FileCollisionOptIns* = ["divert", "takeOver", OverrideBaseLayerCollision]
    ## `collision` values an `fs.systemFile` may declare: `divert` (a
    ## dpkg diversion, Debian), `takeOver` (a pacman backup file,
    ## Arch) and `overrideBaseLayer` (a path a configuration layer above
    ## the distribution writes, Omarchy). Which one a base honours is the
    ## add-on's to decide (ReproOS-Add-On-Mode §4.3, §4.3.1, §4.3.2):
    ## `divert` and `takeOver` are each refused by name on the other base,
    ## and `overrideBaseLayer` on Debian.
  NetworkClassDirectories* = ["/etc/NetworkManager/system-connections/",
                              "/etc/systemd/network/"]
    ## The `network` class's directories (ReproOS-Add-On-Mode §4.5 *The
    ## class's directories*, §13 decision 120): NetworkManager's
    ## connections and systemd-networkd's configuration. On every base a
    ## connection is written only by a `linux.networkLink`, under the
    ## network guard, never by an `fs.systemFile` (threat model G52).
  AddOnClassDirectories* = ["/etc/systemd/system/", "/etc/sysusers.d/",
                            "/etc/tmpfiles.d/", "/etc/sysctl.d/",
                            NetworkClassDirectories[0],
                            NetworkClassDirectories[1]]
    ## Directories reached through their own add-on classes (units,
    ## sysusers, tmpfiles, sysctl, network). They are never managed
    ## prefixes, and an `fs.systemFile` below them is out of scope.
  UnitSearchDirectories* = ["/etc/systemd/system.control/",
                            "/etc/systemd/system.attached/",
                            "/etc/systemd/user/", "/etc/systemd/user.control/",
                            "/etc/xdg/systemd/user/",
                            "/etc/systemd/system-generators/",
                            "/etc/systemd/user-generators/",
                            "/etc/systemd/system-preset/",
                            "/etc/systemd/user-preset/"]
    ## Directories below /etc that systemd reads units, generators or
    ## presets from (systemd.unit(5) "Unit File Load Path" for the system
    ## and user managers, systemd.generator(7), systemd.preset(5)) other
    ## than /etc/systemd/system, which is a class directory. A file there
    ## defines, shadows or enables a unit (or runs as a generator at boot)
    ## past the unit and drop-in classes' collision rules, so none of them
    ## may be a managed prefix or contain one.
  AlwaysManagedEtcPrefix* = "/etc/repro/"
    ## The add-on's own directory: managed without being declared.

const
  DefaultConfirmTimeoutSec* = 60
    ## §7.5's default `confirmTimeout` (deploy-rs uses 30 s).
  MaxConfirmTimeoutSec* = 3600

type
  HealthCheckKind* = enum
    hcActive = "active"    ## the unit itself reaches ActiveState=active
    hcTcp = "tcp"          ## a TCP connection to a loopback port succeeds
    hcHttp = "http"        ## an HTTP GET on loopback answers 2xx
    hcExec = "exec"        ## a command in the store exits 0

  HealthCheckSpec* = object
    ## A parsed `healthCheck` value. Probes are loopback only (§7.5: "a
    ## TCP or HTTP probe on loopback"), so a check can never make the
    ## switch reach out to the network, and a command must live in the
    ## store, so what decides a commit is itself part of a closure.
    kind*: HealthCheckKind
    host*: string          ## tcp / http: `127.0.0.1`, `::1` or `localhost`
    port*: int             ## tcp / http
    path*: string          ## http: the request target, starting with `/`
    argv*: seq[string]     ## exec: the command and its arguments

const
  HealthCheckStoreRoot* = "/repro/store/"
  LoopbackHosts = ["127.0.0.1", "::1", "localhost"]

proc parseHostPort(text, what: string): tuple[host: string; port: int] =
  ## `127.0.0.1:80`, `localhost:80` or `[::1]:80`.
  var host, portText: string
  if text.startsWith("["):
    let close = text.find(']')
    if close < 0 or close + 1 >= text.len or text[close + 1] != ':':
      raiseSystemProfileInvalid(what & ": malformed address '" & text & "'")
    host = text[1 ..< close]
    portText = text[close + 2 .. ^1]
  else:
    let colon = text.rfind(':')
    if colon <= 0:
      raiseSystemProfileInvalid(what & ": '" & text & "' needs host:port")
    host = text[0 ..< colon]
    portText = text[colon + 1 .. ^1]
  if host notin LoopbackHosts:
    raiseSystemProfileInvalid(what & ": '" & host & "' is not a loopback " &
      "address; health checks probe loopback only (127.0.0.1, ::1, localhost)")
  var port = 0
  try:
    port = parseInt(portText)
  except ValueError:
    raiseSystemProfileInvalid(what & ": port '" & portText & "' is not a number")
  if port notin 1 .. 65535:
    raiseSystemProfileInvalid(what & ": port " & $port & " is out of range")
  (host, port)

proc parseHealthCheck*(value: string): HealthCheckSpec =
  ## The `healthCheck` field of a `systemd.systemUnit` (ReproOS-Add-On-Mode
  ## §7.5). Strict: anything else is refused at parse time, so a mistyped
  ## check can never silently mean "no check".
  let what = "healthCheck '" & value & "'"
  if value == "active":
    return HealthCheckSpec(kind: hcActive)
  if value.startsWith("tcp:"):
    let (h, p) = parseHostPort(value[4 .. ^1], what)
    return HealthCheckSpec(kind: hcTcp, host: h, port: p)
  if value.startsWith("http://"):
    let rest = value["http://".len .. ^1]
    let slash = rest.find('/')
    let authority = if slash < 0: rest else: rest[0 ..< slash]
    let path = if slash < 0: "/" else: rest[slash .. ^1]
    for c in path:
      if ord(c) <= 32 or ord(c) >= 127:
        raiseSystemProfileInvalid(what & ": the path carries a space or " &
          "a control character")
    let (h, p) = parseHostPort(authority, what)
    return HealthCheckSpec(kind: hcHttp, host: h, port: p, path: path)
  if value.startsWith("exec:"):
    let argv = value[5 .. ^1].splitWhitespace()
    if argv.len == 0 or not argv[0].startsWith(HealthCheckStoreRoot) or
        "/../" in argv[0] or argv[0].endsWith("/.."):
      raiseSystemProfileInvalid(what & ": the command must be an " &
        "absolute path below " & HealthCheckStoreRoot)
    return HealthCheckSpec(kind: hcExec, argv: argv)
  raiseSystemProfileInvalid(what & " is not one of `active`, " &
    "`tcp:<loopback>:<port>`, `http://<loopback>:<port>/<path>` or " &
    "`exec:" & HealthCheckStoreRoot & "…`")

proc parseCollisionField*(kindTag, value: string;
                          allowed: openArray[string]): string =
  ## The `collision` field of a stanza: "" when absent, else one of the
  ## opt-ins the kind allows. Any other value is refused at parse time,
  ## so a misspelt opt-in cannot silently fall back to the default
  ## refusal (or, worse, to an overwrite).
  if value.len == 0:
    return ""
  if value notin allowed:
    raiseSystemProfileInvalid(kindTag & " collision '" & value &
      "' is not one of " & allowed.join(" / "))
  value

proc isSafeDropInName*(name: string): bool =
  ## One path segment of `[A-Za-z0-9._-]`, not `.` or `..`.
  if name.len == 0 or name == "." or name == "..":
    return false
  for c in name:
    if c notin {'A'..'Z', 'a'..'z', '0'..'9', '.', '-', '_'}:
      return false
  true

proc parseSecretFileStanza*(body: string): SecretFileDecl =
  ## The `secrets.secretFile { service = "<s>"  name = "<n>" }` stanza.
  for assignment in splitFieldAssignments(body):
    let eq = assignment.find('=')
    if eq < 0:
      raiseSystemProfileInvalid("expected 'key = value' in '" &
        SecretFileStanzaTag & "', got: '" & assignment & "'")
    let key = assignment[0 ..< eq].strip()
    let value = unquote(assignment[eq + 1 .. ^1].strip())
    case key
    of "service": result.service = value
    of "name": result.name = value
    else:
      raiseSystemProfileInvalid("'" & SecretFileStanzaTag &
        "' has no field '" & key & "' (known: service, name; the secret " &
        "itself never appears in a profile: it arrives sealed, §10.3)")
  for (what, v) in [("service", result.service), ("name", result.name)]:
    if not isSafeSecretComponent(v):
      raiseSystemProfileInvalid("'" & SecretFileStanzaTag & "' " & what &
        " '" & v & "' must be one path segment of letters, digits, '.', " &
        "'-' or '_', at most 64 bytes, not starting with '.'")

proc checkSecretDeclarations*(p: SystemProfile) =
  ## The cross-stanza refusals of the secrets surface (§10.3), shared by the
  ## text parser and the DSL adapter: one declaration per entry, and every
  ## credential a unit names declared for that unit's service. A unit that
  ## names credentials but cannot load them (not a plain `.service`) is
  ## refused too. Raises `ESystemProfileInvalid`.
  var seen: seq[string]
  for d in p.secretFiles:
    let e = secretEntryPath(d.service, d.name)
    if e in seen:
      raiseSystemProfileInvalid("'" & SecretFileStanzaTag & "' " & e &
        " is declared twice")
    seen.add(e)
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit or r.suCredentials.len == 0:
      continue
    let svc = credentialServiceOf(r.suName)
    if svc.len == 0:
      raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
        "' names credentials, but only a plain `<service>.service` unit " &
        "(no template instance) can load them")
    for c in r.suCredentials:
      if secretEntryPath(svc, c) notin seen:
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' loads the credential '" & c & "', but the profile declares " &
          "no `" & SecretFileStanzaTag & " { service = \"" & svc &
          "\"  name = \"" & c & "\" }`")

const
  StateDirectoryRoots* = ["/var/lib/", "/var/cache/", "/var/spool/",
                          "/var/log/", "/srv/"]
    ## Where a declared state directory may live (the FHS's variable-state
    ## locations). Everything else -- configuration, the store, packages'
    ## files, volatile or kernel file systems -- is either declared as a
    ## resource of its own or is not state a conversion moves.
  StateDirectoryExcluded* = ["/var/lib/repro/", "/var/cache/repro/",
                             "/var/lib/dpkg/", "/var/lib/apt/",
                             "/var/cache/apt/", "/var/lib/ucf/",
                             "/var/lib/systemd/"]
    ## Below a permitted root but never a service's state: Reprobuild's
    ## own state and the distribution's package and init databases.

proc stateDirectoryError*(path: string): string =
  ## Why `path` cannot be a declared state directory, or "" when it can.
  let canon = nonCanonicalPathError("stateDirectories path", path)
  if canon.len > 0:
    return canon
  for c in path:
    if ord(c) < 32 or ord(c) == 127 or c in {'\\', '"'}:
      return "stateDirectories path '" & path &
        "' contains a control character, a backslash or a quote"
  let asDir = path & "/"
  var under = false
  for root in StateDirectoryRoots:
    if asDir.startsWith(root) and asDir != root:
      under = true
  if not under:
    return "stateDirectories path '" & path & "' is not below one of " &
      StateDirectoryRoots.join(", ") & " (a directory of its own, not " &
      "the root itself)"
  for ex in StateDirectoryExcluded:
    if asDir.startsWith(ex) or ex.startsWith(asDir):
      return "stateDirectories path '" & path & "' overlaps " & ex &
        ", which is not a service's state"
  ""

proc parseStateDirectory*(unitName, entry: string): StateDirectoryDecl =
  ## One `"<keep|carry>:<path>"` entry. The disposition is required: a
  ## conversion destroys whatever is not kept or carried, so there is no
  ## default to fall back on.
  let colon = entry.find(':')
  let what = "systemd.systemUnit '" & unitName & "' stateDirectories entry '" &
    entry & "'"
  if colon <= 0:
    raiseSystemProfileInvalid(what & " must be written \"keep:<path>\" or " &
      "\"carry:<path>\"")
  case entry[0 ..< colon]
  of $sdKeep: result.disposition = sdKeep
  of $sdCarry: result.disposition = sdCarry
  else:
    raiseSystemProfileInvalid(what & ": '" & entry[0 ..< colon] &
      "' is not one of keep / carry")
  result.path = entry[colon + 1 .. ^1]
  let err = stateDirectoryError(result.path)
  if err.len > 0:
    raiseSystemProfileInvalid(what & ": " & err)

proc parseStateDirectories*(unitName: string;
                            entries: seq[string]): seq[StateDirectoryDecl] =
  for e in entries:
    result.add(parseStateDirectory(unitName, e))

proc renderStateDirectory*(d: StateDirectoryDecl): string =
  $d.disposition & ":" & d.path

proc stateDirectoryEntries*(r: SystemResource): seq[string] =
  ## The `stateDirectories` list as written in canonical text.
  if r.kind != srkSystemdSystemUnit: return
  for d in r.suStateDirectories:
    result.add(renderStateDirectory(d))

proc checkStateDirectories*(p: SystemProfile) =
  ## The profile-wide refusals of the state set (§11.1), shared by the text
  ## parser and the DSL adapter. A directory may be named by more than one
  ## unit (services sharing a database) only with the same disposition; a
  ## directory inside another declared one is refused, because keeping the
  ## outer and carrying the inner (or carrying both) has no single meaning.
  ## Raises `ESystemProfileInvalid`.
  var seen: seq[(string, StateDisposition, string)]
  for r in p.resources:
    if r.kind != srkSystemdSystemUnit: continue
    var own: seq[string]
    for d in r.suStateDirectories:
      if d.path in own:
        raiseSystemProfileInvalid("systemd.systemUnit '" & r.suName &
          "' declares the state directory " & d.path & " twice")
      own.add(d.path)
      for (path, disp, unit) in seen:
        if path == d.path:
          if disp != d.disposition:
            raiseSystemProfileInvalid("the state directory " & d.path &
              " is `" & $disp & "` for " & unit & " and `" &
              $d.disposition & "` for " & r.suName)
        elif (d.path & "/").startsWith(path & "/") or
             (path & "/").startsWith(d.path & "/"):
          raiseSystemProfileInvalid("the state directory " & d.path &
            " (" & r.suName & ") and " & path & " (" & unit &
            ") are nested; declare one of them")
      seen.add((d.path, d.disposition, r.suName))

const
  NetworkLinkKinds* = ["ipvlan", "macvlan", "dummy"]
    ## The link kinds a `linux.networkLink` may declare (§4.5).
  NetworkLinkFields* = ["name", "kind", "parentMac", "addresses",
                        "dnsServers", "dnsDomains", "address", "depends_on"]
    ## The fields a `linux.networkLink` stanza may carry.
  NetworkLinkUndeclarableFields* = ["gateway", "defaultRoute", "dhcp",
    "mtu", "parent", "parentMtu", "parentAddresses", "parentDhcp",
    "parentConnection", "globalDnsServers", "searchDomains",
    "dependsOnConnection"]
    ## Fields a link may NOT declare (§4.5 *What it may not declare*):
    ## parsed so the add-on's plan refuses each with `EAddOnOutOfScope`
    ## naming it, instead of the parser rejecting an unknown field.
  DefaultNetworkGuardTimeoutSec* = 300
    ## `networkGuard.timeout` when not declared (§8.5; §13 decision 101).
  MinNetworkGuardTimeoutSec* = 30
  MaxNetworkGuardTimeoutSec* = 3600

proc interfaceNameError*(what, name: string): string =
  ## Why `name` is not a valid Linux interface name, or "": 1 to 15 bytes
  ## (`IFNAMSIZ` - 1), no `/`, whitespace, `:` or control character, not
  ## `.` or `..` (`dev_valid_name` in the kernel's net/core/dev.c).
  if name.len == 0 or name.len > 15:
    return what & " '" & name & "' must be 1 to 15 characters (IFNAMSIZ)"
  if name in [".", ".."]:
    return what & " '" & name & "' is not a valid interface name"
  for c in name:
    if c in {'/', ':', ' ', '\t', '\n', '\r', '"', '\\'} or ord(c) < 33 or
        ord(c) > 126:
      return what & " '" & name & "' contains a character an interface " &
        "name may not hold"
  ""

proc cidrError*(what, value: string; requireHost = false): string =
  ## Why `value` is not an IPv4 or IPv6 address in CIDR form
  ## (`<address>/<prefix length>`), or "".
  let slash = value.find('/')
  if slash <= 0 or slash == value.len - 1:
    return what & " '" & value & "' is not in CIDR form (<address>/<length>)"
  var ip: IpAddress
  try:
    ip = parseIpAddress(value[0 ..< slash])
  except ValueError:
    return what & " '" & value & "' does not start with an IP address"
  var n = -1
  try: n = parseInt(value[slash + 1 .. ^1])
  except ValueError: discard
  let maxLen = if ip.family == IpAddressFamily.IPv4: 32 else: 128
  if n < 0 or n > maxLen or value[slash + 1 .. ^1] != $n:
    return what & " '" & value & "' has no valid prefix length (0 to " &
      $maxLen & ")"
  if $ip != value[0 ..< slash]:
    return what & " '" & value & "' is not written canonically (" & $ip &
      "/" & $n & ")"
  if requireHost and n == 0:
    return what & " '" & value & "' has a zero prefix length"
  ""

proc macAddressError*(what, mac: string): string =
  ## Why `mac` is not an Ethernet MAC written as six lowercase hex pairs
  ## separated by `:`, or "".
  let parts = mac.split(':')
  if parts.len != 6:
    return what & " '" & mac & "' is not a MAC address (xx:xx:xx:xx:xx:xx)"
  for p in parts:
    if p.len != 2: return what & " '" & mac & "' is not a MAC address"
    for c in p:
      if c notin {'0'..'9', 'a'..'f'}:
        return what & " '" & mac & "' must be lowercase hexadecimal"
  ""

proc dnsDomainError*(what, domain: string): string =
  ## Why `domain` is not a domain name as systemd-resolved takes a search
  ## or routing domain (optional leading `~`, LDH labels separated by
  ## `.`), or "".
  let d = if domain.startsWith("~"): domain[1 .. ^1] else: domain
  if d.len == 0 or d.len > 253:
    return what & " '" & domain & "' is not a domain name"
  for label in d.split('.'):
    if label.len == 0 or label.len > 63 or label[0] == '-' or
        label[^1] == '-':
      return what & " '" & domain & "' is not a domain name"
    for c in label:
      if c notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_'}:
        return what & " '" & domain & "' is not a domain name"
  ""

proc managedPrefixError*(prefix: string): string =
  ## Why `prefix` cannot be a managed `/etc` prefix, or "" when it can.
  ## A prefix is written as the add-on reads it: `/etc/name/` for a
  ## subtree, `/etc/name` for that exact path (or the subtree below it).
  ## It must be canonical (`nonCanonicalPathError`): `isUnderManagedPrefix`
  ## and the class-directory check below compare text, so `/etc//ssh/` or
  ## `/etc/./systemd/system/` would match nothing they should.
  let canon = nonCanonicalPathError("managed prefix", prefix,
                                    allowTrailingSlash = true)
  if canon.len > 0:
    return canon
  if not prefix.startsWith("/etc/") and not prefix.startsWith("/usr/local/etc/"):
    return "managed prefix '" & prefix & "' is not below /etc/ or /usr/local/etc/"
  if prefix == "/etc/" or prefix == "/usr/local/etc/":
    return "managed prefix '" & prefix & "' would claim the whole directory"
  for seg in prefix.split('/'):
    if seg == "..":
      return "managed prefix '" & prefix & "' contains a '..' segment"
  for c in prefix:
    if ord(c) < 32 or c == '\\':
      return "managed prefix '" & prefix & "' contains a control character"
  let asDir = if prefix.endsWith("/"): prefix else: prefix & "/"
  for d in AddOnClassDirectories:
    if asDir == d or asDir.startsWith(d) or d.startsWith(asDir):
      return "managed prefix '" & prefix & "' overlaps " & d &
        ", which is reached through its own class and is never a " &
        "managed prefix"
  for d in UnitSearchDirectories:
    if asDir == d or asDir.startsWith(d) or d.startsWith(asDir):
      return "managed prefix '" & prefix & "' overlaps " & d &
        ", a directory systemd loads units, generators or presets from; " &
        "units are reached only through the unit and drop-in classes"
  ""

proc omarchyAccountNameError*(name: string): string =
  ## Why `name` cannot name a login account, or "" when it can: 1 to 32
  ## bytes of letters, digits, `_`, `-` and `.`, not starting with `-` or
  ## `.` (the portable subset useradd(8) and systemd-sysusers accept). The
  ## name is looked up in the password database, so anything outside it
  ## could only be a typing error or an attempt to smuggle a path.
  if name.len == 0 or name.len > 32:
    return "omarchyAccount '" & name & "' must be 1 to 32 characters"
  if name[0] in {'-', '.'}:
    return "omarchyAccount '" & name & "' must not start with '-' or '.'"
  for c in name:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}:
      return "omarchyAccount '" & name & "' may hold only letters, " &
        "digits, '_', '-' and '.'"
  ""

proc rootSnapshotValueError*(rawValue: string): string =
  ## Why `rawValue` is not a `rootSnapshot` value of the text form (a
  ## quoted `required`, `ifConfigured` or `off`, §8.5); "" when it is.
  let v = rawValue.strip()
  if v.len < 2 or v[0] != '"' or v[^1] != '"':
    return "'" & AddOnStanzaTag & "' rootSnapshot must be a quoted " &
      "string (\"required\", \"ifConfigured\" or \"off\"), got: " & rawValue
  let name = v[1 ..< v.len - 1]
  for s in RootSnapshotSetting:
    if $s == name: return ""
  "'" & AddOnStanzaTag & "' rootSnapshot '" & name & "' is not one of " &
    "required, ifConfigured, off"

proc parseRootSnapshotSetting*(rawValue: string): RootSnapshotSetting =
  ## The setting a valid quoted value names (`rootSnapshotValueError` is
  ## "" for it); raises `ESystemProfileInvalid` otherwise.
  let err = rootSnapshotValueError(rawValue)
  if err.len > 0: raiseSystemProfileInvalid(err)
  let v = rawValue.strip()
  let name = v[1 ..< v.len - 1]
  for s in RootSnapshotSetting:
    if $s == name: return s

proc parseNetworkGuardStanza*(body: string): NetworkGuardSettings =
  ## The nested `networkGuard { timeout = 300  keep = ["eno1
  ## 192.168.100.0/24"]  outOfBand = ["wt0"] }` (§8.5): what can be
  ## checked without the rest of the profile or the host. A `keep` string
  ## is `<interface> <prefix>` with exactly one space.
  result.declared = true
  var seen: seq[string]
  for assignment in splitFieldAssignments(body):
    let eq = assignment.find('=')
    if eq < 0:
      raiseSystemProfileInvalid("expected 'key = value' in 'networkGuard', " &
        "got: '" & assignment & "'")
    let key = assignment[0 ..< eq].strip()
    let rawValue = assignment[eq + 1 .. ^1].strip()
    if key in seen:
      raiseSystemProfileInvalid("'networkGuard' declares " & key & " twice")
    seen.add(key)
    case key
    of "timeout":
      var secs = 0
      try:
        secs = parseInt(rawValue.strip(chars = {'"', ' '}))
      except ValueError:
        raiseSystemProfileInvalid("'networkGuard' timeout '" & rawValue &
          "' is not a whole number of seconds")
      if secs notin MinNetworkGuardTimeoutSec .. MaxNetworkGuardTimeoutSec:
        raiseSystemProfileInvalid("'networkGuard' timeout " & $secs &
          " must be between " & $MinNetworkGuardTimeoutSec & " and " &
          $MaxNetworkGuardTimeoutSec & " seconds")
      result.timeoutSec = secs
    of "keep":
      for k in parseListLiteral(rawValue):
        let parts = k.split(' ')
        if parts.len != 2:
          raiseSystemProfileInvalid("'networkGuard' keep entry '" & k &
            "' is not '<interface> <prefix>' with one space")
        var err = interfaceNameError("'networkGuard' keep interface",
                                     parts[0])
        if err.len == 0:
          err = cidrError("'networkGuard' keep prefix", parts[1])
        if err.len > 0: raiseSystemProfileInvalid(err)
        result.keep.add(NetworkGuardKeep(iface: parts[0], prefix: parts[1]))
    of "outOfBand":
      for l in parseListLiteral(rawValue):
        let err = interfaceNameError("'networkGuard' outOfBand link", l)
        if err.len > 0: raiseSystemProfileInvalid(err)
        if l notin result.outOfBand: result.outOfBand.add(l)
    else:
      raiseSystemProfileInvalid("'networkGuard' has no field '" & key &
        "' (known: timeout, keep, outOfBand)")

proc splitNestedNetworkGuard(body: string):
    tuple[rest: string; guard: string; found: bool] =
  ## Cut the one nested `networkGuard { ... }` block out of an `addOn`
  ## body (outside quotes), returning the body without it and the block's
  ## own body. A second one, or a nested block of any other name, is
  ## refused.
  result.rest = body
  var i = 0
  var inQuote = false
  while i < result.rest.len:
    let c = result.rest[i]
    if c == '"': inQuote = not inQuote
    elif not inQuote and c == '{':
      # The head is the identifier just before the brace.
      var h = i - 1
      while h >= 0 and result.rest[h] in {' ', '\t', '\r', '\n'}: dec h
      var start = h
      while start >= 0 and result.rest[start] in IdentChars: dec start
      let head = result.rest[start + 1 .. h]
      if head != "networkGuard":
        raiseSystemProfileInvalid("'" & AddOnStanzaTag & "' may nest only " &
          "a 'networkGuard' block, got '" & head & "'")
      if result.found:
        raiseSystemProfileInvalid("'" & AddOnStanzaTag & "' declares " &
          "networkGuard twice")
      var j = i + 1
      var q = false
      while j < result.rest.len:
        if result.rest[j] == '"': q = not q
        elif not q and result.rest[j] == '{':
          raiseSystemProfileInvalid("'networkGuard' may not nest a block")
        elif not q and result.rest[j] == '}': break
        inc j
      if j >= result.rest.len:
        raiseSystemProfileInvalid("'networkGuard' block is not closed")
      result.guard = result.rest[i + 1 ..< j]
      result.found = true
      result.rest = result.rest[0 .. start] & result.rest[j + 1 .. ^1]
      i = start + 1
      continue
    inc i

proc parseAddOnStanza*(body: string): AddOnSettings =
  ## The `addOn { managedEtcPrefixes = [...] }` stanza, with its optional
  ## nested `networkGuard { ... }` (§8.5).
  result.declared = true
  let nested = splitNestedNetworkGuard(body)
  if nested.found:
    result.networkGuard = parseNetworkGuardStanza(nested.guard)
  let body = nested.rest
  for assignment in splitFieldAssignments(body):
    let eq = assignment.find('=')
    if eq < 0:
      raiseSystemProfileInvalid("expected 'key = value' in '" &
        AddOnStanzaTag & "', got: '" & assignment & "'")
    let key = assignment[0 ..< eq].strip()
    let rawValue = assignment[eq + 1 .. ^1].strip()
    case key
    of "managedEtcPrefixes":
      for p in parseListLiteral(rawValue):
        let err = managedPrefixError(p)
        if err.len > 0:
          raiseSystemProfileInvalid(err)
        if p notin result.managedEtcPrefixes:
          result.managedEtcPrefixes.add(p)
    of "confirmTimeout":
      var secs = 0
      try:
        secs = parseInt(rawValue.strip(chars = {'"', ' '}))
      except ValueError:
        raiseSystemProfileInvalid("'" & AddOnStanzaTag & "' confirmTimeout '" &
          rawValue & "' is not a whole number of seconds")
      if secs notin 1 .. MaxConfirmTimeoutSec:
        raiseSystemProfileInvalid("'" & AddOnStanzaTag & "' confirmTimeout " &
          $secs & " must be between 1 and " & $MaxConfirmTimeoutSec & " seconds")
      result.confirmTimeoutSec = secs
    of "omarchyAccount":
      if result.omarchyAccount.len > 0:
        raiseSystemProfileInvalid("'" & AddOnStanzaTag &
          "' declares omarchyAccount twice")
      let v = rawValue.strip()
      if v.len < 2 or v[0] != '"' or v[^1] != '"':
        raiseSystemProfileInvalid("'" & AddOnStanzaTag & "' omarchyAccount " &
          "must be a quoted string, got: " & rawValue)
      let name = v[1 ..< v.len - 1]
      let err = omarchyAccountNameError(name)
      if err.len > 0:
        raiseSystemProfileInvalid(err)
      result.omarchyAccount = name
    of "rootSnapshot":
      if result.rootSnapshotDeclared:
        raiseSystemProfileInvalid("'" & AddOnStanzaTag &
          "' declares rootSnapshot twice")
      let err = rootSnapshotValueError(rawValue)
      if err.len > 0:
        raiseSystemProfileInvalid(err)
      result.rootSnapshot = parseRootSnapshotSetting(rawValue)
      result.rootSnapshotDeclared = true
    else:
      raiseSystemProfileInvalid("'" & AddOnStanzaTag &
        "' has no field '" & key & "' (known: managedEtcPrefixes, " &
        "confirmTimeout, omarchyAccount, rootSnapshot, networkGuard)")

proc isUnderManagedPrefix*(path, prefix: string): bool =
  ## Does `prefix` (as declared, see `managedPrefixError`) cover `path`?
  if prefix.endsWith("/"):
    path.startsWith(prefix)
  else:
    path == prefix or path.startsWith(prefix & "/")

proc stanzaBounds(clean: string):
    seq[tuple[head, brace, close: int]] =
  ## The stanzas of comment-stripped text, as offsets: where the kind tag
  ## starts, its `{`, and the matching `}`. There is no nesting in this
  ## format. A `}` inside a double-quoted value is skipped — required for
  ## kinds whose content carries JS / shell bodies (`linux.polkitRule
  ## content = "polkit.addRule(function() { ... });"`) and for any
  ## multi-line value. Raises `ESystemProfileInvalid` on a head with no
  ## `{` or a block with no `}`.
  var pos = 0
  while pos < clean.len:
    # Skip whitespace to the next stanza head.
    while pos < clean.len and clean[pos] in {' ', '\t', '\r', '\n'}:
      inc pos
    if pos >= clean.len:
      break
    let braceIdx = clean.find('{', pos)
    if braceIdx < 0:
      let trailing = clean[pos .. ^1].strip()
      if trailing.len > 0:
        raiseSystemProfileInvalid("resource '" & trailing &
          "' must be followed by a '{' block")
      break
    var closeIdx = -1
    var i = braceIdx + 1
    var inQuote = false
    # Only the `addOn` stanza nests a block (its `networkGuard`, §8.5):
    # every other stanza ends at its first unquoted `}`, as it always has.
    let nests = clean[pos ..< braceIdx].strip() == AddOnStanzaTag
    var depth = 0
    while i < clean.len:
      let c = clean[i]
      if c == '"':
        inQuote = not inQuote
      elif not inQuote and nests and c == '{':
        inc depth
      elif not inQuote and c == '}':
        if depth > 0:
          dec depth
        else:
          closeIdx = i
          break
      inc i
    if closeIdx < 0:
      raiseSystemProfileInvalid("resource '" &
        clean[pos ..< braceIdx].strip() & "' block is not closed with '}'")
    result.add((head: pos, brace: braceIdx, close: closeIdx))
    pos = closeIdx + 1

proc systemProfileStanzaLineSpans*(text: string;
                                   lineEnding = "\n"):
    seq[tuple[startLine, endLine: int]] =
  ## The 0-based line of each stanza's kind tag and of its closing `}`, in
  ## file order, found by the SAME quote-aware walk `parseSystemProfile`
  ## uses. The text editor (`intent.stanzaSpans`) pairs these with the
  ## parsed resources, so a value holding a `{`, a `}`, a `#` or a blank
  ## line cannot make the editor and the parser disagree on where a stanza
  ## ends. Lines are counted by `lineEnding` exactly — the ending the
  ## editor split the file on — so a value holding the OTHER ending (a
  ## `\r\n` inside an LF profile, a bare `\n` inside a CRLF one) does not
  ## count as a line to one side and not the other.
  doAssert lineEnding in ["\n", "\r\n"]
  let clean = stripComments(text)
  var line = 0
  var at = 0
  proc lineOf(offset: int): int =
    while at < offset:
      if clean[at] == '\n' and
          (lineEnding == "\n" or (at > 0 and clean[at - 1] == '\r')):
        inc line
      inc at
    line
  for span in stanzaBounds(clean):
    # The `addOn` stanza is not a resource: the editor pairs spans with
    # parsed resources by ordinal, so it is left out here as it is there.
    if clean[span.head ..< span.brace].strip() in
        [AddOnStanzaTag, SecretFileStanzaTag]:
      continue
    let s = lineOf(span.head)
    let e = lineOf(span.close)
    result.add((startLine: s, endLine: e))

proc parseNetworkLinkFields*(fields, rawFields: Table[string, string]):
    SystemResource =
  ## A `linux.networkLink` stanza's typed resource (§4.5). Strict: a
  ## field outside `NetworkLinkFields` and `NetworkLinkUndeclarableFields`
  ## is refused here. What the class may not declare is kept, for the
  ## add-on's plan to refuse by name (`nlUndeclarable`); so is a DNS
  ## domain that is not routing-only and a DNS server with no routing
  ## domain, which are a global search domain and a global server.
  for k in fields.keys:
    if k notin NetworkLinkFields and k notin NetworkLinkUndeclarableFields:
      raiseSystemProfileInvalid("linux.networkLink has no field '" & k &
        "' (known: " & NetworkLinkFields[0 .. 5].join(", ") & ")")
  if "name" notin fields:
    raiseSystemProfileInvalid("linux.networkLink is missing required " &
      "field 'name'")
  let name = fields["name"]
  var err = interfaceNameError("linux.networkLink name", name)
  if err.len > 0: raiseSystemProfileInvalid(err)
  let kind = if "kind" in fields: fields["kind"] else: ""
  if kind notin NetworkLinkKinds:
    raiseSystemProfileInvalid("linux.networkLink '" & name & "' kind '" &
      kind & "' is not one of " & NetworkLinkKinds.join(", "))
  result = SystemResource(kind: srkLinuxNetworkLink, nlName: name,
                          nlKind: kind)
  let mac = if "parentMac" in fields: fields["parentMac"] else: ""
  if kind == "dummy":
    if mac.len > 0:
      raiseSystemProfileInvalid("linux.networkLink '" & name & "': a " &
        "dummy link has no parent, so no parentMac")
  else:
    if mac.len == 0:
      raiseSystemProfileInvalid("linux.networkLink '" & name & "': an " &
        kind & " link names its parent by parentMac")
    err = macAddressError("linux.networkLink parentMac", mac)
    if err.len > 0: raiseSystemProfileInvalid(err)
    result.nlParentMac = mac
  if "addresses" in rawFields:
    for a in parseListLiteral(rawFields["addresses"]):
      err = cidrError("linux.networkLink '" & name & "' address", a,
                      requireHost = true)
      if err.len > 0: raiseSystemProfileInvalid(err)
      if a in result.nlAddresses:
        raiseSystemProfileInvalid("linux.networkLink '" & name &
          "' lists address " & a & " twice")
      result.nlAddresses.add(a)
  if result.nlAddresses.len == 0:
    raiseSystemProfileInvalid("linux.networkLink '" & name & "' declares " &
      "no address; the class exists to add one (§4.5)")
  if "dnsServers" in rawFields:
    for d in parseListLiteral(rawFields["dnsServers"]):
      try: discard parseIpAddress(d)
      except ValueError:
        raiseSystemProfileInvalid("linux.networkLink '" & name &
          "' dnsServers entry '" & d & "' is not an IP address")
      result.nlDnsServers.add(d)
  if "dnsDomains" in rawFields:
    for d in parseListLiteral(rawFields["dnsDomains"]):
      err = dnsDomainError("linux.networkLink '" & name & "' dnsDomains entry", d)
      if err.len > 0: raiseSystemProfileInvalid(err)
      if d.startsWith("~"):
        result.nlDnsDomains.add(d)
      else:
        # A domain without `~` is a search domain for every name on the
        # host: global, so not declarable (§4.5).
        result.nlUndeclarable.add(("searchDomains", d))
  if result.nlDnsDomains.len > 0 and result.nlDnsServers.len == 0:
    raiseSystemProfileInvalid("linux.networkLink '" & name & "' routes " &
      "domains to DNS but names no dnsServers")
  if result.nlDnsServers.len > 0 and result.nlDnsDomains.len == 0:
    # A server with no routing-only domain serves every name: global.
    result.nlUndeclarable.add(("globalDnsServers",
                               result.nlDnsServers.join(",")))
  for f in NetworkLinkUndeclarableFields:
    if f in fields:
      result.nlUndeclarable.add((f, fields[f]))

proc networkGuardProblem*(p: SystemProfile): string =
  ## Why the profile's `linux.networkLink` objects and its `networkGuard`
  ## do not fit together (§8.5; §13 decision 97), or "": a profile that
  ## declares a network object must declare `networkGuard` with at least
  ## one `keep` entry or `outOfBand` link, and no `keep` interface or
  ## `outOfBand` link may be a link the profile itself declares. Checked
  ## when the profile is parsed and again at plan time.
  var links: seq[string]
  for r in p.resources:
    if r.kind == srkLinuxNetworkLink: links.add(r.nlName)
  let g = p.addOn.networkGuard
  if links.len > 0 and (not g.declared or
                        (g.keep.len == 0 and g.outOfBand.len == 0)):
    return "the profile declares linux.networkLink " & links.join(", ") &
      " but no `addOn { networkGuard { ... } }` with a `keep` entry or an " &
      "`outOfBand` link; the guard must check something besides the SSH " &
      "session (§8.5, §13 decision 97)"
  for k in g.keep:
    if k.iface in links:
      return "networkGuard keep names " & k.iface & ", a link this " &
        "profile declares; the guard checks what the profile does not own"
  for l in g.outOfBand:
    if l in links:
      return "networkGuard outOfBand names " & l & ", a link this " &
        "profile declares; the guard checks what the profile does not own"
  ""

proc checkNetworkGuardDeclared(p: SystemProfile) =
  let why = networkGuardProblem(p)
  if why.len > 0: raiseSystemProfileInvalid(why)

proc parseSystemProfile*(text: string; addOnDefaults = false;
                         stored = false): SystemProfile =
  ## Parse the declarative `system.nim` text into a `SystemProfile`.
  ## Raises `ESystemProfileInvalid` on any structural error or an
  ## unknown / deferred resource kind. Brace-aware: a stanza body may
  ## be on one line (`kind { k = v }`) or spread across many.
  ##
  ## With `addOnDefaults` the add-on realisation's defaults are applied as
  ## each resource is read (`applyAddOnServiceFloor`): what every add-on
  ## path that reads a user profile parses with, so a unit is rendered the
  ## same way wherever the add-on renders it.
  ##
  ## With `stored` the text is a generation the add-on stored, which the
  ## engine that applied it already judged under its floor version: its
  ## drop-ins are not judged again under today's (`checkFloorDropIns`),
  ## which would wedge a host on a generation it installed (§10.1).
  # Strip comments globally (quote state carried across lines), then walk
  # by `{` / `}` braces. The bytes of a quoted value reach `unquote`
  # unchanged: no line splitting, so a `\r` inside a value survives too.
  let clean = stripComments(text)
  for span in stanzaBounds(clean):
    let braceIdx = span.brace
    let closeIdx = span.close
    let kindTag = clean[span.head ..< braceIdx].strip()
    if kindTag == AddOnStanzaTag:
      # The add-on's profile-wide declaration: parsed by its own routine
      # because it is not a resource and has no address.
      if result.addOn.declared:
        raiseSystemProfileInvalid("a profile may carry one '" &
          AddOnStanzaTag & "' stanza, not two")
      result.addOn = parseAddOnStanza(clean[braceIdx + 1 ..< closeIdx])
      continue
    if kindTag == SecretFileStanzaTag:
      # Not a resource either (`SecretFileDecl`): no address, no driver.
      result.secretFiles.add(parseSecretFileStanza(
        clean[braceIdx + 1 ..< closeIdx]))
      continue
    var srk: SystemResourceKind
    case kindTag
    of $srkWindowsRegistryValue: srk = srkWindowsRegistryValue
    of $srkWindowsOptionalFeature: srk = srkWindowsOptionalFeature
    of $srkWindowsCapability: srk = srkWindowsCapability
    of $srkWindowsService: srk = srkWindowsService
    of $srkWindowsScheduledTask: srk = srkWindowsScheduledTask
    of $srkWindowsVsInstaller: srk = srkWindowsVsInstaller
    of $srkWindowsFirewallRule: srk = srkWindowsFirewallRule
    of $srkWindowsAcl: srk = srkWindowsAcl
    of $srkMacosSystemDefault: srk = srkMacosSystemDefault
    of $srkSystemdSystemUnit: srk = srkSystemdSystemUnit
    of $srkLaunchdSystemDaemon: srk = srkLaunchdSystemDaemon
    of $srkFsSystemFile: srk = srkFsSystemFile
    of $srkFsSystemDirectory: srk = srkFsSystemDirectory
    of $srkEnvSystemVariable: srk = srkEnvSystemVariable
    of $srkPasswdUser: srk = srkPasswdUser
    of $srkOsTimezone: srk = srkOsTimezone
    of $srkOsHostname: srk = srkOsHostname
    of $srkLinuxSysctl: srk = srkLinuxSysctl
    of $srkLinuxUdevRule: srk = srkLinuxUdevRule
    of $srkLinuxPolkitRule: srk = srkLinuxPolkitRule
    of $srkLinuxTmpfilesRule: srk = srkLinuxTmpfilesRule
    of $srkLinuxSudoersRule: srk = srkLinuxSudoersRule
    of $srkPasswdGroup: srk = srkPasswdGroup
    of $srkLinuxNixDaemonSetting: srk = srkLinuxNixDaemonSetting
    of $srkSystemdSystemTimer: srk = srkSystemdSystemTimer
    of $srkLinuxFirewallRule: srk = srkLinuxFirewallRule
    of $srkLinuxNixosSystemModule: srk = srkLinuxNixosSystemModule
    of $srkMacosDarwinSystemModule: srk = srkMacosDarwinSystemModule
    of $srkLinuxFhsSandbox: srk = srkLinuxFhsSandbox
    of $srkLinuxDpkgDiversion: srk = srkLinuxDpkgDiversion
    of $srkSystemdUnitState: srk = srkSystemdUnitState
    of $srkLinuxAddOnTool: srk = srkLinuxAddOnTool
    of $srkSystemdSystemDropIn: srk = srkSystemdSystemDropIn
    of $srkLinuxSysusersEntry: srk = srkLinuxSysusersEntry
    of $srkLinuxNetworkLink: srk = srkLinuxNetworkLink
    else:
      raiseSystemProfileInvalid("unknown system resource kind '" &
        kindTag & "'")
    let bodyText = clean[braceIdx + 1 ..< closeIdx]
    # Collect `key = value` assignments. The RAW value (before
    # `unquote`) is kept so a `[...]` list field can be parsed with
    # `parseListLiteral`; a scalar field uses the unquoted form.
    var fields = initTable[string, string]()
    var rawFields = initTable[string, string]()
    for assignment in splitFieldAssignments(bodyText):
      let eq = assignment.find('=')
      if eq < 0:
        raiseSystemProfileInvalid("expected 'key = value' in resource '" &
          kindTag & "', got: '" & assignment & "'")
      let key = assignment[0 ..< eq].strip()
      let rawValue = assignment[eq + 1 .. ^1].strip()
      rawFields[key] = rawValue
      fields[key] = unquote(rawValue)
    # Build the typed resource.
    proc need(k: string): string =
      if k notin fields:
        raiseSystemProfileInvalid("resource '" & kindTag &
          "' is missing required field '" & k & "'")
      fields[k]
    var res: SystemResource
    case srk
    of srkWindowsRegistryValue:
      let key = need("key")
      if not isHklmKey(key):
        raiseSystemProfileInvalid("windows.registryValue requires an " &
          "HKLM key (scope=system); got '" & key &
          "' — HKCU values are home-scope resources")
      let valueKindTag =
        if "kind" in fields: fields["kind"] else: "string"
      if not isKnownSystemRegistryValueKind(valueKindTag):
        raiseSystemProfileInvalid("windows.registryValue 'kind' '" &
          valueKindTag & "' is not a known typed value kind")
      res = SystemResource(kind: srkWindowsRegistryValue,
        regKey: key,
        regName: (if "name" in fields: fields["name"] else: ""),
        regValueKind: systemRegistryValueKindFromString(valueKindTag),
        regValueLiteral: (if "value" in fields: fields["value"] else: ""))
    of srkWindowsOptionalFeature:
      res = SystemResource(kind: srkWindowsOptionalFeature,
        featureName: need("name"),
        featureEnabled:
          if "enabled" in fields: parseBoolField("enabled",
            fields["enabled"]) else: true)
    of srkWindowsCapability:
      res = SystemResource(kind: srkWindowsCapability,
        capabilityName: need("name"),
        capabilityInstalled:
          if "installed" in fields: parseBoolField("installed",
            fields["installed"]) else: true)
    of srkWindowsService:
      let st =
        if "startType" in fields: fields["startType"] else: "Automatic"
      if st notin ["Automatic", "Manual", "Disabled"]:
        raiseSystemProfileInvalid("windows.service startType '" & st &
          "' is not one of Automatic / Manual / Disabled")
      let stateStr =
        if "state" in fields: fields["state"].toLowerAscii() else: "running"
      if stateStr notin ["running", "stopped"]:
        raiseSystemProfileInvalid("windows.service state '" & stateStr &
          "' is not one of Running / Stopped")
      # Windows-System-Resources Phase B: the four new optional fields.
      # Each is "default = leave unmanaged" — the parser accepts a
      # stanza that omits them (the back-compat case) and the SystemResource
      # carries the absent value as empty string / 0 / empty seq.
      let svcName = need("name")
      let svcDisplay =
        if "displayName" in fields: fields["displayName"] else: ""
      let svcBinPath =
        if "binPath" in fields: fields["binPath"] else: ""
      var svcRecovery: seq[WindowsServiceRecoverySpec] = @[]
      if "recoveryActions" in rawFields:
        let tokens = parseListLiteral(rawFields["recoveryActions"])
        if tokens.len > 3:
          raiseSystemProfileInvalid("windows.service '" & svcName &
            "' recoveryActions has " & $tokens.len &
            " entries — sc.exe failure consumes at most 3 slots")
        for tok in tokens:
          let sep = tok.find(':')
          if sep <= 0 or sep == tok.len - 1:
            raiseSystemProfileInvalid("windows.service '" & svcName &
              "' recoveryActions entry '" & tok &
              "' is malformed (expected '<action>:<delayMs>')")
          let actionTok = tok[0 ..< sep]
          let delayStr = tok[sep + 1 .. ^1]
          if not isKnownWindowsServiceRecoveryActionToken(actionTok):
            raiseSystemProfileInvalid("windows.service '" & svcName &
              "' recoveryActions entry '" & tok &
              "' names an unknown action '" & actionTok &
              "' (expected restart / runcommand / reboot / none)")
          var delayMs: int
          try:
            delayMs = parseInt(delayStr)
          except ValueError:
            raiseSystemProfileInvalid("windows.service '" & svcName &
              "' recoveryActions entry '" & tok &
              "' has a non-integer delay '" & delayStr & "'")
          if delayMs < 0:
            raiseSystemProfileInvalid("windows.service '" & svcName &
              "' recoveryActions entry '" & tok &
              "' has a negative delay (must be >= 0)")
          svcRecovery.add(WindowsServiceRecoverySpec(
            action: windowsServiceRecoveryActionFromToken(actionTok),
            delayMs: delayMs))
      var svcRecoveryReset = 0
      if "recoveryResetSeconds" in fields:
        let raw = fields["recoveryResetSeconds"].strip()
        try:
          svcRecoveryReset = parseInt(raw)
        except ValueError:
          raiseSystemProfileInvalid("windows.service '" & svcName &
            "' recoveryResetSeconds '" & raw & "' is not an integer")
        if svcRecoveryReset < 0:
          raiseSystemProfileInvalid("windows.service '" & svcName &
            "' recoveryResetSeconds '" & raw &
            "' is negative (must be >= 0)")
      res = SystemResource(kind: srkWindowsService,
        serviceName: svcName,
        serviceStartType: st,
        serviceRunning: stateStr == "running",
        serviceDisplayName: svcDisplay,
        serviceBinPath: svcBinPath,
        serviceRecoveryActions: svcRecovery,
        serviceRecoveryResetSeconds: svcRecoveryReset)
    of srkWindowsScheduledTask:
      # Windows-System-Resources Phase C: every layer in the
      # closed-set defence chain (template / text parser / adapter /
      # broker validator) re-checks the same shape so a bypass through
      # any one path still fails closed. The text parser is layer 2.
      let wstTaskName = need("taskName")
      if wstTaskName.len == 0:
        raiseSystemProfileInvalid("windows.scheduledTask requires a " &
          "non-empty taskName")
      let wstExecutable = need("executable")
      if wstExecutable.len == 0:
        raiseSystemProfileInvalid("windows.scheduledTask '" & wstTaskName &
          "' requires a non-empty executable")
      let wstArguments =
        if "arguments" in rawFields: parseListLiteral(rawFields["arguments"])
        else: @[]
      let wstWorkingDirectory =
        if "workingDirectory" in fields: fields["workingDirectory"] else: ""
      let wstRunAsUser =
        if "runAsUser" in fields: fields["runAsUser"] else: "SYSTEM"
      let wstRunWithHighest =
        if "runWithHighestPrivileges" in fields:
          parseBoolField("runWithHighestPrivileges",
            fields["runWithHighestPrivileges"])
        else: wstRunAsUser == "SYSTEM"
      let wstEnabled =
        if "enabled" in fields: parseBoolField("enabled",
          fields["enabled"]) else: true
      # `schedule` arrives as a single-element list literal under the
      # canonical wire-token convention (`<kind>:<payload>`). A missing
      # field is a hard error — the spec requires the trigger.
      if "schedule" notin rawFields:
        raiseSystemProfileInvalid("windows.scheduledTask '" & wstTaskName &
          "' is missing required field 'schedule'")
      let scheduleTokens = parseListLiteral(rawFields["schedule"])
      if scheduleTokens.len != 1:
        raiseSystemProfileInvalid("windows.scheduledTask '" & wstTaskName &
          "' schedule must be a single-element list (got " &
          $scheduleTokens.len & " entries)")
      var wstSchedule: ScheduledTaskScheduleSpec
      try:
        wstSchedule = decodeScheduledTaskScheduleToken(scheduleTokens[0])
      except ValueError as e:
        raiseSystemProfileInvalid("windows.scheduledTask '" & wstTaskName &
          "' schedule: " & e.msg)
      res = SystemResource(kind: srkWindowsScheduledTask,
        wstTaskName: wstTaskName,
        wstExecutable: wstExecutable,
        wstArguments: wstArguments,
        wstWorkingDirectory: wstWorkingDirectory,
        wstRunAsUser: wstRunAsUser,
        wstRunWithHighestPrivileges: wstRunWithHighest,
        wstSchedule: wstSchedule,
        wstEnabled: wstEnabled)
    of srkWindowsVsInstaller:
      let workloads =
        if "workloads" in rawFields: parseListLiteral(rawFields["workloads"])
        else: @[]
      let components =
        if "components" in rawFields: parseListLiteral(rawFields["components"])
        else: @[]
      res = SystemResource(kind: srkWindowsVsInstaller,
        vsEdition: need("edition"),
        vsChannel: (if "channel" in fields: fields["channel"]
                    else: "Release"),
        vsInstallPath: (if "installPath" in fields: fields["installPath"]
                        else: ""),
        vsWorkloads: workloads,
        vsComponents: components,
        vsStrict: (if "strict" in fields: parseBoolField("strict",
          fields["strict"]) else: false))
    of srkWindowsFirewallRule:
      let fname = need("name")
      let displayName =
        if "displayName" in fields: fields["displayName"] else: ""
      let protocol = need("protocol")
      if protocol notin FirewallProtocols:
        raiseSystemProfileInvalid("windows.firewallRule protocol '" &
          protocol & "' is not one of " & FirewallProtocols.join(" / "))
      let direction = need("direction")
      if direction notin FirewallDirections:
        raiseSystemProfileInvalid("windows.firewallRule direction '" &
          direction & "' is not one of " &
          FirewallDirections.join(" / "))
      let action = need("action")
      if action notin FirewallActions:
        raiseSystemProfileInvalid("windows.firewallRule action '" &
          action & "' is not one of " & FirewallActions.join(" / "))
      let localPort =
        if "localPort" in fields: fields["localPort"] else: ""
      if not isSafeFirewallIdentifier(fname):
        raiseSystemProfileInvalid("windows.firewallRule name '" & fname &
          "' contains characters outside the firewall-identifier " &
          "charset (letters, digits, '.', '-', '_', space)")
      if displayName.len > 0 and not isSafeFirewallDisplayName(displayName):
        raiseSystemProfileInvalid("windows.firewallRule displayName '" &
          displayName & "' contains a single-quote or control character")
      if localPort.len > 0 and not isSafeFirewallPort(localPort):
        raiseSystemProfileInvalid("windows.firewallRule localPort '" &
          localPort & "' is not a port number, port range, comma list, " &
          "or 'Any'")
      res = SystemResource(kind: srkWindowsFirewallRule,
        fwName: fname,
        fwDisplayName: displayName,
        fwProtocol: protocol,
        fwDirection: direction,
        fwAction: action,
        fwLocalPort: localPort,
        fwEnabled:
          if "enabled" in fields: parseBoolField("enabled",
            fields["enabled"]) else: true)
    of srkWindowsAcl:
      let aclPath = need("path")
      if not isSafeAclPath(aclPath):
        raiseSystemProfileInvalid("windows.acl path '" & aclPath &
          "' contains characters outside the safe-path charset " &
          "(no '..' segment, no quote / shell metacharacter / " &
          "control character)")
      let aclOwner =
        if "owner" in fields: fields["owner"] else: ""
      if aclOwner.len > 0 and not isSafeAclPrincipal(aclOwner):
        raiseSystemProfileInvalid("windows.acl owner '" & aclOwner &
          "' contains characters outside the principal charset " &
          "(letters, digits, '\\', ' ', '.', '-', '_', '@')")
      let inheritanceMode =
        if "inheritanceMode" in fields: fields["inheritanceMode"]
        else: ""
      if inheritanceMode.len > 0 and
         inheritanceMode notin AclInheritanceModes:
        raiseSystemProfileInvalid("windows.acl inheritanceMode '" &
          inheritanceMode & "' is not one of " &
          AclInheritanceModes.join(" / "))
      let entries =
        if "accessControlEntries" in rawFields:
          parseListLiteral(rawFields["accessControlEntries"])
        else: @[]
      if entries.len == 0:
        raiseSystemProfileInvalid("windows.acl '" & aclPath &
          "' requires a non-empty accessControlEntries list")
      for e in entries:
        if not isSafeAclEntry(e):
          raiseSystemProfileInvalid("windows.acl entry '" & e &
            "' is not a safe `<principal>:<perms>` ACE spec " &
            "(principal must be in the NTAccount / SID charset; " &
            "perms must use only icacls permission codes, '(', " &
            "')', ',', ' ')")
      res = SystemResource(kind: srkWindowsAcl,
        aclPath: aclPath,
        aclOwner: aclOwner,
        aclEntries: entries,
        aclInheritanceMode: inheritanceMode)
    of srkMacosSystemDefault:
      res = SystemResource(kind: srkMacosSystemDefault,
        sdDomain: need("domain"),
        sdKey: need("key"),
        sdValueType: (if "type" in fields: fields["type"] else: "-string"),
        sdValueLiteral: (if "value" in fields: fields["value"] else: ""),
        sdRestartTarget: (if "restartTarget" in fields:
          fields["restartTarget"] else: ""))
    of srkSystemdSystemUnit:
      # A name systemd accepts, exactly as written: the unit file's path is
      # derived from its text, so `" cron.service"` would be a different
      # file from the one every observer of `cron.service` looks at.
      let unitNameErr = systemdUnitNameError("systemd.systemUnit name",
                                             need("name"))
      if unitNameErr.len > 0:
        raiseSystemProfileInvalid(unitNameErr)
      res = SystemResource(kind: srkSystemdSystemUnit,
        suName: need("name"),
        suContent: need("content"),
        suEnabled:
          if "enabled" in fields: parseBoolField("enabled",
            fields["enabled"]) else: true,
        suAptClosureLock:
          if "aptClosureLock" in fields: fields["aptClosureLock"] else: "",
        suRestartHeld:
          if "restartIfChanged" in fields:
            not parseBoolField("restartIfChanged", fields["restartIfChanged"])
          else: false,
        suCollision: parseCollisionField(kindTag,
          (if "collision" in fields: fields["collision"] else: ""),
          UnitCollisionOptIns),
        suDropInName:
          if "dropInName" in fields: fields["dropInName"] else: "",
        suStopHeld:
          if "stopOnRemoval" in fields:
            not parseBoolField("stopOnRemoval", fields["stopOnRemoval"])
          else: false,
        suReloadIfChanged:
          if "reloadIfChanged" in fields:
            parseBoolField("reloadIfChanged", fields["reloadIfChanged"])
          else: false,
        suExclusive:
          if "exclusive" in fields:
            parseBoolField("exclusive", fields["exclusive"])
          else: false,
        suHealthCheck:
          if "healthCheck" in fields: fields["healthCheck"] else: "",
        suCredentials:
          if "credentials" in rawFields: parseListLiteral(rawFields["credentials"])
          else: @[],
        suHardening:
          if "hardening" in fields: fields["hardening"] else: "",
        suFloorVersion:
          if "floorVersion" in fields: fields["floorVersion"] else: "",
        suFloorExceptions:
          if "floorExceptions" in rawFields:
            parseListLiteral(rawFields["floorExceptions"])
          else: @[])
      if addOnDefaults and floorAppliesByDefault(res):
        res.suHardening = ServiceFloorHardening
      if "stateDirectories" in rawFields:
        res.suStateDirectories = parseStateDirectories(res.suName,
          parseListLiteral(rawFields["stateDirectories"]))
      if res.suHealthCheck.len > 0:
        discard parseHealthCheck(res.suHealthCheck)
      if res.suDropInName.len > 0 and res.suCollision != "dropIn":
        raiseSystemProfileInvalid("systemd.systemUnit '" & res.suName &
          "' sets dropInName without `collision = \"dropIn\"`")
      if res.suDropInName.len > 0 and not isSafeDropInName(res.suDropInName):
        raiseSystemProfileInvalid("systemd.systemUnit '" & res.suName &
          "' dropInName '" & res.suDropInName & "' must be one path " &
          "segment of letters, digits, '.', '-' or '_'")
      # Refuse an unbindable unit or a malformed lock at parse time, not
      # at apply time on the host. A stored generation's floor is rendered
      # under the version it records, which its reader decides
      # (`addon_apply.parseStoredUserProfile`), never under today's here.
      if stored: discard renderedUnitBeforeFloor(res)
      else: discard renderedSystemUnitContent(res)
    of srkLaunchdSystemDaemon:
      let programArgs =
        if "programArgs" in rawFields:
          parseListLiteral(rawFields["programArgs"])
        else: @[]
      if programArgs.len == 0:
        raiseSystemProfileInvalid("launchd.systemDaemon '" &
          (if "label" in fields: fields["label"] else: "?") &
          "' requires a non-empty programArgs list")
      res = SystemResource(kind: srkLaunchdSystemDaemon,
        sdaLabel: need("label"),
        sdaProgramArgs: programArgs,
        sdaRunAtLoad:
          if "runAtLoad" in fields: parseBoolField("runAtLoad",
            fields["runAtLoad"]) else: true)
    of srkFsSystemFile:
      let sfPath = need("path")
      # A POSIX path must be canonical: the drivers' allowlist and the
      # add-on's scope and ownership checks compare its text, and a
      # `//` or `.` segment would let it name a file those checks never
      # see (`nonCanonicalPathError`). A Windows `${PROGRAMDATA}` path is
      # not POSIX-absolute and is checked by its driver.
      if sfPath.startsWith("/"):
        let canon = nonCanonicalPathError("fs.systemFile path", sfPath)
        if canon.len > 0:
          raiseSystemProfileInvalid(canon)
      let sfContent =
        if "content" in fields: fields["content"] else: ""
      let sfSourceUrl =
        if "sourceUrl" in fields: fields["sourceUrl"] else: ""
      let sfSha256 =
        if "sha256" in fields: fields["sha256"] else: ""
      let sfSourceLocal =
        if "sourceLocal" in fields: fields["sourceLocal"] else: ""
      # Mutual-exclusion: at most one of `content` / `sourceUrl` /
      # `sourceLocal` may be non-empty. Defence-in-depth — the template
      # already raises at compile time, but a hand-authored / generated
      # profile that bypasses the template MUST also fail closed here.
      let nonEmptySources = (if sfContent.len > 0: 1 else: 0) +
                            (if sfSourceUrl.len > 0: 1 else: 0) +
                            (if sfSourceLocal.len > 0: 1 else: 0)
      if nonEmptySources > 1:
        raiseSystemProfileInvalid("fs.systemFile '" & sfPath &
          "' declares more than one content source — at most one of " &
          "`content`, `sourceUrl`, `sourceLocal` may be non-empty")
      # `sourceUrl` MUST be paired with `sha256` so a fetch always has
      # something to verify against. A bare `sha256` without a URL is
      # equally meaningless — both directions fail closed.
      if sfSourceUrl.len > 0 and sfSha256.len == 0:
        raiseSystemProfileInvalid("fs.systemFile '" & sfPath &
          "' sets `sourceUrl` but no `sha256` — the URL fetch requires " &
          "a lowercase 64-char BLAKE3 hex digest to verify against")
      if sfSha256.len > 0 and sfSourceUrl.len == 0:
        raiseSystemProfileInvalid("fs.systemFile '" & sfPath &
          "' sets `sha256` but no `sourceUrl` — the digest is only " &
          "meaningful when paired with a URL fetch")
      # How the file is held: the same refusals as the constructor, the
      # adapter and the operation validator (`systemFileHoldingError`).
      let sfMode = if "mode" in fields: fields["mode"] else: ""
      let sfGroup = if "group" in fields: fields["group"] else: ""
      let sfForm = if "form" in fields: fields["form"] else: ""
      let holdingError = systemFileHoldingError(sfMode, sfGroup, sfForm)
      if holdingError.len > 0:
        raiseSystemProfileInvalid("fs.systemFile '" & sfPath & "' " &
          holdingError)
      res = SystemResource(kind: srkFsSystemFile,
        sfPath: sfPath,
        sfContent: sfContent,
        sfSourceUrl: sfSourceUrl,
        sfSha256: sfSha256,
        sfSourceLocal: sfSourceLocal,
        sfCollision: parseCollisionField(kindTag,
          (if "collision" in fields: fields["collision"] else: ""),
          FileCollisionOptIns),
        sfMode: sfMode,
        sfGroup: sfGroup,
        sfForm: sfForm)
    of srkFsSystemDirectory:
      let dirPath = need("path")
      # ACL is optional: a stanza without aclEntries leaves ACL
      # management to the host / parent inheritance. When any of the
      # acl* fields appears the entries list must be non-empty.
      let aclEntries =
        if "aclEntries" in rawFields:
          parseListLiteral(rawFields["aclEntries"])
        else: @[]
      let aclOwner =
        if "aclOwner" in fields: fields["aclOwner"] else: ""
      let aclInheritance =
        if "aclInheritance" in fields: fields["aclInheritance"] else: ""
      let aclPresent = aclEntries.len > 0 or aclOwner.len > 0 or
                       aclInheritance.len > 0
      if aclPresent and aclEntries.len == 0:
        raiseSystemProfileInvalid("fs.systemDirectory '" & dirPath &
          "' has aclOwner / aclInheritance but no aclEntries — " &
          "set at least one aclEntries spec or remove the other " &
          "acl* fields to leave the ACL unmanaged")
      for e in aclEntries:
        if not isSafeAclEntry(e):
          raiseSystemProfileInvalid("fs.systemDirectory aclEntry '" & e &
            "' is not a safe `<principal>:<perms>` ACE spec " &
            "(principal must be in the NTAccount / SID charset; " &
            "perms must use only icacls permission codes, '(', " &
            "')', ',', ' ')")
      if aclOwner.len > 0 and not isSafeAclPrincipal(aclOwner):
        raiseSystemProfileInvalid("fs.systemDirectory aclOwner '" &
          aclOwner & "' contains characters outside the principal " &
          "charset (letters, digits, '\\', ' ', '.', '-', '_', '@')")
      if aclInheritance.len > 0 and
         aclInheritance notin DirectoryAclInheritanceModes:
        raiseSystemProfileInvalid("fs.systemDirectory aclInheritance '" &
          aclInheritance & "' is not one of " &
          DirectoryAclInheritanceModes.join(" / "))
      res = SystemResource(kind: srkFsSystemDirectory,
        dirPath: dirPath,
        dirAclPresent: aclPresent,
        dirAclOwner: aclOwner,
        dirAclEntries: aclEntries,
        dirAclInheritance: aclInheritance)
    of srkEnvSystemVariable:
      let contribution =
        if "contribute" in rawFields:
          parseListLiteral(rawFields["contribute"])
        else: @[]
      res = SystemResource(kind: srkEnvSystemVariable,
        evName: need("name"),
        evContribution: contribution,
        evIsPathList:
          if "isPathList" in fields: parseBoolField("isPathList",
            fields["isPathList"]) else: false)
    of srkPasswdUser:
      let groups =
        if "groups" in rawFields: parseListLiteral(rawFields["groups"])
        else: @[]
      res = SystemResource(kind: srkPasswdUser,
        puName: need("name"),
        puHome: (if "home" in fields: fields["home"] else: ""),
        puShell: (if "shell" in fields: fields["shell"] else: ""),
        puGroups: groups)
    of srkOsTimezone:
      let iana = need("tz")
      if not isSafeIanaTimezone(iana):
        raiseSystemProfileInvalid("os.timezone tz '" & iana &
          "' contains characters outside the IANA charset (letters, " &
          "digits, '/', '_', '-', '+', '.')")
      if not isMappedIanaTimezone(iana):
        raiseSystemProfileInvalid("os.timezone tz '" & iana &
          "' is not in the embedded IANA -> Windows mapping table; " &
          "add it to IanaToWindowsTzTable in os_system_parse.nim or " &
          "use a mapped IANA name")
      res = SystemResource(kind: srkOsTimezone, tzIana: iana)
    of srkOsHostname:
      let h = need("hostname")
      if not isSafeHostname(h):
        raiseSystemProfileInvalid("os.hostname '" & h &
          "' is not a valid RFC 1123 hostname (letters, digits, '-' " &
          "only; 1-63 octets; no leading/trailing '-')")
      res = SystemResource(kind: srkOsHostname, hostnameName: h)
    of srkLinuxSysctl:
      let k = need("key")
      let v = need("value")
      if not isSafeSysctlKey(k):
        raiseSystemProfileInvalid("linux.sysctl key '" & k &
          "' contains characters outside the sysctl-key charset " &
          "(letters, digits, '.', '-', '_', '/')")
      if not isSafeSysctlValue(v):
        raiseSystemProfileInvalid("linux.sysctl value for key '" & k &
          "' contains a newline — a sysctl drop-in file is one " &
          "key=value line, so a newline in the value would corrupt the file")
      let filename =
        if "filename" in fields: fields["filename"] else: ""
      if filename.len > 0:
        if not isSafeDropInBasename(filename):
          raiseSystemProfileInvalid("linux.sysctl filename '" & filename &
            "' is not a safe single-segment basename (letters, digits, " &
            "'.', '-', '_'; no '/', '..', or shell metacharacter)")
        if not filename.endsWith(".conf"):
          raiseSystemProfileInvalid("linux.sysctl filename '" & filename &
            "' must end with '.conf' (sysctl.d convention)")
      res = SystemResource(kind: srkLinuxSysctl,
        sysctlKey: k, sysctlValue: v, sysctlFilename: filename)
    of srkLinuxUdevRule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("linux.udevRule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if not n.endsWith(".rules"):
        raiseSystemProfileInvalid("linux.udevRule name '" & n &
          "' must end with '.rules' (udev convention)")
      res = SystemResource(kind: srkLinuxUdevRule,
        udevName: n, udevContent: c)
    of srkLinuxPolkitRule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("linux.polkitRule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if not n.endsWith(".rules"):
        raiseSystemProfileInvalid("linux.polkitRule name '" & n &
          "' must end with '.rules' (polkit convention)")
      res = SystemResource(kind: srkLinuxPolkitRule,
        polkitName: n, polkitContent: c)
    of srkLinuxTmpfilesRule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("linux.tmpfilesRule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if not n.endsWith(".conf"):
        raiseSystemProfileInvalid("linux.tmpfilesRule name '" & n &
          "' must end with '.conf' (tmpfiles.d convention)")
      let applyNow =
        if "applyNow" in fields: parseBoolField("applyNow",
          fields["applyNow"]) else: true
      res = SystemResource(kind: srkLinuxTmpfilesRule,
        tmpfilesName: n, tmpfilesContent: c,
        tmpfilesApplyNow: applyNow)
    of srkLinuxSudoersRule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("linux.sudoersRule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if n.contains('.'):
        raiseSystemProfileInvalid("linux.sudoersRule name '" & n &
          "' must not contain '.' — sudo silently ignores sudoers.d " &
          "files with a '.' in the basename")
      res = SystemResource(kind: srkLinuxSudoersRule,
        sudoersName: n, sudoersContent: c)
    of srkPasswdGroup:
      let n = need("name")
      if not isSafePosixUserOrGroupName(n):
        raiseSystemProfileInvalid("passwd.group name '" & n &
          "' is not a valid POSIX group name (letters, digits, '.', " &
          "'-', '_'; no leading '-')")
      let gidStr =
        if "gid" in fields: fields["gid"].strip() else: ""
      if not isSafeGid(gidStr):
        raiseSystemProfileInvalid("passwd.group gid '" & gidStr &
          "' is not a non-negative decimal integer")
      let members =
        if "members" in rawFields: parseListLiteral(rawFields["members"])
        else: @[]
      for m in members:
        if not isSafePosixUserOrGroupName(m):
          raiseSystemProfileInvalid("passwd.group member '" & m &
            "' is not a valid POSIX user name (letters, digits, '.', " &
            "'-', '_'; no leading '-')")
      res = SystemResource(kind: srkPasswdGroup,
        pgName: n, pgGid: gidStr, pgMembers: members)
    of srkLinuxNixDaemonSetting:
      let k = need("key")
      let v = need("value")
      if not isSafeNixDaemonKey(k):
        raiseSystemProfileInvalid("linux.nixDaemonSetting key '" & k &
          "' contains characters outside the Nix-key charset " &
          "(letters, digits, '-', '_')")
      if not isSafeNixDaemonValue(v):
        raiseSystemProfileInvalid("linux.nixDaemonSetting value for key '" &
          k & "' contains a newline — a nix.conf drop-in entry is one " &
          "key=value line, so a newline in the value would corrupt the file")
      let filename =
        if "filename" in fields: fields["filename"] else: ""
      if filename.len > 0:
        if not isSafeDropInBasename(filename):
          raiseSystemProfileInvalid("linux.nixDaemonSetting filename '" &
            filename & "' is not a safe single-segment basename " &
            "(letters, digits, '.', '-', '_'; no '/', '..', or shell " &
            "metacharacter)")
        if not filename.endsWith(".conf"):
          raiseSystemProfileInvalid("linux.nixDaemonSetting filename '" &
            filename & "' must end with '.conf' (nix.conf.d convention)")
      res = SystemResource(kind: srkLinuxNixDaemonSetting,
        nixKey: k, nixValue: v, nixFilename: filename)
    of srkSystemdSystemTimer:
      let n = need("name")
      let c = need("content")
      if not isSafeUnitName(n):
        raiseSystemProfileInvalid("systemd.systemTimer name '" & n &
          "' is not a safe single-segment unit file name")
      if not n.endsWith(".timer"):
        raiseSystemProfileInvalid("systemd.systemTimer name '" & n &
          "' must end with '.timer' (systemd timer convention)")
      let stateStr =
        if "state" in fields: fields["state"].toLowerAscii() else: "running"
      if stateStr notin ["running", "stopped"]:
        raiseSystemProfileInvalid("systemd.systemTimer state '" & stateStr &
          "' is not one of Running / Stopped")
      res = SystemResource(kind: srkSystemdSystemTimer,
        stName: n, stContent: c,
        stEnabled:
          if "enabled" in fields: parseBoolField("enabled",
            fields["enabled"]) else: true,
        stRunning: stateStr == "running")
    of srkLinuxFirewallRule:
      let chain = need("chain")
      let lname = need("name")
      let protocol = need("protocol")
      let action = need("action")
      if not isSafeNftChain(chain):
        raiseSystemProfileInvalid("linux.firewallRule chain '" & chain &
          "' is not a `<family> <table> <chain>` triple in the " &
          "conservative nftables identifier charset")
      if not isSafeNftRuleName(lname):
        raiseSystemProfileInvalid("linux.firewallRule name '" & lname &
          "' contains characters outside the rule-identifier charset " &
          "(letters, digits, '.', '-', '_')")
      if protocol notin LinuxFirewallProtocols:
        raiseSystemProfileInvalid("linux.firewallRule protocol '" &
          protocol & "' is not one of " &
          LinuxFirewallProtocols.join(" / "))
      if action notin LinuxFirewallActions:
        raiseSystemProfileInvalid("linux.firewallRule action '" &
          action & "' is not one of " &
          LinuxFirewallActions.join(" / "))
      let direction =
        if "direction" in fields: fields["direction"] else: "inbound"
      if direction notin LinuxFirewallDirections:
        raiseSystemProfileInvalid("linux.firewallRule direction '" &
          direction & "' is not one of " &
          LinuxFirewallDirections.join(" / "))
      let localPort =
        if "localPort" in fields: fields["localPort"] else: ""
      if localPort.len > 0 and not isSafeNftPort(localPort):
        raiseSystemProfileInvalid("linux.firewallRule localPort '" &
          localPort & "' is not a port number, port range, comma " &
          "list, or 'any'")
      # tcp / udp need a port; icmp / icmpv6 ignore it.
      if protocol in ["tcp", "udp"] and
         (localPort.strip().len == 0 or localPort.strip() == "any"):
        raiseSystemProfileInvalid("linux.firewallRule for protocol '" &
          protocol & "' requires a non-empty localPort (port number, " &
          "range, or comma list)")
      res = SystemResource(kind: srkLinuxFirewallRule,
        lfwChain: chain, lfwName: lname,
        lfwProtocol: protocol, lfwDirection: direction,
        lfwLocalPort: localPort, lfwAction: action)
    of srkLinuxNixosSystemModule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("linux.nixosSystemModule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if not n.endsWith(".nix"):
        raiseSystemProfileInvalid("linux.nixosSystemModule name '" & n &
          "' must end with '.nix' (Nix module convention)")
      res = SystemResource(kind: srkLinuxNixosSystemModule,
        nixosModuleName: n, nixosModuleContent: c)
    of srkMacosDarwinSystemModule:
      let n = need("name")
      let c = need("content")
      if not isSafeDropInBasename(n):
        raiseSystemProfileInvalid("macos.darwinSystemModule name '" & n &
          "' is not a safe single-segment basename (letters, digits, " &
          "'.', '-', '_'; no '/', '..', or shell metacharacter)")
      if not n.endsWith(".nix"):
        raiseSystemProfileInvalid("macos.darwinSystemModule name '" & n &
          "' must end with '.nix' (Nix module convention)")
      res = SystemResource(kind: srkMacosDarwinSystemModule,
        darwinModuleName: n, darwinModuleContent: c)
    of srkSystemdUnitState:
      let stateStr =
        if "state" in fields: fields["state"].toLowerAscii() else: "running"
      if stateStr notin ["running", "stopped"]:
        raiseSystemProfileInvalid("systemd.unitState state '" & stateStr &
          "' is not one of Running / Stopped")
      res = SystemResource(kind: srkSystemdUnitState,
        usName: need("name"),
        usEnabled:
          if "enabled" in fields: parseBoolField("enabled",
            fields["enabled"]) else: true,
        usRunning: stateStr == "running")
      checkUnitStateResource(res)
    of srkLinuxAddOnTool:
      let command = need("command")
      res = SystemResource(kind: srkLinuxAddOnTool,
        atCommand: command,
        atAptClosureLock: need("aptClosureLock"),
        atProgram:
          if "program" in fields: fields["program"]
          else: "/usr/bin/" & command)
      checkAddOnToolResource(res)
    of srkSystemdSystemDropIn:
      res = SystemResource(kind: srkSystemdSystemDropIn,
        diUnit: need("unit"),
        diName: (if "name" in fields: fields["name"] else: "addon"),
        diContent: need("content"),
        diRestartHeld:
          if "restartIfChanged" in fields:
            not parseBoolField("restartIfChanged", fields["restartIfChanged"])
          else: false)
      checkDropInResource(res)
    of srkLinuxSysusersEntry:
      res = SystemResource(kind: srkLinuxSysusersEntry,
        seName: need("name"),
        seKind: (if "kind" in fields: fields["kind"] else: "user"),
        seId: (if "id" in fields: fields["id"] else: ""),
        seDescription:
          (if "description" in fields: fields["description"] else: ""),
        seHome: (if "home" in fields: fields["home"] else: ""),
        seShell: (if "shell" in fields: fields["shell"] else: ""))
      checkSysusersEntryResource(res)
    of srkLinuxFhsSandbox:
      let binPath = need("binPath")
      if not isPosixAbsolutePath(binPath):
        raiseSystemProfileInvalid("linux.fhsSandbox binPath '" & binPath &
          "' is not an absolute path (must start with '/')")
      if containsNul(binPath):
        raiseSystemProfileInvalid("linux.fhsSandbox binPath contains a " &
          "NUL byte (refused — execve would reject the argv element)")
      let fhsTrees =
        if "fhsTrees" in rawFields: parseListLiteral(rawFields["fhsTrees"])
        else: @[]
      if fhsTrees.len == 0:
        raiseSystemProfileInvalid("linux.fhsSandbox '" & binPath &
          "' requires a non-empty fhsTrees list (M1 uses the first " &
          "entry; M2 will compose multiple)")
      for root in fhsTrees:
        if not isPosixAbsolutePath(root):
          raiseSystemProfileInvalid("linux.fhsSandbox fhsTrees entry '" &
            root & "' is not an absolute path (must start with '/')")
        if containsNul(root):
          raiseSystemProfileInvalid("linux.fhsSandbox fhsTrees entry " &
            "contains a NUL byte (refused — execve would reject the " &
            "argv element)")
      let argv =
        if "argv" in rawFields: parseListLiteral(rawFields["argv"])
        else: @[]
      for a in argv:
        if containsNul(a):
          raiseSystemProfileInvalid("linux.fhsSandbox argv entry " &
            "contains a NUL byte (refused — execve would reject the " &
            "argv element)")
      res = SystemResource(kind: srkLinuxFhsSandbox,
        fsbBinPath: binPath, fsbFhsTreeRoots: fhsTrees, fsbArgv: argv)
    of srkLinuxDpkgDiversion:
      # The diversion's own validation (absolute, below /etc/ or
      # /usr/local/etc/, no '..') is the operation's, so a hand-written
      # profile and the broker refuse the same paths.
      let p = need("path")
      let op = PrivilegedOperation(kind: pokLinuxDpkgDiversion,
        address: "dpkgDiversion:" & p, ddPath: p)
      let err = operationValidationError(op)
      if err.len > 0:
        raiseSystemProfileInvalid(err)
      res = SystemResource(kind: srkLinuxDpkgDiversion, ddPath: p)
    of srkLinuxNetworkLink:
      res = parseNetworkLinkFields(fields, rawFields)
    res.address =
      if "address" in fields and fields["address"].len > 0: fields["address"]
      else: realWorldIdentity(res)
    # M82 Phase B: optional `depends_on = ["kind:name", ...]` attribute.
    # Absent / empty is the common case (most resources have no
    # declared dependencies — they are independent ops). When present,
    # the parser validates each entry's shape; the planner later
    # resolves each `(kind, name)` to a node in the dependency graph
    # and adds an explicit edge.
    if "depends_on" in rawFields:
      res.dependsOn = parseDependsOn(kindTag, rawFields["depends_on"])
    result.resources.add(res)
  checkNetworkGuardDeclared(result)
  checkUnitStateConflicts(result.resources)
  checkPasswdPrimaryGroups(result.resources)
  checkSecretDeclarations(result)
  if not stored:
    # Added 2026-11-18: a generation installed before it is not judged
    # again, so a host whose stored generation pairs them still switches
    # and rolls back (ReproOS-Add-On-Mode.md, stored generations).
    checkPasswdMembershipOwners(result.resources)
    checkFloorDropIns(result)
    checkFloorActivators(result)
    checkFloorReach(result)
    checkFloorBootOrdering(result)
    if addOnDefaults: checkBootHoldOrdering(result)
  checkStateDirectories(result)

# ---------------------------------------------------------------------------
# SystemResource -> typed PrivilegedOperation. A `destroy` flag flips
# the resource into its rollback direction (delete the value /
# disable the feature / uninstall the capability). `windows.service`
# has no destroy direction beyond the recorded pre-write state, so a
# destroy is modelled by the rollback engine, not here.
# ---------------------------------------------------------------------------

proc toPrivilegedOperation*(r: SystemResource;
                            destroy = false): PrivilegedOperation =
  ## Convert a declared resource into the typed `PrivilegedOperation`
  ## the M81 broker dispatches. `destroy = true` selects the rollback
  ## direction.
  case r.kind
  of srkWindowsRegistryValue:
    PrivilegedOperation(kind: pokWindowsRegistryValue, address: r.address,
      hklmSubkey: stripHklmPrefix(r.regKey),
      hklmValueName: r.regName,
      hklmValueKind: r.regValueKind,
      hklmValueLiteral: r.regValueLiteral,
      hklmDestroy: destroy)
  of srkWindowsOptionalFeature:
    PrivilegedOperation(kind: pokWindowsOptionalFeature, address: r.address,
      featureName: r.featureName,
      featureEnable: (if destroy: false else: r.featureEnabled))
  of srkWindowsCapability:
    PrivilegedOperation(kind: pokWindowsCapability, address: r.address,
      capabilityName: r.capabilityName,
      capabilityInstall: (if destroy: false else: r.capabilityInstalled))
  of srkWindowsService:
    PrivilegedOperation(kind: pokWindowsService, address: r.address,
      serviceName: r.serviceName,
      serviceStartType: r.serviceStartType,
      serviceRunning: r.serviceRunning,
      serviceDisplayName: r.serviceDisplayName,
      serviceBinPath: r.serviceBinPath,
      serviceRecoveryActions: r.serviceRecoveryActions,
      serviceRecoveryResetSeconds: r.serviceRecoveryResetSeconds)
  of srkWindowsScheduledTask:
    PrivilegedOperation(kind: pokWindowsScheduledTask, address: r.address,
      wstTaskName: r.wstTaskName,
      wstExecutable: r.wstExecutable,
      wstArguments: r.wstArguments,
      wstWorkingDirectory: r.wstWorkingDirectory,
      wstRunAsUser: r.wstRunAsUser,
      wstRunWithHighestPrivileges: r.wstRunWithHighestPrivileges,
      wstSchedule: r.wstSchedule,
      wstEnabled: r.wstEnabled,
      wstDestroy: destroy)
  of srkWindowsVsInstaller:
    PrivilegedOperation(kind: pokWindowsVsInstaller, address: r.address,
      vsEdition: r.vsEdition,
      vsChannel: r.vsChannel,
      vsInstallPath: r.vsInstallPath,
      vsWorkloads: r.vsWorkloads,
      vsComponents: r.vsComponents,
      vsStrict: r.vsStrict,
      vsDestroy: destroy)
  of srkWindowsFirewallRule:
    PrivilegedOperation(kind: pokWindowsFirewallRule, address: r.address,
      fwName: r.fwName,
      fwDisplayName: r.fwDisplayName,
      fwProtocol: r.fwProtocol,
      fwDirection: r.fwDirection,
      fwAction: r.fwAction,
      fwLocalPort: r.fwLocalPort,
      fwEnabled: r.fwEnabled,
      fwDestroy: destroy)
  of srkWindowsAcl:
    PrivilegedOperation(kind: pokWindowsAcl, address: r.address,
      aclPath: r.aclPath,
      aclOwner: r.aclOwner,
      aclEntries: r.aclEntries,
      aclInheritanceMode: r.aclInheritanceMode,
      aclDestroy: destroy)
  of srkMacosSystemDefault:
    PrivilegedOperation(kind: pokMacosSystemDefault, address: r.address,
      sdDomain: r.sdDomain,
      sdKey: r.sdKey,
      sdValueType: r.sdValueType,
      sdValueLiteral: r.sdValueLiteral,
      sdRestartTarget: r.sdRestartTarget,
      sdDestroy: destroy)
  of srkSystemdSystemUnit:
    PrivilegedOperation(kind: pokSystemdSystemUnit, address: r.address,
      suName: r.suName,
      suContent: renderedSystemUnitContent(r),
      suEnabled: r.suEnabled,
      suAptClosureLock: r.suAptClosureLock,
      suRestartHeld: r.suRestartHeld,
      suDestroy: destroy)
  of srkLaunchdSystemDaemon:
    PrivilegedOperation(kind: pokLaunchdSystemDaemon, address: r.address,
      sdaLabel: r.sdaLabel,
      sdaProgramArgs: r.sdaProgramArgs,
      sdaRunAtLoad: r.sdaRunAtLoad,
      sdaDestroy: destroy)
  of srkFsSystemFile:
    PrivilegedOperation(kind: pokFsSystemFile, address: r.address,
      sfPath: r.sfPath,
      sfContent: r.sfContent,
      sfSourceUrl: r.sfSourceUrl,
      sfSha256: r.sfSha256,
      sfSourceLocal: r.sfSourceLocal,
      sfMode: r.sfMode,
      sfGroup: r.sfGroup,
      sfForm: r.sfForm,
      sfDestroy: destroy)
  of srkFsSystemDirectory:
    PrivilegedOperation(kind: pokFsSystemDirectory, address: r.address,
      fsdPath: r.dirPath,
      fsdAclPresent: r.dirAclPresent,
      fsdAclOwner: r.dirAclOwner,
      fsdAclEntries: r.dirAclEntries,
      fsdAclInheritance: r.dirAclInheritance,
      fsdDestroy: destroy)
  of srkEnvSystemVariable:
    PrivilegedOperation(kind: pokEnvSystemVariable, address: r.address,
      evName: r.evName,
      evContribution: r.evContribution,
      evIsPathList: r.evIsPathList,
      evDestroy: destroy)
  of srkPasswdUser:
    PrivilegedOperation(kind: pokPasswdUser, address: r.address,
      puName: r.puName,
      puHome: r.puHome,
      puShell: r.puShell,
      puGroups: r.puGroups,
      puDestroy: destroy)
  of srkOsTimezone:
    PrivilegedOperation(kind: pokOsTimezone, address: r.address,
      tzIana: r.tzIana)
  of srkOsHostname:
    PrivilegedOperation(kind: pokOsHostname, address: r.address,
      hostnameName: r.hostnameName)
  of srkLinuxSysctl:
    PrivilegedOperation(kind: pokLinuxSysctl, address: r.address,
      sysctlKey: r.sysctlKey,
      sysctlValue: r.sysctlValue,
      sysctlFilename: r.sysctlFilename,
      sysctlDestroy: destroy)
  of srkLinuxUdevRule:
    PrivilegedOperation(kind: pokLinuxUdevRule, address: r.address,
      udevName: r.udevName,
      udevContent: r.udevContent,
      udevDestroy: destroy)
  of srkLinuxPolkitRule:
    PrivilegedOperation(kind: pokLinuxPolkitRule, address: r.address,
      polkitName: r.polkitName,
      polkitContent: r.polkitContent,
      polkitDestroy: destroy)
  of srkLinuxTmpfilesRule:
    PrivilegedOperation(kind: pokLinuxTmpfilesRule, address: r.address,
      tmpfilesName: r.tmpfilesName,
      tmpfilesContent: r.tmpfilesContent,
      tmpfilesApplyNow: r.tmpfilesApplyNow,
      tmpfilesDestroy: destroy)
  of srkLinuxSudoersRule:
    PrivilegedOperation(kind: pokLinuxSudoersRule, address: r.address,
      sudoersName: r.sudoersName,
      sudoersContent: r.sudoersContent,
      sudoersDestroy: destroy)
  of srkPasswdGroup:
    PrivilegedOperation(kind: pokPasswdGroup, address: r.address,
      pgName: r.pgName,
      pgGid: r.pgGid,
      pgMembers: r.pgMembers,
      pgDestroy: destroy)
  of srkLinuxNixDaemonSetting:
    PrivilegedOperation(kind: pokLinuxNixDaemonSetting, address: r.address,
      nixKey: r.nixKey,
      nixValue: r.nixValue,
      nixFilename: r.nixFilename,
      nixDestroy: destroy)
  of srkSystemdSystemTimer:
    PrivilegedOperation(kind: pokSystemdSystemTimer, address: r.address,
      stName: r.stName,
      stContent: r.stContent,
      stEnabled: r.stEnabled,
      stRunning: r.stRunning,
      stDestroy: destroy)
  of srkLinuxFirewallRule:
    PrivilegedOperation(kind: pokLinuxFirewallRule, address: r.address,
      lfwChain: r.lfwChain,
      lfwName: r.lfwName,
      lfwProtocol: r.lfwProtocol,
      lfwDirection: r.lfwDirection,
      lfwLocalPort: r.lfwLocalPort,
      lfwAction: r.lfwAction,
      lfwDestroy: destroy)
  of srkLinuxNixosSystemModule:
    PrivilegedOperation(kind: pokLinuxNixosSystemModule, address: r.address,
      nixosModuleName: r.nixosModuleName,
      nixosModuleContent: r.nixosModuleContent,
      nixosModuleDestroy: destroy)
  of srkMacosDarwinSystemModule:
    PrivilegedOperation(kind: pokMacosDarwinSystemModule, address: r.address,
      darwinModuleName: r.darwinModuleName,
      darwinModuleContent: r.darwinModuleContent,
      darwinModuleDestroy: destroy)
  of srkSystemdUnitState:
    PrivilegedOperation(kind: pokSystemdUnitState, address: r.address,
      usName: r.usName,
      usEnabled: r.usEnabled,
      usRunning: r.usRunning,
      usDestroy: destroy)
  of srkLinuxAddOnTool:
    PrivilegedOperation(kind: pokLinuxAddOnTool, address: r.address,
      atCommand: r.atCommand,
      atAptClosureLock: r.atAptClosureLock,
      atProgram: r.atProgram,
      atDestroy: destroy)
  of srkSystemdSystemDropIn:
    PrivilegedOperation(kind: pokSystemdSystemDropIn, address: r.address,
      diUnit: r.diUnit,
      diName: r.diName,
      diContent: r.diContent,
      diDestroy: destroy)
  of srkLinuxSysusersEntry:
    PrivilegedOperation(kind: pokLinuxSysusersEntry, address: r.address,
      seName: r.seName,
      seContent: sysusersEntryContent(r),
      seDestroy: destroy)
  of srkLinuxFhsSandbox:
    PrivilegedOperation(kind: pokLinuxFhsSandbox, address: r.address,
      fsbBinPath: r.fsbBinPath,
      fsbFhsTreeRoots: r.fsbFhsTreeRoots,
      fsbArgv: r.fsbArgv,
      fsbDestroy: destroy)
  of srkLinuxDpkgDiversion:
    PrivilegedOperation(kind: pokLinuxDpkgDiversion, address: r.address,
      ddPath: r.ddPath,
      ddDestroy: destroy)
  of srkLinuxNetworkLink:
    # Realised by the add-on switch under the network guard (§4.5), never
    # by a driver: an operation for it would be a write with no guard.
    raise newException(ValueError, "linux.networkLink '" & r.nlName &
      "' is realised by the add-on switch under the network guard, never " &
      "by a driver")

proc isDestructiveRollback*(r: SystemResource): bool =
  ## True when rolling this resource back would disable an Optional
  ## Feature, uninstall a Capability, or uninstall a Visual Studio
  ## product — the operations `--accept-feature-destroy` gates.
  ## `passwd.user` is handled by the SEPARATE `--accept-passwd-destroy`
  ## gate (`requiresPasswdDestroy`), not this one.
  r.kind in {srkWindowsOptionalFeature, srkWindowsCapability,
    srkWindowsVsInstaller}

proc requiresPasswdDestroy*(r: SystemResource): bool =
  ## True when rolling this resource back would REMOVE a user account
  ## or a group — the operation `--accept-passwd-destroy` gates (the
  ## symmetric counterpart of `--accept-feature-destroy`). A
  ## `passwd.user` destroy deletes a real account; a `passwd.group`
  ## destroy can break file ownership for files chown'd to that gid.
  ## Both are gated even when the account / group was created by a
  ## prior apply.
  r.kind in {srkPasswdUser, srkPasswdGroup}
