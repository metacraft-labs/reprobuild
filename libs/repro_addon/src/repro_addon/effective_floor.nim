## The effective-unit check of the hardening floor (ReproOS Add-On Mode
## spec §10.1, amended by A9's review round 3).
##
## The floor's parse-time checks (``repro_infra/service_floor``) predict
## how systemd will read a unit and its drop-ins. Three review rounds
## found a spelling, a key, a drop-in rule or a default they predicted
## wrong. This module makes systemd's own parser the authority: after the
## switch's ``daemon-reload`` and before step 7 starts anything (at apply,
## revert, rollback and replay alike), each floored unit's effective
## properties are read with ``systemctl show`` and compared with the floor
## the unit was rendered under -- the floor block the add-on wrote into its
## unit file (``floorBlock``), minus the unit's named exceptions. A unit
## that does not hold its floor, by its own lines, a drop-in, a host's
## drop-in or a default, is a problem of the switch: nothing starts, and
## the switch reverts (``EAddOnFloorNotEffective``).
##
## What is compared, per floor version (the floor the unit was stored
## under, never today's):
##
## * every version: each setting of the floor block (``NoNewPrivileges``,
##   ``ProtectSystem``, ``MemoryDenyWriteExecute`` ... as systemd shows
##   them), its ``NoExecPaths`` entries present, its ``ExecPaths`` exactly,
##   its ``ReadOnlyPaths`` present, an allow-list ``SystemCallFilter`` that
##   holds none of the floor's denied calls (the caller expands the deny
##   line with the base's own ``systemd-analyze syscall-filter``), its
##   capability sets, address families and ``DynamicUser=yes``; and no
##   drop-in the add-on did not install, outside the distribution's own
##   ``/usr/lib/systemd`` (``DropInPaths``);
## * from version 2 (which refused root): the service does not run as
##   root -- ``DynamicUser=yes`` or a ``User=`` that resolves to a non-zero
##   uid, ``Group=`` not root, no privileged supplementary group -- and no
##   other root;
## * from version 4: no ``PAMName=``, no image or extension mounted in,
##   and every writable place the unit has (``ReadWritePaths=``,
##   ``BindPaths=`` destinations, ``TemporaryFileSystem=``, each
##   ``*Directory=``) named in ``NoExecPaths=`` and not over an
##   ``ExecPaths=`` entry.
##
## The value forms are what ``systemctl show`` prints on systemd 252, 255,
## 257 and 259 (measured identical: A9 review round 3's experiment), e.g.
## ``BindPaths=/var/lib/x:/srv/y:rbind``, ``TemporaryFileSystem=/srv/t:mode=1777``,
## ``User=`` (empty) with ``DynamicUser=no`` for a unit that runs as root.
## systemd will not show a template (``foo@.service``); the caller checks
## the instances the generation names.

import std/[algorithm, os, posix, sequtils, sets, strutils, tables]

import ./host_exec
import ./mutations
from ./fingerprint import sha256OfFile

import repro_infra/service_floor
import repro_infra/service_account
import repro_infra/addon_diagnostics

const FloorRefusalPrefix = $adFloorNotEffective & ":"
  ## How an ``EAddOnFloorNotEffective`` refusal's first line starts.

type
  ShowProps* = Table[string, string]
    ## ``systemctl show`` as key -> value (the last line of a key).
  ShowLines* = Table[string, seq[string]]
    ## ``systemctl show`` as key -> every line of it, in order (a command
    ## property has one line per command).

const
  StartHoldName* = "zz-repro-addon-floor-hold.conf"
  RuntimeHoldDir* = "/run/systemd/system"
    ## Where start holds live (``start_holds.RuntimeUnitDir``).
    ## The runtime drop-in the switch writes for every floored unit before
    ## step 6's reload and removes once the unit passes this check (spec
    ## §10.1, A9 review round 4, finding 7): an assertion that always
    ## fails, so nothing -- a socket, a timer, a path unit, D-Bus or a
    ## ``Wants=`` -- can start the unit in between.
  StartHoldAssertion* =
    when mutated("hold-path-creatable"):
      # Falsifying build: round 4's assertion, a path a unit can create
      # (a listener, a RuntimeDirectory=) and so satisfy for every unit.
      "AssertPathExists=/run/repro/floor-hold/never"
    else:
      "AssertPathExists=!/"
    ## The hold's assertion (A9 review round 7, finding 2): that ``/`` does
    ## not exist. systemd.unit(5): a path prefixed with ``!`` negates the
    ## test, and the unit starts only if the path does not exist. ``/`` is
    ## the root of PID 1's mount namespace, in which the manager checks the
    ## assertion; it exists for as long as the manager runs and no unit can
    ## remove or replace it (``rmdir("/")`` fails with ``EBUSY``,
    ## rmdir(2)), so nothing any unit creates or removes can satisfy the
    ## hold. A rename into ``/`` is impossible for the same reason.
  StartHoldText* = "# Written by the ReproOS add-on switch: the unit may not " &
    "start until its\n# effective configuration has been checked against " &
    "its hardening floor.\n[Unit]\n" & StartHoldAssertion & "\n"
  MinimalStartHoldText* = "[Unit]\n" & StartHoldAssertion & "\n"
    ## The start hold the boot-hold unit writes (``generation0.
    ## MinimalHoldText``): the same assertion with no comment, which the
    ## unit's shell cannot carry inline (A9 review round 20).
  RevertHoldName* = "zz-repro-addon-revert-hold.conf"
    ## The persistent drop-in a revert writes, under ``/etc/systemd/system``,
    ## for each unit of the generation its own floor check refused (§13
    ## decision 133): the same assertion as the start hold, so the unit
    ## does not start, at a reboot either, until a later switch's check
    ## passes and removes it.
  RevertHoldText* = "# Written by the ReproOS add-on's revert: its floor " &
    "check refused this unit,\n# which may not start until an apply " &
    "whose check it passes removes this file.\n[Unit]\n" &
    StartHoldAssertion & "\n"
  CredentialRoot* = "/run/repro/secrets"
    ## Where the add-on stages a service's credentials (``profile``'s
    ## ``SecretsRunRoot``): ``LoadCredential=`` may read only
    ## ``<root>/<service>/``.
  FloorMarker* = "# serviceFloor (ReproOS add-on hardening default)"
  HostRootPrefix* = "/proc/1/root"
    ## PID 1's view of the file system (proc(5)): the host's, from a private
    ## mount namespace.
  NoDigestRemedy* = "; no store object of this generation has a recorded " &
    "digest on this host (it was realised before store custody, §13 " &
    "decision 46): review the store and record them with `repro system " &
    "addon store-verify --adopt-unverified`, then apply again"
  ScalarFloorKeys* = ["NoNewPrivileges", "ProtectSystem", "ProtectHome",
    "PrivateTmp", "PrivateDevices", "ProtectKernelTunables",
    "ProtectKernelModules", "ProtectKernelLogs", "ProtectControlGroups",
    "ProtectClock", "ProtectHostname", "ProtectProc", "RestrictNamespaces",
    "RestrictRealtime", "RestrictSUIDSGID", "LockPersonality",
    "MemoryDenyWriteExecute", "SystemCallArchitectures", "UMask"]
  DirectoryRoots* = [("StateDirectory", "/var/lib"),
                    ("RuntimeDirectory", "/run"),
                    ("CacheDirectory", "/var/cache"),
                    ("LogsDirectory", "/var/log"),
                    ("ConfigurationDirectory", "/etc")]
  ExecProps* = ["ExecCondition", "ExecStartPre", "ExecStart", "ExecStartPost",
                "ExecReload", "ExecReloadPost", "ExecStop", "ExecStopPost"]
    ## The command properties. Each is shown twice: ``<Key>`` and
    ## ``<Key>Ex``, the second with the command's flags (``+`` is
    ## ``privileged``, ``!`` ``no-setuid``, ``!!`` ``ambient``, ``-``
    ## ``ignore-failure``, ``:`` ``no-env-expand``).
  AllowedExecFlags = ["ignore-failure", "no-env-expand"]
    ## The flags a floored unit's command may carry: neither changes the
    ## credentials or the sandbox the command runs under.
  AllowedStdin = ["null", "socket", "fd", "data"]
  AllowedStdout = ["inherit", "null", "journal", "kmsg", "journal+console",
                   "kmsg+console", "socket", "fd"]
    ## ``StandardInput=`` / ``StandardOutput=`` / ``StandardError=`` that
    ## open nothing by path: ``file:``, ``append:``, ``truncate:`` and
    ## ``tty`` are opened by the service manager, as root, before the
    ## sandbox (A9 review round 4, finding 3: ``StandardOutput=truncate:``
    ## wrote into ``/etc``).

  ComparedProps* = ["LoadState", "FragmentPath", "SourcePath", "DropInPaths",
    "OnFailureJobMode", "OnSuccessJobMode", "AllowIsolate",
    "User", "Group", "DynamicUser", "SupplementaryGroups", "PAMName",
    "NoNewPrivileges", "ProtectSystem", "ProtectHome", "PrivateTmp",
    "PrivateDevices", "ProtectKernelTunables", "ProtectKernelModules",
    "ProtectKernelLogs", "ProtectControlGroups", "ProtectClock",
    "ProtectHostname", "ProtectProc", "RestrictNamespaces", "RestrictRealtime",
    "RestrictSUIDSGID", "LockPersonality", "MemoryDenyWriteExecute",
    "SystemCallArchitectures", "SystemCallFilter",
    "CapabilityBoundingSet", "AmbientCapabilities", "UMask",
    "RestrictAddressFamilies", "NoExecPaths", "ExecPaths", "ReadOnlyPaths",
    "ReadWritePaths", "BindPaths", "BindReadOnlyPaths", "TemporaryFileSystem",
    "StateDirectory", "RuntimeDirectory", "CacheDirectory", "LogsDirectory",
    "ConfigurationDirectory", "RootDirectory", "RootImage", "RootEphemeral",
    "RootHash", "RootHashSignature", "RootVerity",
    "MountImages", "ExtensionImages", "ExtensionDirectories", "OpenFile",
    "StandardInput", "StandardOutput", "StandardError", "TTYPath",
    "SecureBits", "KeyringMode", "Personality", "RootDirectoryStartOnly",
    "JoinsNamespaceOf", "NetworkNamespacePath", "IPCNamespacePath",
   
    "EnvironmentFiles", "DeviceAllow", "Delegate", "CoredumpReceive",
    "BPFProgram", "USBFunctionDescriptors", "USBFunctionStrings",
    "ExecSearchPath", "Transient",
    "SELinuxContext", "AccessSELinuxContext", "AppArmorProfile",
    "SmackProcessLabel", "MountFlags", "RootHashPath", "RootHashSignaturePath",
    "UserNamespacePath", "BPFDelegateCommands", "BPFDelegateMaps",
    "BPFDelegatePrograms", "BPFDelegateAttachments", "StateDirectorySymlink",
    "RuntimeDirectorySymlink", "CacheDirectorySymlink", "LogsDirectorySymlink",
    "FailureAction", "SuccessAction",
    "StartLimitAction", "JobTimeoutAction", "CPUSchedulingPolicy",
    "IOSchedulingClass"]
    ## The properties the check compares with the floor (each one's rule is
    ## in ``effectiveFloorProblems``), together with ``ExecProps`` and their
    ## ``Ex`` forms.

  InertProps* = [
    # Identity, documentation and the unit's runtime state.
    "Id", "Names", "Description", "Documentation", "Following", "Perpetual",
    "UnitFileState", "UnitFilePreset", "ActiveState", "SubState",
    "FreezerState", "Result", "CleanResult", "ReloadResult", "LiveMountResult",
    "InvocationID", "NeedDaemonReload", "StatusText", "StatusErrno",
    "StatusBusError", "StatusVarlinkError", "NRestarts", "MainPID",
    "ControlPID", "ControlGroup", "ControlGroupId", "ExecMainPID",
    "ExecMainCode", "ExecMainStatus", "ConditionResult", "AssertResult",
    "Conditions", "Asserts", "CanStart", "CanStop", "CanReload", "CanIsolate",
    "CanClean", "CanFreeze", "CanLiveMount", "Markers", "Refs", "JobId",
    "NFileDescriptorStore", "RestartUSecNext", "MemoryAvailable",
    "EffectiveMemoryHigh", "EffectiveMemoryMax", "EffectiveTasksMax",
    "EffectiveCPUs", "EffectiveMemoryNodes", "OOMKills", "ManagedOOMKills",
    "UID", "GID", "DelegateControllers", "DelegateSubgroup",
    "DelegateNamespaces", "ActivationDetails", "Job", "LoadError", "SliceOf",
    "StateDirectoryQuotaUsage", "CacheDirectoryQuotaUsage",
    "LogsDirectoryQuotaUsage", "DisableControllers", "BlockIODeviceWeight",
    "BlockIOReadBandwidth", "BlockIOWriteBandwidth",
    "ExtraFileDescriptorNames",
    # Dependencies and ordering: which other units start with this one or
    # after it, not what this one may do.
    "Requires", "Requisite", "Wants", "BindsTo", "PartOf", "Upholds",
    "RequiredBy", "RequisiteOf", "WantedBy", "BoundBy", "UpheldBy",
    "ConsistsOf", "Conflicts", "ConflictedBy", "Before", "After",
    "OnSuccess", "OnSuccessOf", "OnFailure", "OnFailureOf", "Triggers",
    "TriggeredBy", "PropagatesReloadTo", "ReloadPropagatedFrom",
    "PropagatesStopTo", "StopPropagatedFrom", "RequiresMountsFor",
    "WantsMountsFor", "Slice", "DefaultDependencies", "StopWhenUnneeded",
    "RefuseManualStart", "RefuseManualStop",
    "IgnoreOnIsolate", "CollectMode", "SurviveFinalKillSignal",
    # Start, stop and restart policy, timeouts and signals.
    "Type", "ExitType", "Restart", "RestartMode", "RestartUSec",
    "RestartSteps", "RestartMaxDelayUSec", "RestartPreventExitStatus",
    "RestartForceExitStatus", "SuccessExitStatus", "RemainAfterExit",
    "GuessMainPID", "PIDFile", "BusName", "NotifyAccess", "TimeoutStartUSec",
    "TimeoutStopUSec", "TimeoutAbortUSec", "TimeoutCleanUSec",
    "TimeoutStartFailureMode", "TimeoutStopFailureMode", "RuntimeMaxUSec",
    "RuntimeRandomizedExtraUSec", "WatchdogUSec", "WatchdogSignal",
    "JobTimeoutUSec", "JobRunningTimeoutUSec",
    "JobTimeoutRebootArgument", "StartLimitIntervalUSec", "StartLimitBurst",
    "FailureActionExitStatus", "SuccessActionExitStatus", "RebootArgument",
    "KillMode", "KillSignal", "RestartKillSignal", "FinalKillSignal",
    "SendSIGKILL", "SendSIGHUP", "ReloadSignal", "OOMPolicy",
    "OOMScoreAdjust", "FileDescriptorStoreMax", "FileDescriptorStorePreserve",
    "SameProcessGroup", "IgnoreSIGPIPE", "NonBlocking", "UtmpIdentifier",
    "UtmpMode", "TTYReset", "TTYVHangup", "TTYVTDisallocate", "TTYRows",
    "TTYColumns", "SetLoginEnvironment", "DebugInvocation",
    # Resource control: how much the service may use, not what it may do.
    "CPUAccounting", "CPUWeight", "StartupCPUWeight", "CPUShares",
    "StartupCPUShares", "CPUQuotaPerSecUSec", "CPUQuotaPeriodUSec",
    "AllowedCPUs", "StartupAllowedCPUs", "AllowedMemoryNodes",
    "StartupAllowedMemoryNodes", "CPUUsageNSec", "IOAccounting", "IOWeight",
    "StartupIOWeight", "IODeviceWeight", "IOReadBandwidthMax",
    "IOWriteBandwidthMax", "IOReadIOPSMax", "IOWriteIOPSMax",
    "IODeviceLatencyTargetUSec", "IOReadBytes", "IOReadOperations",
    "IOWriteBytes", "IOWriteOperations", "BlockIOAccounting", "BlockIOWeight",
    "StartupBlockIOWeight", "MemoryAccounting", "DefaultMemoryLow",
    "DefaultStartupMemoryLow", "DefaultMemoryMin", "MemoryMin", "MemoryLow",
    "StartupMemoryLow", "MemoryHigh", "StartupMemoryHigh", "MemoryMax",
    "StartupMemoryMax", "MemorySwapMax", "StartupMemorySwapMax",
    "MemoryZSwapMax", "StartupMemoryZSwapMax", "MemoryZSwapWriteback",
    "MemoryLimit", "MemoryCurrent", "MemoryPeak", "MemorySwapCurrent",
    "MemorySwapPeak", "MemoryZSwapCurrent", "MemoryKSM",
    "MemoryPressureWatch", "MemoryPressureThresholdUSec", "TasksAccounting",
    "TasksCurrent", "TasksMax", "IPAccounting", "IPIngressBytes",
    "IPIngressPackets", "IPEgressBytes", "IPEgressPackets",
    "ManagedOOMSwap", "ManagedOOMMemoryPressure",
    "ManagedOOMMemoryPressureLimit", "ManagedOOMMemoryPressureDurationUSec",
    "ManagedOOMPreference", "CoredumpFilter", "TimerSlackNSec", "Nice",
    "CPUSchedulingPriority", "CPUSchedulingResetOnFork", "CPUAffinity", "CPUAffinityFromNUMA",
    "NUMAPolicy", "NUMAMask", "IOSchedulingPriority",
    "StateDirectoryAccounting", "StateDirectoryQuota",
    "CacheDirectoryAccounting", "CacheDirectoryQuota",
    "LogsDirectoryAccounting", "LogsDirectoryQuota",
    # Logging.
    "SyslogPriority", "SyslogIdentifier", "SyslogLevelPrefix",
    "SyslogLevel", "SyslogFacility", "LogLevelMax", "LogRateLimitIntervalUSec",
    "LogRateLimitBurst", "LogExtraFields", "LogFilterPatterns",
    "LogNamespace", "SystemCallLog",
    # The errno a denied call returns instead of the kill: the call is
    # still denied either way.
    "SystemCallErrorNumber", "StandardInputFileDescriptorName",
    "StandardOutputFileDescriptorName", "StandardErrorFileDescriptorName",
    "StandardInputData",
    # Settings that only restrict the service further (the floor's own
    # restrictions are compared; these add to them).
    "InaccessiblePaths", "PrivateNetwork", "PrivateUsers", "PrivateUsersEx",
    "PrivateIPC", "PrivateMounts", "PrivatePIDs", "PrivateBPF",
    "PrivateTmpEx", "ProtectControlGroupsEx", "ProtectHostnameEx",
    "RemoveIPC", "ProcSubset", "DevicePolicy", "IPAddressAllow",
    "IPAddressDeny", "IPIngressFilterPath", "IPEgressFilterPath",
    "SocketBindAllow", "SocketBindDeny", "RestrictNetworkInterfaces",
    "RestrictFileSystems", "MountAPIVFS", "BindLogSockets",
    "RootImagePolicy", "MountImagePolicy", "ExtensionImagePolicy",
    "StateDirectoryMode", "RuntimeDirectoryMode", "CacheDirectoryMode",
    "LogsDirectoryMode", "ConfigurationDirectoryMode",
    "RuntimeDirectoryPreserve",
    # The service's own environment and working directory. What a variable
    # can make the service run is bounded by the exec confinement (every
    # mount but the closure is noexec), and the directory is entered as
    # the service's own user.
    "Environment", "PassEnvironment", "UnsetEnvironment", "WorkingDirectory",
    # Timestamps, each by name (round 5: no family wildcard).
    "ActiveEnterTimestamp", "ActiveEnterTimestampMonotonic",
    "ActiveExitTimestamp", "ActiveExitTimestampMonotonic", "AssertTimestamp",
    "AssertTimestampMonotonic", "ConditionTimestamp",
    "ConditionTimestampMonotonic", "ExecMainExitTimestamp",
    "ExecMainExitTimestampMonotonic", "ExecMainHandoffTimestamp",
    "ExecMainHandoffTimestampMonotonic", "ExecMainStartTimestamp",
    "ExecMainStartTimestampMonotonic", "InactiveEnterTimestamp",
    "InactiveEnterTimestampMonotonic", "InactiveExitTimestamp",
    "InactiveExitTimestampMonotonic", "StateChangeTimestamp",
    "StateChangeTimestampMonotonic", "WatchdogTimestamp",
    "WatchdogTimestampMonotonic"]
    ## The properties reviewed as unable to change the service's
    ## credentials, its sandbox, the files it can reach or what it executes
    ## (spec §10.1, A9 review round 4). A property ``systemctl show``
    ## reports that is in neither this list, ``ComparedProps`` nor
    ## ``ExecProps`` refuses the unit, so a setting a newer systemd adds is
    ## refused until it is reviewed. Timestamps (``*Timestamp``,
    ## ``*TimestampMonotonic``) and resource limits (``Limit*``: rlimits,
    ## which only lower what the service may use) are reviewed as
    ## families until round 5; every name is now listed (A9 review round 5,
    ## finding 3), and a ``Limit*`` is compared with the manager's default
    ## (``LimitProps``).

const LimitProps* = [
    "LimitAS", "LimitASSoft", "LimitCORE", "LimitCORESoft", "LimitCPU",
    "LimitCPUSoft", "LimitDATA", "LimitDATASoft", "LimitFSIZE",
    "LimitFSIZESoft", "LimitLOCKS", "LimitLOCKSSoft", "LimitMEMLOCK",
    "LimitMEMLOCKSoft", "LimitMSGQUEUE", "LimitMSGQUEUESoft", "LimitNICE",
    "LimitNICESoft", "LimitNOFILE", "LimitNOFILESoft", "LimitNPROC",
    "LimitNPROCSoft", "LimitRSS", "LimitRSSSoft", "LimitRTPRIO",
    "LimitRTPRIOSoft", "LimitRTTIME", "LimitRTTIMESoft", "LimitSIGPENDING",
    "LimitSIGPENDINGSoft", "LimitSTACK", "LimitSTACKSoft"]
    ## The resource limits: each compared with the service manager's own
    ## default (``DefaultLimit<X>``), which a unit may lower but not raise
    ## (``LimitMEMLOCK=infinity`` raises it; A9 review round 5, finding 3).

const
  FileJudgedProps* = ["LoadCredential", "LoadCredentialEncrypted",
    "ImportCredential", "ImportCredentialEx", "NFTSet", "RootImageOptions",
    "SetCredential", "SetCredentialEncrypted", "Sockets"]
    ## Settings ``systemctl show`` reports as ``[unprintable]`` (measured on
    ## systemd 252, 255, 257 and 259; A9 review round 6, finding 4), or do
    ## not print at all (``Sockets=``, reported only as the socket's
    ## ``Triggers=``): their
    ## rules read the files systemd loaded (``EffectiveInput.loaded``),
    ## which provenance holds to the generation's own bytes.

  RequiredProps* = [
    "LoadState", "FragmentPath", "SourcePath", "DropInPaths", "User",
    "Group", "DynamicUser", "SupplementaryGroups", "PAMName",
    "NoNewPrivileges", "ProtectSystem", "ProtectHome", "PrivateTmp",
    "PrivateDevices", "ProtectKernelTunables", "ProtectKernelModules",
    "ProtectKernelLogs", "ProtectControlGroups", "ProtectClock",
    "ProtectHostname", "ProtectProc", "RestrictNamespaces",
    "RestrictRealtime", "RestrictSUIDSGID", "LockPersonality",
    "MemoryDenyWriteExecute", "SystemCallArchitectures", "SystemCallFilter",
    "CapabilityBoundingSet", "AmbientCapabilities", "UMask",
    "RestrictAddressFamilies", "NoExecPaths", "ExecPaths", "ReadOnlyPaths",
    "ReadWritePaths", "BindPaths", "BindReadOnlyPaths",
    "TemporaryFileSystem", "StateDirectory", "RuntimeDirectory",
    "CacheDirectory", "LogsDirectory", "ConfigurationDirectory",
    "RootDirectory", "RootImage", "RootHash", "RootHashSignature",
    "RootVerity", "MountImages", "ExtensionImages", "ExtensionDirectories",
    "StandardInput", "StandardOutput", "StandardError", "TTYPath",
    "SecureBits", "KeyringMode", "Personality", "RootDirectoryStartOnly",
    "JoinsNamespaceOf", "NetworkNamespacePath", "IPCNamespacePath",
    "Delegate", "USBFunctionDescriptors", "USBFunctionStrings",
    "ExecSearchPath", "Transient", "SELinuxContext", "AccessSELinuxContext",
    "AppArmorProfile", "SmackProcessLabel", "MountFlags", "RootHashPath",
    "RootHashSignaturePath", "FailureAction", "SuccessAction",
    "StartLimitAction", "JobTimeoutAction", "CPUSchedulingPolicy",
    "IOSchedulingClass"]
    ## The compared properties every supported systemd prints under
    ## ``systemctl show --all`` for a unit that sets none of them
    ## (``fixtures/systemd_properties/show-all-minimal-*``, all four
    ## bases): absent, they
    ## refuse, never pass (A9 review round 6, finding 3). The other
    ## compared properties are printed only when set, or only by newer
    ## systemd.

proc isInertProp*(k: string): bool =
  when mutated("inert-families-by-pattern"):
    # Falsifying build: round 4's family wildcards.
    if k.endsWith("Timestamp") or k.endsWith("TimestampMonotonic") or
        k.startsWith("Limit"): return true
  k in InertProps

proc isExecProp*(k: string): bool =
  k in ExecProps or (k.endsWith("Ex") and k[0 ..< k.len - 2] in ExecProps)

proc parseShow*(text: string): ShowProps =
  ## ``key=value`` lines (the order differs between systemd versions). A
  ## key systemd prints on several lines (``EnvironmentFiles=``,
  ## ``*DirectorySymlink=``, ``BindPaths=`` ... one entry per line) gets
  ## every value, space-separated, so every entry is judged; round 5 kept
  ## only the last line (A9 review round 6, finding 2).
  for l in text.splitLines():
    let eq = l.find('=')
    if eq <= 0: continue
    let k = l[0 ..< eq]
    let v = l[eq + 1 .. ^1]
    when mutated("show-last-line-only"):
      result[k] = v
    else:
      if k in result and result[k].len > 0 and v.len > 0:
        result[k] = result[k] & " " & v
      elif k notin result or v.len > 0:
        result[k] = v

proc parseShowLines*(text: string): ShowLines =
  ## Every ``key=value`` line, per key in order.
  for l in text.splitLines():
    let eq = l.find('=')
    if eq > 0: result.mgetOrPut(l[0 ..< eq], @[]).add(l[eq + 1 .. ^1])

proc showUnitText*(unit: string): string =
  ## Everything ``systemctl show`` reports for ``unit`` (every property
  ## with a value; raises when systemd will not show it). Run through
  ## ``host_exec`` (the distribution's systemctl by absolute path, a fixed
  ## environment).
  let r = runSystemctl(["show", "--all", "--no-pager", "--", unit])
  if r.exitCode != 0:
    raise newException(OSError, "systemctl show " & unit & ": " &
                       r.output.strip())
  r.output

proc showUnit*(unit: string): ShowProps =
  parseShow(showUnitText(unit))

proc execEntries*(lines: ShowLines; key: string):
    seq[tuple[path: string; flags: seq[string]]] =
  ## The commands of ``<key>Ex`` (``{ path=... ; argv[]=... ; flags=... ;
  ## ... }``), each with its executable and flags.
  for l in lines.getOrDefault(key & "Ex"):
    var path = ""
    var flags: seq[string]
    for part in l.strip(chars = {'{', '}', ' '}).split(" ; "):
      let p = part.strip()
      if p.startsWith("path="): path = p[5 .. ^1]
      elif p.startsWith("flags="): flags = p[6 .. ^1].splitWhitespace()
    result.add((path: path, flags: flags))

const PrivilegedExecFlags* = ["privileged", "no-setuid", "ambient"]
  ## The command flags of the ``+``, ``!`` and ``!!`` prefixes: the command
  ## runs with full privileges (``+``), or without the user change, as root
  ## (``!``; ``!!`` where the kernel has no ambient capabilities).

proc privilegedExecProblems*(lines: ShowLines):
    seq[tuple[key, msg: string]] =
  ## The commands of a unit, as ``systemctl show`` prints them (``lines``),
  ## that carry a flag of ``PrivilegedExecFlags``, one line each: a unit
  ## that runs with ``DynamicUser=yes`` may run none, whatever its waiver.
  for k in ExecProps:
    for c in execEntries(lines, k):
      for f in c.flags:
        if f in PrivilegedExecFlags:
          result.add((k, "DynamicUser=yes with " & k & " " & c.path &
            " carrying the flag " & f & " (a '+', '!' or '!!' prefix: the " &
            "command runs as root, not as the dynamic account)"))
          break

proc floorBlock*(rendered: string): Table[string, seq[string]] =
  ## The settings of the floor block the add-on rendered into a unit file:
  ## every ``key=value`` line from ``FloorMarker`` to the end of its
  ## ``[Service]`` section, comments skipped; a key's lines in order.
  var inBlock = false
  for raw in rendered.splitLines():
    let l = raw.strip()
    if l == FloorMarker:
      inBlock = true
      continue
    if not inBlock: continue
    if l.startsWith("[") and l.endsWith("]"): break
    if l.len == 0 or l[0] in {'#', ';'}: continue
    let eq = l.find('=')
    if eq <= 0: continue
    result.mgetOrPut(l[0 ..< eq], @[]).add(l[eq + 1 .. ^1])

proc exceptionKeys*(exceptions: openArray[string]): HashSet[string] =
  ## The settings ``floorExceptions`` names (``Setting: why`` /
  ## ``Setting+values: why``).
  for e in exceptions:
    var k = e.split(':', 1)[0].strip()
    let plus = k.find('+')
    if plus > 0: k = k[0 ..< plus].strip()
    result.incl(k)

proc words(v: string): seq[string] = v.splitWhitespace()

proc pathSet(v: string): HashSet[string] =
  for t in words(v):
    let q = t.strip(leading = true, trailing = false, chars = {'-', '+'})
    if q.len > 0: result.incl(normalisedPath(q))

proc versionNumber(version: string): int =
  ## ``1``, ``2`` / ``2-prekeep``, ``3``, ``4``; "" is today's.
  let v = if version.len == 0: FloorVersion else: version
  try: parseInt(v.split('-')[0]) except ValueError: 0

proc writablePlaces*(show: ShowProps): seq[string] =
  ## Every place the unit can write that systemd sets up for it, as
  ## systemd shows them: ``ReadWritePaths=``, each writable bind's
  ## destination (``BindPaths=``; a ``BindReadOnlyPaths=`` one is not)
  ## (``[-]src:dst:opts``), each tmpfs (``path:opts``), each
  ## ``*Directory=`` under its root.
  for t in words(show.getOrDefault("ReadWritePaths")):
    result.add(t.strip(leading = true, trailing = false, chars = {'-', '+'}))
  # BindReadOnlyPaths= destinations are read-only (an apt closure's /usr
  # is one): not writable places (A9 review round 4, finding 5).
  for k in ["BindPaths"]:
    for t in words(show.getOrDefault(k)):
      let parts = t.strip(leading = true, trailing = false,
                          chars = {'-', '+'}).split(':')
      result.add(if parts.len >= 2: parts[1] else: parts[0])
  for t in words(show.getOrDefault("TemporaryFileSystem")):
    result.add(t.split(':')[0])
  for (k, root) in DirectoryRoots:
    for t in words(show.getOrDefault(k)):
      result.add(root & "/" & t.split(':')[0])

type AccountLookupFailed* = object of OSError
  ## getent could not answer: not "no such entry" (exit 2) but an error --
  ## getent missing, an NSS backend down, any other exit. The account is
  ## then unknown, never nonexistent (A13 review round 5: under
  ## DynamicUser=yes an authoritative "not found" allocates a dynamic user,
  ## so an error read as "not found" would wave a static account through).

proc getentAt*(exe, db, key: string): tuple[found: bool; fields: seq[string]] =
  ## ``<exe> <db> -- <key>`` (getent): found and its fields, or not found
  ## (exit 2, getent(1): "One or more supplied key could not be found in
  ## the database"). Any other outcome raises ``AccountLookupFailed``.
  if exe.len == 0:
    raise newException(AccountLookupFailed, "getent not found at " &
      GetentCandidates.join(" or "))
  let r = runHostTool([exe, db, "--", key], mergeStderr = false)
  when mutated("getent-errors-as-absent"):
    # Falsifying build: every non-zero exit read as "not found".
    if r.exitCode != 0: return (false, @[])
  case r.exitCode
  of 0: (true, r.output.strip().splitLines()[0].split(':'))
  of 2: (false, @[])
  else:
    raise newException(AccountLookupFailed, "getent " & db & " " & key &
      " exited " & $r.exitCode & ": " & r.output.strip())

proc getent(db: string; key: string): tuple[found: bool; fields: seq[string]] =
  ## ``getentAt`` with the host's getent.
  getentAt(resolveHostTool(GetentCandidates), db, key)

proc systemGid*(group: string): int =
  ## The gid ``getent group`` gives ``group``, -1 when it has none (exit
  ## 2). Raises ``AccountLookupFailed`` when getent cannot answer.
  let (found, f) = getent("group", group)
  if not found or f.len < 3: return -1
  try: parseInt(f[2]) except ValueError: -1

proc systemUid*(name: string): int =
  ## The uid ``getent passwd`` gives ``name``, -1 when it has none (exit
  ## 2). Raises ``AccountLookupFailed`` when getent cannot answer.
  let (found, f) = getent("passwd", name)
  if not found or f.len < 3: return -1
  try: parseInt(f[2]) except ValueError: -1

proc systemGroups*(name: string): seq[string] =
  ## The groups a static account is in: its primary group (``getent
  ## passwd``'s gid, named by ``getent group``; the number when no group
  ## has it, ``root`` for gid 0) and every group whose member list names it
  ## (``getent group``: /etc/group and NSS). An account getent does not
  ## know is reported in ``root``: refused rather than trusted. Raises
  ## ``AccountLookupFailed`` when getent cannot answer.
  if name.len == 0: return @["root"]
  let (found, f) = getent("passwd", name)
  if not found or f.len < 4: return @["root"]
  let exe = resolveHostTool(GetentCandidates)
  let all = runHostTool([exe, "group"], mergeStderr = false)
  if all.exitCode != 0:
    raise newException(AccountLookupFailed, "getent group exited " &
      $all.exitCode & ": " & all.output.strip())
  var primary = if f[3] == "0": "root" else: f[3]
  for l in all.output.splitLines():
    let g = l.split(':')
    if g.len < 4: continue
    if g[2] == f[3]: primary = g[0]
    elif name in g[3].split(','): result.add(g[0])
  result.insert(primary, 0)

proc systemUserOfUid*(uid: int): string =
  ## The name ``getent passwd`` gives ``uid``, "" when it has none. Raises
  ## ``AccountLookupFailed`` when getent cannot answer.
  if uid < 0: return ""
  let (found, f) = getent("passwd", $uid)
  if not found: return ""
  f[0]

const DynamicUids* = 61184 .. 65519
  ## The uids systemd allocates dynamic users from (systemd's
  ## ``uid_is_dynamic``; docs/UIDS-GIDS.md).

proc systemDynamicUserOf*(uid: int): string =
  ## The name systemd's record of the dynamic user ``uid`` holds, "" when
  ## systemd has allocated no dynamic user with that uid: one file per
  ## allocated uid in ``/run/systemd/dynamic-uid/``, holding the user's
  ## name (systemd ``src/core/dynamic-user.c``).
  if uid notin DynamicUids: return ""
  try:
    readFile("/run/systemd/dynamic-uid/" & $uid).strip(
      chars = {'\0', '\n', ' '})
  except IOError, OSError:
    ""

proc showId*(show: ShowProps; key: string): int =
  ## The id ``systemctl show`` prints for ``key`` (``UID``, ``GID``): the
  ## running unit's, ``UnknownId`` when it prints none (``[not set]``,
  ## for a unit that is not running).
  let v = show.getOrDefault(key).strip()
  if v.len == 0 or not v.allCharsInSet(Digits): return UnknownId
  try: parseInt(v) except ValueError: UnknownId

proc accountProblems*(user, group, supplementaryGroups, dynamicUser,
                      unit: string;
                      uidOf: proc (name: string): int;
                      groupsOf: proc (name: string): seq[string];
                      gidOf: proc (group: string): int;
                      userOfUid: proc (uid: int): string = systemUserOfUid;
                      dynamicUserOf: proc (uid: int): string =
                        systemDynamicUserOf;
                      ownUid = UnknownId; ownGid = UnknownId;
                      createdGroups: seq[string] = @[];
                      reservedNames: seq[string] = @[];
                      heldUids: seq[int] = @[];
                      heldGids: seq[int] = @[]):
                      seq[string] =
  ## Why the account ``unit`` runs with these settings (as ``systemctl
  ## show`` prints them) breaks the floor, one line each: it runs as uid 0,
  ## holds a privileged group (``PrivilegedGroups``, by gid), or does not
  ## resolve. The account is resolved by ``resolveServiceAccount`` over the
  ## account databases ``uidOf``, ``groupsOf`` (every group an account is
  ## in, its primary group first: ``systemGroups``) and ``gidOf`` -- the
  ## live host's, through getent, in a product build.
  ##
  ## Every group ``groupsOf`` names counts as held, the primary group as
  ## well even when ``Group=`` replaces it: a refusal more than systemd
  ## needs, never less.
  ##
  ## Under ``DynamicUser=yes`` (any spelling systemd reads as true) the
  ## account rules of ``service_account.dynamicUserAccountProblems`` apply
  ## as well, over these databases: no existing account, no
  ## ``reservedNames`` (the add-on's own units' dynamic users), and no
  ## group the host has unless the add-on created it for the profile
  ## (``createdGroups``) or a unit of the profile holds it. ``ownUid`` and
  ## ``ownGid`` are the ids ``systemctl show`` prints for ``unit``
  ## (``showId``), ``heldUids`` and ``heldGids`` those it prints for the
  ## other units of the profile and the instances of its templates that
  ## hold their ids (``profileDynamicIds``): while such a unit runs, getent
  ## knows its dynamic user and group through nss-systemd, and those ids --
  ## named so by systemd's record (``dynamicUserOf``) -- are not existing
  ## ones for the profile's units, which systemd lets share them (the
  ## instances of a template, units naming the same ``User=``). The dynamic
  ## user of a unit outside the profile is an existing one: taking it
  ## shares that unit's uid and files.
  let dyn = systemdBoolTrue(dynamicUser)
  if dyn and mutated("dynamic-user-trusted"):
    # Falsifying build: round 5's reading, under which DynamicUser=yes
    # skipped the account rules whatever account systemd would use.
    return
  var names: seq[tuple[name: string; gid: int]]
  proc note(n: string; gid: int) =
    for x in names:
      if x.name == n: return
    names.add((n, gid))
  var lookup: AccountLookup
  lookup.uidOf = uidOf
  lookup.gidOf = proc (g: string): int =
    result = gidOf(g)
    note(g, result)
  lookup.primaryGidOf = proc (n: string): int =
    let gs = groupsOf(n)
    if gs.len == 0: return UnknownId
    result = (try: parseInt(gs[0]) except ValueError: gidOf(gs[0]))
    note(gs[0], result)
  lookup.groupsOf = proc (n: string): seq[int] =
    for g in groupsOf(n):
      let gid = (try: parseInt(g) except ValueError: gidOf(g))
      note(g, gid)
      result.add(gid)
  lookup.userOfUid = userOfUid
  # Answered by NSS (getent), as systemd asks it: a name it does not know
  # is no account, so DynamicUser=yes allocates one (service_account,
  # ``AccountLookup.authoritative``).
  lookup.authoritative = true
  var a: ResolvedAccount
  try:
    a = resolveServiceAccount(user, group, supplementaryGroups,
                              dyn, unit, lookup)
  except AccountLookupFailed as x:
    # Unknown, not nonexistent: refused.
    return @["the account databases cannot be read (" & x.msg & "); the " &
             "account is unknown and refused"]
  for u in a.unknown:
    result.add(u & ", which getent does not know or systemd cannot " &
               "resolve: refused, not taken for an unprivileged account")
  if a.uid == 0:
    result.add("runs as root (User=" & user & ", DynamicUser=" &
               dynamicUser & ")")
  if dyn:
    # DynamicUser=yes never combines with an existing account or a
    # privileged group (``service_account.dynamicUserAccountProblems``),
    # judged here over the host's own databases: a host account of the
    # configured name, which the profile alone cannot show, is refused
    # however unprivileged it is, and so is every group the host has that
    # the add-on did not create for the profile. The dynamic users and
    # groups the profile's own units hold are not existing ones: while one
    # runs, getent knows its ids through nss-systemd, at the ids
    # ``systemctl show`` prints for that unit and systemd's record
    # (``dynamicUserOf``) names so. Those of a unit outside the profile
    # are, whoever holds them.
    proc ownDynamic(id, own: int; held: seq[int]; n: string): bool =
      when mutated("dynamic-user-allocated-is-existing"):
        result = false
      elif mutated("dynamic-user-held-by-any-unit"):
        # Falsifying build: the first cut, any allocated dynamic user of
        # that name -- another unit's as well.
        result = id in DynamicUids and dynamicUserOf(id) == n
      elif mutated("dynamic-user-held-by-own-unit-only"):
        # Falsifying build: the second cut, only the ids the judged unit
        # holds itself -- an instance of the same template, or a unit of
        # the profile naming the same User=, that runs is another's.
        result = id in DynamicUids and id == own and dynamicUserOf(id) == n
      else:
        result = id in DynamicUids and (id == own or id in held) and
          dynamicUserOf(id) == n
    var dl: AccountLookup
    dl.uidOf = proc (n: string): int =
      result = uidOf(n)
      if ownDynamic(result, ownUid, heldUids, n): result = UnknownId
    dl.gidOf = proc (g: string): int =
      result = gidOf(g)
      if ownDynamic(result, ownGid, heldGids, g): result = UnknownId
    dl.authoritative = true
    try:
      let existingRefused =
        not mutated("dynamic-user-existing-groups-admitted")
      for p in dynamicUserAccountProblems(user, group, supplementaryGroups,
                                          unit, dl, createdGroups,
                                          existingGroupsRefused = existingRefused,
                                          reservedNames = reservedNames):
        result.add(p)
    except AccountLookupFailed as x:
      result.add("the account databases cannot be read (" & x.msg &
                 "); the account is unknown and refused")
  var privileged = initHashSet[int]()
  privileged.incl(0)
  for n in PrivilegedGroups:
    let gid = (try: parseInt(n) except ValueError: gidOf(n))
    if gid >= 0: privileged.incl(gid)
  proc nameOf(gid: int): string =
    for x in names:
      if x.gid == gid: return x.name
    $gid
  let held = a.allGids
  when mutated("privileged-groups-by-name"):
    # Falsifying build (round 5, finding 4): round 4's rule, by name only
    # -- a second name for a privileged gid, and an unknown group, pass.
    for x in names:
      if x.gid in held and x.name in PrivilegedGroups:
        result.add("runs with the privileged group " & x.name)
    return
  var flagged = initHashSet[int]()
  for gid in held:
    if gid >= 0 and gid in privileged and gid notin flagged:
      flagged.incl(gid)
      result.add("runs with the privileged group " & nameOf(gid) &
                 " (gid " & $gid & ")")
  for x in names:
    if x.gid notin held: continue
    if x.gid == UnknownId:
      # A membership the resolver does not report (it reports what
      # User=, Group= and SupplementaryGroups= name).
      var told = false
      for u in a.unknown:
        if x.name in u: told = true
      if not told:
        result.add("runs with the group " & x.name &
                   ", which getent does not know")
    elif x.name in PrivilegedGroups and x.gid notin flagged:
      # A privileged group's name, whatever gid this host gives it.
      flagged.incl(x.gid)
      result.add("runs with the privileged group " & x.name)

proc limitValue*(v: string): uint64 =
  ## A ``Limit*`` value as systemd shows it; ``infinity`` is the largest.
  if v == "infinity" or v.len == 0: return high(uint64)
  try: uint64(parseBiggestUInt(v)) except ValueError: high(uint64)

type
  PathKind* = enum pkMissing, pkDir, pkLink, pkRegular, pkOther
  PathMeta* = tuple[kind: PathKind; uid: int; mode: int]
    ## What ``lstat(2)`` says of one path: its kind, owner and permission
    ## bits. ``pkMissing`` stands for any failure to read it.
  TraversalProbe* = object
    ## The metadata source of ``ownedTraversal``. The real one reads the
    ## file system (``realTraversalProbe``); a test passes a table, because the
    ## metadata the walker refuses on -- a root-owned link into a directory
    ## an ordinary user may write -- is what an ordinary user cannot make.
    meta*: proc (path: string): PathMeta {.closure, gcsafe.}
    readlink*: proc (path: string): string {.closure, gcsafe.}
      ## The link's target, or "" when it cannot be read.

const MaxTraversalLinks* = 40
  ## The links one resolution may follow, Linux's own bound (path_resolution(7):
  ## "a maximum of 40 symbolic links" per resolution, ``ELOOP`` beyond).

proc realTraversalProbe*(): TraversalProbe =
  ## ``lstat(2)`` and ``readlink(2)`` on the live file system.
  result.meta = proc (path: string): PathMeta {.closure, gcsafe.} =
    var st: Stat
    if lstat(path.cstring, st) != 0: return (pkMissing, -1, 0)
    let k = if S_ISLNK(st.st_mode): pkLink
            elif S_ISDIR(st.st_mode): pkDir
            elif S_ISREG(st.st_mode): pkRegular
            else: pkOther
    (k, int(st.st_uid), int(st.st_mode.cint and 0o7777))
  result.readlink = proc (path: string): string {.closure, gcsafe.} =
    try: expandSymlink(path) except OSError: ""

proc ownedTraversal*(path: string; probe = realTraversalProbe()):
    tuple[problem, resolved: string] =
  ## Resolve ``path`` one component at a time, as the kernel does
  ## (path_resolution(7)), and say why some directory the resolution
  ## passes through is not root-owned and closed to its group and others,
  ## or some link it follows is not root-owned; or "" with the path it
  ## resolves to (A9 review round 21; §10.1's all-parents duty).
  ##
  ## Every directory traversed is checked, on both sides of every link:
  ## the directories above a link, the target a link in the middle of the
  ## path leads to (``/trusted/alias`` -> ``/mutable`` checks ``/mutable``),
  ## and the directories a link's own target passes through
  ## (``/trusted/link`` -> ``/mutable/alias/env`` checks ``/mutable`` even
  ## when ``alias`` leads somewhere safe). A lexical walk of the parents
  ## and a ``realpath(3)`` of the end each miss one of the two. The last
  ## component is not checked here: the caller checks the file it resolves
  ## to. More than ``MaxTraversalLinks`` links, a dangling or unreadable
  ## link, or a component that cannot be read refuses (default-deny).
  if not path.startsWith("/"):
    return ("the path " & path & " is not absolute", "")
  proc dirProblem(d: string; m: PathMeta): string =
    if m.uid != 0: return "its directory " & d & " is not owned by root"
    if (m.mode and 0o022) != 0:
      return "its directory " & d & " is writable by its group or others"
    ""
  when mutated("environment-file-traversal-lexical"):
    # Falsifying build: round 20's walk -- the lexical parents of a final
    # link, then the lexical parents of what realpath(3) answers. A
    # directory reached only through a link in the middle of a link's
    # target is never looked at.
    proc lexical(p: string): string =
      var d = parentDir(p)
      while d.len > 0:
        let m = probe.meta(d)
        if m.kind == pkMissing: return "its directory " & d & " cannot be read"
        if m.kind notin {pkDir, pkLink}: return d & " is not a directory"
        if m.uid != 0: return "its directory " & d & " is not owned by root"
        if m.kind == pkDir and (m.mode and 0o022) != 0:
          return "its directory " & d & " is writable by its group or others"
        if d == "/": break
        d = parentDir(d)
      ""
    proc realpath(p: string): string =
      var pending: seq[string]
      for c in p.split('/'):
        if c.len > 0: pending.insert(c, 0)
      var cur = "/"
      var hops = 0
      while pending.len > 0:
        let c = pending.pop()
        if c == "." : continue
        if c == "..":
          cur = parentDir(cur)
          if cur.len == 0: cur = "/"
          continue
        let next = if cur == "/": "/" & c else: cur & "/" & c
        if probe.meta(next).kind == pkLink:
          inc hops
          if hops > MaxTraversalLinks: return ""
          let t = probe.readlink(next)
          if t.len == 0: return ""
          if t.startsWith("/"): cur = "/"
          var parts: seq[string]
          for x in t.split('/'):
            if x.len > 0: parts.add(x)
          for i in countdown(parts.high, 0): pending.add(parts[i])
        else: cur = next
      cur
    if probe.meta(path).kind == pkLink:
      let w = lexical(path)
      if w.len > 0: return (w, "")
    let rpath = realpath(path)
    if rpath.len == 0: return ("the path cannot be resolved", "")
    let w = lexical(rpath)
    if w.len > 0: return (w, "")
    return ("", rpath)
  let root = probe.meta("/")
  if root.kind != pkDir: return ("its directory / cannot be read", "")
  let rp = dirProblem("/", root)
  if rp.len > 0: return (rp, "")
  var pending: seq[string]      # the components still to resolve, reversed
  for c in path.split('/'):
    if c.len > 0: pending.insert(c, 0)
  var cur = "/"
  var links = 0
  while pending.len > 0:
    let c = pending.pop()
    if c == ".": continue
    if c == "..":
      # Already checked on the way down; ``/..`` is ``/``.
      cur = parentDir(cur)
      if cur.len == 0: cur = "/"
      continue
    let next = if cur == "/": "/" & c else: cur & "/" & c
    let last = pending.len == 0
    let m = probe.meta(next)
    case m.kind
    of pkMissing:
      return ((if last: "it does not exist (or cannot be read): " & next
               else: "its directory " & next & " cannot be read"), "")
    of pkLink:
      if m.uid != 0: return ("the link " & next & " is not owned by root", "")
      inc links
      if links > MaxTraversalLinks:
        return ("resolving it follows more than " & $MaxTraversalLinks &
                " links", "")
      let t = probe.readlink(next)
      if t.len == 0: return ("the link " & next & " cannot be read", "")
      if t.startsWith("/"): cur = "/"
      var parts: seq[string]
      for p in t.split('/'):
        if p.len > 0: parts.add(p)
      for i in countdown(parts.high, 0): pending.add(parts[i])
    of pkDir:
      if not last:
        let why = dirProblem(next, m)
        if why.len > 0: return (why, "")
      cur = next
    of pkRegular, pkOther:
      if not last: return (next & " is not a directory", "")
      cur = next
  ("", cur)

proc firstComponentPaths*(show: ShowProps): seq[tuple[key, path: string]] =
  ## The first component of every ``*Directory=`` value and link systemd
  ## reports, under its root (``RuntimeDirectory=a/b`` -> ``/run/a``).
  for (k, root) in DirectoryRoots:
    for t in words(show.getOrDefault(k)):
      let first = t.split(':')[0].split('/')[0]
      if first.len > 0: result.add((k, normalisedPath(root & "/" & first)))
    for t in words(show.getOrDefault(k & "Symlink")):
      let c = t.find(':')
      if c >= 0 and t[c + 1 .. ^1].len > 0 and not t[c + 1 .. ^1].startsWith("/"):
        result.add((k & "Symlink", normalisedPath(root & "/" &
                    t[c + 1 .. ^1].split('/')[0])))

type
  PathIdentity* = tuple[exists: bool; dev, ino: uint64; btime: int64]
    ## A path's identity (``statx(2)``, not following a final link): its
    ## device, inode and birth time in nanoseconds since the epoch (§13
    ## decision 76). A file system reuses a freed inode number at once
    ## (ext4 does), so device and inode alone do not tell a directory from
    ## the next one made at the same path; the birth time does. ``btime``
    ## is 0 where the file system reports none, and such a path never
    ## matches a record (fail closed).
  CreatedDir* = object
    ## One entry of ``floor-created-dirs`` (§13 decisions 68 and 76): the
    ## directory the start of ``unit`` created, with the identity it had
    ## then and the unit's ``InvocationID`` at that start (decision 71).
    unit*: string
    dev*, ino*: uint64
    btime*: int64
    invocation*: string
  SystemdView* = object
    ## What systemd's own state says about a directory of a unit, for §13
    ## decisions 71 and 77 (``systemdRecreated``).
    dynamicUid*: int
      ## the uid whose record in ``/run/systemd/dynamic-uid/`` names the
      ## unit's dynamic user, or -1 (systemd ``src/core/dynamic-user.c``:
      ## one file per allocated uid, holding the user's name); logged only
    owner*: int
      ## the directory's owner, through systemd's own ``private/<name>``
      ## link of a dynamic user and no other link; -1 when it cannot be
      ## read; logged only: ownership is never evidence (decision 67)
    btime*: int64
      ## the directory's birth time, nanoseconds since the epoch, through
      ## that link; 0 when the file system reports none
    ctime*: int64
      ## the directory's ctime, seconds; logged only (systemd's adoption of
      ## an existing tree, and any write into it, move it)
    invocationId*: string
      ## the unit's current ``InvocationID``
    invocationStart*: int64
      ## when its current invocation began (``InactiveExitTimestamp``),
      ## nanoseconds since the epoch; 0 when unknown
    nRestarts*: int
      ## ``NRestarts``, read in the same call (§13 decision 156)
    restartDelay*: int64
      ## the ``Restart=`` delay in nanoseconds, read in the same call
    mainStart*: int64
      ## when the main process of its current or last run started
      ## (``ExecMainStartTimestamp``), nanoseconds since the epoch; 0 when
      ## systemd does not say. Read in the same ``systemctl show`` as the
      ## start, the end and the state (§13 decision 141).
    stopped*: bool
      ## the unit is not running (its ``ActiveState`` is none of
      ## ``active``, ``activating``, ``reloading``), or systemd does not say
    lastStop*: int64
      ## when its last run ended (``InactiveEnterTimestamp``), nanoseconds
      ## since the epoch; 0 when unknown. Read with the start, the
      ## ``InvocationID`` and the state in one ``systemctl show``, so the
      ## four are one snapshot (A9 review round 12, finding 5).

# statx(2) through the raw system call: glibc and the static musl build
# both have syscall(2), and the struct is the kernel's own
# (include/uapi/linux/stat.h; https://man7.org/linux/man-pages/man2/statx.2.html).
type
  StatxTimestamp {.pure.} = object
    tvSec: int64
    tvNsec: uint32
    reserved: int32
  StatxBuf {.pure.} = object
    mask, blksize: uint32
    attributes: uint64
    nlink, uid, gid: uint32
    mode, spare0: uint16
    ino, size, blocks, attributesMask: uint64
    atime, btime, ctime, mtime: StatxTimestamp
    rdevMajor, rdevMinor, devMajor, devMinor: uint32
    spare2: array[14, uint64]

proc c_syscall(n: clong): clong {.importc: "syscall", varargs, header: "<unistd.h>".}

const
  SysStatx =
    # The numbers are Linux's; elsewhere (macOS arm64 also defines arm64)
    # there is no statx, so no identity is read and every check that needs
    # one refuses.
    when not defined(linux): -1
    elif defined(amd64): 332
    elif defined(arm64): 291
    elif defined(arm): 397
    elif defined(i386): 383
    else: -1
  AtFdcwd = -100
  AtSymlinkNoFollow = 0x100
  StatxIno = 0x100'u32
  StatxBtime = 0x800'u32

proc statxOf(path: string; follow: bool): tuple[ok: bool; buf: StatxBuf; err: cint] =
  ## ``statx(2)`` of ``path``: the inode and the birth time it reports, or
  ## the ``errno`` it failed with (``ENOSYS`` where there is no statx).
  when SysStatx < 0:
    return (false, StatxBuf(), ENOSYS)
  else:
    var buf: StatxBuf
    let flags = (if follow: 0 else: AtSymlinkNoFollow)
    let r = c_syscall(clong(SysStatx), cint(AtFdcwd), path.cstring, cint(flags),
                      cuint(StatxIno or StatxBtime), addr buf)
    (r == 0, buf, (if r == 0: 0.cint else: errno))

proc identityOfPath*(path: string): PathIdentity =
  ## ``path``'s identity now (not following a final link), or not there.
  ## Only ``ENOENT`` (and ``ENOTDIR`` on a component) means absent. Any other
  ## failure (``EACCES``, ``EPERM`` from a filter, ``ELOOP``, ``EIO``,
  ## ``ENOSYS``) reads as a path that exists with no identity known: it
  ## never matches a record and is never taken as absent, so every check
  ## that needs it refuses (A9 review round 12, finding 6).
  let (ok, b, err) = statxOf(path, follow = false)
  if not ok:
    when mutated("statx-errors-absent"):
      return (false, 0'u64, 0'u64, 0'i64)   # Falsifying build: round 11's reading
    else:
      if err in [ENOENT, ENOTDIR]: return (false, 0'u64, 0'u64, 0'i64)
      return (true, 0'u64, 0'u64, 0'i64)
  let bt =
    when mutated("identity-without-btime"):
      1'i64        # Falsifying build: every birth time alike, so device and inode decide
    else:
      if (b.mask and StatxBtime) != 0:
        b.btime.tvSec * 1_000_000_000'i64 + int64(b.btime.tvNsec)
      else: 0'i64
  (true, (uint64(b.devMajor) shl 32) or uint64(b.devMinor), b.ino, bt)

proc birthTimeOf*(path: string; follow = true): int64 =
  ## ``path``'s birth time in nanoseconds (following links unless told
  ## not to), or 0 where the file system reports none.
  let (ok, b, _) = statxOf(path, follow)
  if not ok or (b.mask and StatxBtime) == 0: return 0
  b.btime.tvSec * 1_000_000_000'i64 + int64(b.btime.tvNsec)

proc sameIdentity*(c: CreatedDir; now: PathIdentity): bool =
  ## The recorded directory is the one at the path now: same device,
  ## inode and birth time, the birth time known (§13 decision 76). The one
  ## comparison of a record with a path's identity: the effective check
  ## (``createdForUnit``, ``startMayCreate``) and the record's own upkeep
  ## (``addon_apply.recordCreatedDirs``, ``recordStartedSince``) all call
  ## it, so the falsifier below reaches every one of them (issue
  ## 2026-11-13-floor-decision-76-birth-time-is-never-tested-against-a-reused-inode).
  when mutated("same-identity-ignores-btime"):
    # Falsifying build: both birth times known, but not compared, so a
    # reused inode passes (A9 review round 12, finding 7).
    now.exists and now.btime != 0 and c.btime != 0 and c.dev == now.dev and
      c.ino == now.ino
  else:
    now.exists and now.btime != 0 and c.btime != 0 and c.dev == now.dev and
      c.ino == now.ino and c.btime == now.btime

const ObservationInstanceTag* = "@repro-addon-observe."
  ## The instance name the add-on checks a template under
  ## (``collision.templateObservationName``); it never runs.

proc isObservationInstance*(unit: string): bool =
  ObservationInstanceTag in unit

proc flooredKey*(unit: string): string =
  ## The floored resource a unit name stands for: a template's instances
  ## and its observation instance are the template (``a@x.service`` ->
  ## ``a@.service``), any other unit is itself. A template's instances can
  ## only share their directories (a directory is the stem, exactly, and
  ## takes no specifier), so what one instance's start created is the
  ## template's (A9 review round 11, finding 4).
  when mutated("instances-not-shared"):
    return unit
  let at = unit.find('@')
  let dot = unit.rfind('.')
  if at > 0 and dot > at: unit[0 .. at] & unit[dot .. ^1] else: unit

proc createdForUnit*(path, unit: string; now: PathIdentity;
                     created: Table[string, CreatedDir];
                     ledgerDirs: HashSet[string]): bool =
  ## ``path`` was created for ``unit`` (§13 decision 67): the add-on
  ## recorded it when the unit's own start created it and it is still that
  ## directory (the same device, inode and birth time, §13 decisions 68 and
  ## 76), or the ledger names it as a directory the add-on made. Nothing
  ## else counts: not who owns it, not a dynamic id, not a link into
  ## ``private/``. A template's instances share it (``flooredKey``).
  if path in ledgerDirs: return true
  if path notin created: return false
  let c = created[path]
  if flooredKey(c.unit) != flooredKey(unit): return false
  when mutated("created-dirs-by-path"):
    return true
  sameIdentity(c, now)

proc startMayCreate*(path, unit: string; now: PathIdentity;
                     created: Table[string, CreatedDir];
                     acceptedNow: openArray[string] = []): bool =
  ## ``path`` is one the start of ``unit`` in this switch may create, so the
  ## record is written for it right after that start (§13 decision 68): it
  ## is absent now, or it is the unit's recorded directory, which a restart
  ## removes and makes again with a new identity (systemd.exec(5),
  ## ``RuntimeDirectoryPreserve=no``). So is one this switch's check just
  ## accepted as made again by systemd (``acceptedNow``, §13 decision 71).
  ## Anything else that exists is not the unit's to record.
  if not now.exists: return true
  when not mutated("accepted-not-rerecorded"):
    if path in acceptedNow: return true
  when mutated("created-dirs-not-rerecorded"):
    return false
  path in created and flooredKey(created[path].unit) == flooredKey(unit) and
    sameIdentity(created[path], now)

type
  RecreatedAcceptance* = object
    ## A template's directory that §13 decision 71 accepted as made again
    ## under one or more of its names in one effective check, not yet
    ## recorded or logged (``noteRecreated``, ``commitRecreatedProblems``).
    path*: string        ## the directory (a first component)
    unit*: string        ## the instance whose run made it, as first judged
    key*: string         ## the setting that declares it (``RuntimeDirectory``, ...)
    view*: SystemdView   ## systemd's state it was accepted on
    names*: seq[string]  ## the names of the template that accepted it

proc noteRecreated*(t: var seq[RecreatedAcceptance];
                    name, path, unit, key: string; v: SystemdView) =
  ## Hold the acceptance of ``path`` under the template's name ``name``
  ## until every name of the template has been checked: one entry per
  ## directory, whichever names accept it, so it is recorded and logged
  ## once (§13 decision 71; issue 2026-11-13-floor-template-observation-
  ## instance-refuses-a-directory-its-instance-restart-made).
  when not mutated("template-acceptance-per-name"):
    # Falsifying build: one entry per name, so a directory is recorded and
    # logged once for every name that accepted it.
    for a in t.mitems:
      if a.path == path:
        if name notin a.names: a.names.add(name)
        return
  t.add(RecreatedAcceptance(path: path, unit: unit, key: key, view: v,
                            names: @[name]))

proc commitRecreatedProblems*(t: openArray[RecreatedAcceptance];
                              refused: HashSet[string];
                              write: proc (path, unit: string; v: SystemdView): bool;
                              written: var seq[RecreatedAcceptance]): seq[string] =
  ## After every name of a template has been checked: record and log each
  ## held acceptance once, through ``write``, unless any name of the
  ## template refused the directory (``refused``, rule existing-tree), in
  ## whatever order, so a refused check rewrites no record. ``written``
  ## gets each one written. A write that fails refuses the directory under
  ## each name that accepted it -- one tagged line each, the result -- as
  ## an acceptance that cannot be logged is not made (§13 decision 71; A9
  ## review round 11, finding 6; issue 2026-11-13-floor-template-
  ## observation-instance-refuses-a-directory-its-instance-restart-made).
  for a in t:
    when not mutated("template-refused-written"):
      # Falsifying build: a directory a later name refused is written
      # anyway.
      if a.path in refused: continue
    if write != nil and write(a.path, a.unit, a.view):
      written.add(a)
      continue
    for n in a.names:
      result.add(n & ": " & a.key & " " & a.path &
        ": systemd made it again for the unit, but the acceptance could " &
        "not be recorded and logged (§13 decision 71); it stays refused " &
        "[rule:existing-tree key:" & a.key & "]")

proc declaredDirectories*(show: ShowProps): seq[string] =
  ## Every directory the unit declares, as systemd resolves it: each
  ## ``RuntimeDirectory=``, ``StateDirectory=``, ``CacheDirectory=``,
  ## ``LogsDirectory=`` and ``ConfigurationDirectory=`` value under its root
  ## (systemd.exec(5)), the whole value, not its first component.
  for (k, root) in DirectoryRoots:
    for t in words(show.getOrDefault(k)):
      let d = t.split(':')[0]
      if d.len > 0: result.add(normalisedPath(root & "/" & d))

const RestartWindowNs* = 100_000_000'i64
  ## Spec §10.1 round 12, "A directory made again outside a switch": how much
  ## earlier than the start systemd reports a directory made for that start
  ## may be born. systemd 252 makes it in the child it forks before it
  ## stamps the start (up to 17.6 ms measured on debian-12); 100 ms covers
  ## that with room. The residual -- a tree a root process makes in that
  ## window before a start is taken as systemd's -- is reported to the
  ## owner, whose answer to that question is still open: this is an
  ## implementation amendment, not an owner decision.

const RunStartToleranceNs* = (when hostCPU == "amd64": 1_000_000_000'i64
                              else: 8_000_000_000'i64)
  ## §13 decisions 141, 145 and 147: how much later than the start of a
  ## unit's run (``InactiveExitTimestamp``) a directory systemd made for it
  ## may be born. systemd makes the directories as it spawns the run's first
  ## process (systemd 257 first executes its ``systemd-executor``), after it
  ## stamps that start. Measured, birth minus ``InactiveExitTimestamp``, over
  ## transient units with and without an ``ExecStartPre=``, idle and under 2x
  ## and 8x ``nproc`` busy loops, on a host at load average 40 to 60 (the A9
  ## round-14 record):
  ##
  ## * amd64 (KVM): at most 9.2 ms on debian-12 (systemd 252), 215.9 ms on
  ##   debian-13 (systemd 257) -- over round 13's 250 ms with no margin, so
  ##   1 s (4.6 times the worst);
  ## * arm64 (debian-13) and armhf (ubuntu-24.04), under TCG emulation: at
  ##   most 3.54 s and 3.42 s, so 8 s (2.3 times the worst). Native hardware
  ##   was not measured.
  ##
  ## The residual: a tree a root process makes at the path within this long
  ## after a run of the unit begins is taken as systemd's.

proc runStartOf*(v: SystemdView): int64 =
  ## When the unit's current or last run really began (§13 decision 156).
  ## ``InactiveExitTimestamp``, except after an automatic restart
  ## (``NRestarts`` above 0): systemd 257 stamps that when the unit leaves
  ## ``failed`` for its ``RestartSec=`` wait, so the run itself begins the
  ## delay later, and it is ``InactiveExitTimestamp`` plus the delay --
  ## never later than the main process's start, which no run follows, so
  ## that on systemd 252, which stamps the new run's start itself, the
  ## bound does not move out by the delay.
  result = v.invocationStart
  when mutated("recreated-bound-from-inactive-exit-only"):
    return
  if v.nRestarts > 0 and v.restartDelay > 0:
    var s = v.invocationStart + v.restartDelay
    if v.mainStart > 0: s = min(s, v.mainStart)
    result = max(result, s)

proc systemdRecreated*(path, unit: string; declared: openArray[string];
                       created: Table[string, CreatedDir]; dynamic: bool;
                       v: SystemdView): string =
  ## Why ``path``, recorded for ``unit`` under another identity, may not be
  ## taken as made again for it by systemd, or "" (§13 decision 71): a
  ## restart outside a switch (``Restart=``, an operator), or an activation
  ## by its socket or timer, removes and makes again a directory the
  ## add-on recorded at the unit's start in a switch. All three must hold:
  ##
  ## 1. the record names ``path`` for this same unit;
  ## 2. ``path`` is exactly one of the directories the unit declares
  ##    (``declaredDirectories``), never a prefix or a parent of one;
  ## 3. systemd's state shows a run of the unit made it (§13 decision 77,
  ##    as spec §10.1 round 12, "A directory made again outside a switch" and
  ##    "A stopped unit's directory" amend it), for a static and a dynamic
  ##    user alike: the unit's
  ##    ``InvocationID`` differs from the one recorded (it started again
  ##    since), and the directory was born no earlier than
  ##    ``RestartWindowNs`` before that run's start; for a unit that is not
  ##    running now, also no later than that run's end. Where the file
  ##    system reports no birth time, or systemd no invocation, start or
  ##    (for a stopped unit) end, it is refused. Neither ownership nor ctime
  ##    counts: systemd's adoption of an existing tree (it chowns it, or
  ##    moves a public one into ``private/``) and any write into it change
  ##    both, and neither makes the tree new.
  when not mutated("recreated-unrecorded-accepted"):
    if path notin created: return "the add-on has no record of it"
    if flooredKey(created[path].unit) != flooredKey(unit):
      return "the record names it for " & created[path].unit
  when not mutated("recreated-any-path"):
    if path notin declared:
      return "it is not exactly a directory the unit declares"
  when mutated("recreated-by-ctime-or-owner"):
    # Falsifying build: round 10's evidence, ownership or ctime.
    if dynamic:
      if v.dynamicUid >= 0 and v.owner == v.dynamicUid: return ""
      return "not the dynamic uid's"
    if v.invocationId.len > 0 and v.invocationId != created[path].invocation and
        v.ctime * 1_000_000_000'i64 >= v.invocationStart:
      return ""
    return "ctime predates the invocation"
  elif not mutated("recreated-systemd-unchecked"):
    if v.btime == 0:
      return "the file system reports no birth time for it"
    if v.invocationId.len == 0:
      return "systemd reports no invocation of the unit"
    when not mutated("recreated-same-invocation"):
      if path in created and v.invocationId == created[path].invocation:
        return "the unit has not started again since the add-on recorded it " &
          "(the same InvocationID), so no run of it made this tree"
    if v.invocationStart <= 0:
      return "systemd reports no start for the unit's last run"
    let window = (when mutated("recreated-window-exact"): 0'i64 else: RestartWindowNs)
    # The run's real start (``runStartOf``) bounds it from below too:
    # after a Restart= restart, a tree born during the RestartSec= wait,
    # before the run began, is not the run's (A9 review round 16).
    let lower = (when mutated("restart-lower-bound-from-inactive-exit"):
                   v.invocationStart
                 else: runStartOf(v))
    if v.btime < lower - window:
      return "it was born more than " & $(window div 1_000_000) &
        " ms before the unit's last run began"
    if v.stopped:
      # Spec §10.1 round 12, "A stopped unit's directory": a stopped
      # unit's directory passes only if it was
      # born within its last run; a tree made after that run ended (a
      # package, tmpfiles.d, an operator) is not systemd's.
      when not mutated("recreated-while-stopped"):
        if v.lastStop <= 0 or v.lastStop < v.invocationStart:
          return "the unit is not running and systemd reports no end of its last run"
        if v.btime > v.lastStop:
          return "the unit is not running, and the tree was born after its last run ended"
    # §13 decision 141, as decision 145 amends it: an upper bound, counted
    # from the start of the run (``InactiveExitTimestamp``, read in the
    # same ``systemctl show`` as the rest), not from its main process.
    # systemd makes a unit's directories when it spawns the run's FIRST
    # process -- its first ``ExecCondition=``/``ExecStartPre=`` command, or
    # the first ``ExecStart=`` of a oneshot -- which may be seconds before
    # the main process (A9 review round 14, finding 3). A tree born later
    # than the tolerance after the run began is not systemd's.
    when mutated("recreated-bound-from-main-start"):
      # Falsifying build: round 13's bound, from the main process.
      if v.mainStart <= 0:
        return "systemd reports no start of the main process of the unit's last run"
      if v.btime > v.mainStart + RunStartToleranceNs:
        return "it was born more than " & $(RunStartToleranceNs div 1_000_000) &
          " ms after the main process of the unit's last run started"
    elif not mutated("recreated-no-upper-bound"):
      if v.btime > runStartOf(v) + RunStartToleranceNs:
        return "it was born more than " & $(RunStartToleranceNs div 1_000_000) &
          " ms after the unit's last run began, so that run, not systemd " &
          "setting it up, made it (§13 decisions 141 and 145)"
  ""

proc managerPathProblem*(path: string; uid: int; dynamic: bool): string =
  ## Why the service manager may not create ``path`` (a ``*Directory=`` or
  ## its link) for a unit running as ``uid`` (``dynamic``: a dynamic user)
  ## as the host is now, or "": it does not exist yet. An existing path is
  ## judged by its provenance alone (``createdForUnit``; §13 decision 67):
  ## who owns it says nothing of which unit it was made for -- any dynamic
  ## id, a root link into another unit's ``private/``, a static account
  ## other units or packages share (A9 review round 10, finding 1). Round
  ## 7's ``/run/systemd`` for ``RuntimeDirectory=systemd`` is one: the
  ## manager would chown it to the service, as root.
  var st: Stat
  if lstat(path.cstring, st) != 0: return ""
  let owner = int(st.st_uid)
  when mutated("ownership-as-provenance"):
    # Falsifying build: round 9's reading, ownership as provenance.
    if not dynamic and uid > 0 and owner == uid: return ""
    if dynamic:
      if owner in 61184 .. 65519: return ""
      if S_ISLNK(st.st_mode) and owner == 0:
        try:
          if expandSymlink(path).startsWith("private/"): return ""
        except OSError: discard
  "it exists (owned by uid " & $owner & ") and the manager would hand it " &
    "to the service"

proc ownUnitOf*(unit: string; own: HashSet[string]): bool =
  ## ``unit`` is one of the generation's units, or an instance of a
  ## template it installs.
  if unit in own: return true
  let at = unit.find('@')
  let dot = unit.rfind('.')
  at > 0 and dot > at and (unit[0 .. at] & unit[dot .. ^1]) in own

const ImplicitConflicts* = ["shutdown.target", "umount.target"]
  ## What systemd itself adds to ``Conflicts=`` for default dependencies:
  ## ``shutdown.target`` for most units, ``umount.target`` for a mount or a
  ## swap (systemd.special(7)). The add-on's own store mount carries the
  ## second, and every floored unit that reaches ``multi-user.target``
  ## reaches it.

proc implicitConflict*(t: string): bool =
  ## ``t`` is one systemd adds to ``Conflicts=`` itself (``ImplicitConflicts``).
  when mutated("implicit-conflicts-refused"): false
  else: t in ImplicitConflicts

proc depsFrom*(root: string; show: ShowProps;
               startsOf: proc (u: string): seq[string];
               ownUnits: HashSet[string]; triggers = false):
               proc (u: string): seq[string] =
  ## What a unit starts, as the effective check reads it, for a walk from
  ## ``root``: the root's own starting dependencies from ``systemctl show``
  ## (and, for an activator, ``Triggers=``), any other unit's as systemd
  ## reports it (``startsOf``) -- a unit the generation does not install
  ## included. The one dependency reading of the effective half: the
  ## floored service and its activators both walk it (A9 review rounds 9
  ## and 10).
  result = proc (u: string): seq[string] =
    if u == root:
      for k in StartingDependencyKeys: result.add(words(show.getOrDefault(k)))
      if triggers: result.add(words(show.getOrDefault("Triggers")))
    elif startsOf != nil:
      when mutated("reach-stops-at-base-units"):
        # Falsifying build: round 8's walk, which ended at a unit the
        # generation does not install.
        if not ownUnitOf(u, ownUnits): return
      result = startsOf(u)

proc reachedConflicts*(root: string; deps: proc (u: string): seq[string];
                       ownUnits: HashSet[string];
                       conflictsOf: proc (unit: string): seq[string]):
                       seq[tuple[unit, target: string]] =
  ## Each unit of the generation ``root`` reaches (``reachedUnits`` over
  ## ``deps``) whose ``Conflicts=`` names a unit the generation does not
  ## install (§13 decision 55): starting the root starts it, and starting
  ## it stops that unit. Shared by the floored service and its activators.
  if conflictsOf == nil: return
  for u in reachedUnits([root], deps).units:
    if not ownUnitOf(u, ownUnits): continue
    for t in conflictsOf(u):
      if not implicitConflict(t) and not ownUnitOf(t, ownUnits):
        result.add((u, t))


const UnitSuffixes = [".service", ".socket", ".timer", ".path", ".target",
  ".mount", ".automount", ".swap", ".slice", ".scope", ".device"]

proc refusalRuleCodes*(output, stem: string): seq[string] =
  ## The rule codes of the effective check's refusals in ``output`` (an
  ## apply's output) that bear on the units of stem ``stem`` (``<stem>.`` or
  ## ``<stem>@``: its service, socket, instances), for the effective-unit
  ## gate. The check prints one refusal per line under
  ## ``EAddOnFloorNotEffective:`` until ``nothing was started``, each
  ## ``<subject>: <text> [rule:<code> key:<Key>]``. A tagged line counts when
  ## its subject is one of those units or is not a unit at all (the
  ## service manager, the unit search path): such a refusal stops every
  ## unit. A line with no tag counts, as ``untagged``, whatever its subject:
  ## it is a reason the case was refused that no rule names (A9 review round
  ## 10, finding 4).
  var inBlock = false
  for raw in output.splitLines():
    var l = raw.strip()
    if not inBlock:
      let at = l.find(FloorRefusalPrefix)
      if at < 0: continue
      inBlock = true
      l = l[at + FloorRefusalPrefix.len .. ^1].strip()
      if l.len == 0: continue
    if l == "nothing was started":
      inBlock = false
      continue
    if l.len == 0: continue
    let tag = l.rfind("[rule:")
    if tag < 0:
      when not mutated("untagged-lines-skipped"):
        if "untagged" notin result: result.add("untagged")
      continue
    let colon = l.find(": ")
    let subject = if colon >= 0: l[0 ..< colon] else: ""
    let own = subject.startsWith(stem) and subject.len > stem.len and
      subject[stem.len] in {'.', '@'}
    let isUnit = UnitSuffixes.anyIt(subject.endsWith(it))
    if not own and isUnit: continue
    let close = l.find(']', tag)
    var code = ""
    for ch in l[tag + "[rule:".len ..< (if close > 0: close else: l.len)]:
      if ch == ' ': break
      code.add(ch)
    if code notin result: result.add(code)

proc conflictsProblems*(unit: string; show: ShowProps;
                        own: HashSet[string]): seq[string] =
  ## The units ``Conflicts=`` names, as systemd reports them, that the
  ## generation does not install (§13 decision 55). ``shutdown.target`` is
  ## the one systemd adds itself for a unit with default dependencies
  ## (systemd.special(7), systemd.service(5) "Default Dependencies"); one
  ## the unit's own files name is refused there by ``conflictsRefusal``.
  ## (The exception for an exclusive successor's predecessor was withdrawn
  ## by the owner, A9 review round 8.)
  when mutated("conflicts-unchecked"): return
  for t in words(show.getOrDefault("Conflicts")):
    if implicitConflict(t) or ownUnitOf(t, own): continue
    result.add(unit & ": Conflicts=" & t & " names a unit the generation " &
               "does not install; starting the unit would stop it " &
               "[rule:conflicts key:Conflicts]")

proc ownedStorePath*(path: string; owned: openArray[string]): bool =
  ## ``path`` (normalised, no ``..``) lies inside one of the store objects
  ## ``owned``, compared by path component: ``/repro/store`` itself, and a
  ## store path in no owned object, are not.
  for o in owned:
    let r = normalisedPath(o)
    if path == r or path.startsWith(r & "/"): return true

proc withoutFloorBlock*(rendered: string): string =
  ## A rendered unit file without the floor's own block (``FloorMarker`` to
  ## the end of its ``[Service]`` section): the bytes the floor judged
  ## before appending it.
  var inBlock = false
  var lines: seq[string]
  for raw in rendered.split('\n'):
    let l = raw.strip()
    if l == FloorMarker:
      inBlock = true
      continue
    if inBlock and l.startsWith("[") and l.endsWith("]"): inBlock = false
    if not inBlock: lines.add(raw)
  lines.join("\n")

proc environmentFileProblem*(path: string; service = "";
                             owned: openArray[string] = [];
                             adopted = initTable[string, string]();
                             hostRoot = HostRootPrefix): string =
  ## Why the manager may not read ``path`` as root for a floored service's
  ## ``EnvironmentFile=``, or "" (§13 decision 50; A9 review rounds 5-7).
  ## The whole path is resolved, every link in it followed; the file it
  ## resolves to must lie in one of the store objects ``owned`` (the
  ## generation's own, with a recorded digest), or under the service's own
  ## ``/run/repro/secrets/<service>/``. Anything else is refused whatever
  ## its owner or mode: with neither given, every path is. The link (the
  ## add-on materialises an /etc file as a link into the read-only store)
  ## and its directories, and the file and its directories, must also be
  ## root-owned and closed to group and others, so nothing could swap them.
  ## An error reading any of that refuses (default-deny).
  ##
  ## *Amended by the owner, 2026-11-06* (decision 50, third case): a file
  ## the generation adopts (``adopted``: path -> the sha256 the ledger
  ## records for it) is accepted where it is: a regular file, not a link,
  ## root-owned and closed to group and others under such directories,
  ## whose current bytes are exactly the ones adopted. An operator's edit
  ## since the adoption changes them, and the check refuses until the file
  ## is adopted again.
  var st: Stat
  # The service's own secrets live on a ramfs in PID 1's mount namespace,
  # which the switch reaches through /proc/1/root (``addon_secrets``): it
  # may itself run in a private namespace where that directory is empty. A
  # secret is a plain file there, never a link. (``hostRoot`` is that
  # prefix; a test passes a directory standing in for PID 1's root.)
  if service.len > 0 and normalisedPath(path).startsWith(CredentialRoot & "/" & service & "/") and
      not mutated("secrets-read-in-own-namespace"):
    let host = hostRoot & normalisedPath(path)
    if lstat(host.cstring, st) != 0: return "it does not exist (or cannot be read)"
    if S_ISLNK(st.st_mode) or not S_ISREG(st.st_mode): return "it is not a regular file"
    if st.st_uid != 0: return "it is not owned by root"
    if (st.st_mode.cint and 0o022) != 0: return "it is writable by its group or others"
    return ""
  if lstat(path.cstring, st) != 0: return "it does not exist (or cannot be read)"
  let np0 = normalisedPath(path)
  if np0 in adopted:
    if S_ISLNK(st.st_mode) or not S_ISREG(st.st_mode):
      return "the adopted file is not a regular file"
    if st.st_uid != 0: return "the adopted file is not owned by root"
    if (st.st_mode.cint and 0o022) != 0:
      return "the adopted file is writable by its group or others"
    let (chain, _) = ownedTraversal(path)
    if chain.len > 0: return chain
    when not mutated("adopted-files-unverified"):
      var now = ""
      try: now = sha256OfFile(path)
      except IOError, OSError: return "the adopted file cannot be read"
      if now != adopted[np0]:
        return "the adopted file has changed since it was adopted (sha256 " &
          "now " & now & ", the ledger records " & adopted[np0] & "): the " &
          "manager would hand the service bytes no generation reviewed; " &
          "review the file and adopt it again with `repro system adopt " &
          "<its address> --profile <file>`"
    return ""
  var target = path
  when mutated("environment-file-links-refused"):
    # Falsifying build: round 5's lstat, which refused the add-on's own
    # /etc files (links into the store) as "not a regular file".
    if S_ISLNK(st.st_mode): return "it is not a regular file"
  if S_ISLNK(st.st_mode) and st.st_uid != 0 and
      not mutated("environment-file-links-unchecked"):
    return "the link is not owned by root"
  # Every directory on the way, through every link (``ownedTraversal``).
  var walked = path
  when mutated("environment-file-links-unchecked"):
    # Falsifying build: a final link and the directories above it go
    # unchecked; only its target's are.
    if S_ISLNK(st.st_mode):
      try: walked = expandFilename(path)
      except OSError: return "the path cannot be resolved"
  let (chain, resolved) = ownedTraversal(walked)
  if chain.len > 0: return chain
  target = resolved
  if lstat(target.cstring, st) != 0: return "its target " & target & " cannot be read"
  if S_ISLNK(st.st_mode) or not S_ISREG(st.st_mode): return "it is not a regular file"
  if st.st_uid != 0: return "it is not owned by root"
  if (st.st_mode.cint and 0o022) != 0: return "it is writable by its group or others"
  when not mutated("environment-files-by-mode"):
    let rt = normalisedPath(target)
    if service.len > 0 and rt.startsWith(CredentialRoot & "/" & service & "/"):
      return ""
    if ownedStorePath(rt, owned): return ""
    return "it resolves to " & rt & ", which is neither in a store object " &
      "this generation owns nor under the service's own secrets directory" &
      (if service.len > 0: " (" & CredentialRoot & "/" & service & "/)" else: "") &
      "; the manager reads it as root and hands its contents to the service"
  ""

proc managerLimits*(): Table[string, string] =
  ## The service manager's ``DefaultLimit*`` (``systemctl show`` of the
  ## manager itself).
  let r = runSystemctl(["show", "--no-pager"])
  if r.exitCode != 0:
    raise newException(OSError, "systemctl show (the manager): " & r.output.strip())
  for k, v in parseShow(r.output):
    if k.startsWith("DefaultLimit"): result[k] = v

const WritablePlaceKeys = "ReadWritePaths,BindPaths,TemporaryFileSystem," &
  "StateDirectory,RuntimeDirectory,CacheDirectory,LogsDirectory," &
  "ConfigurationDirectory"
  ## The settings that make a writable place (``writablePlaces``).

proc refusedKeyOf*(msg: string): string =
  ## The setting a parse-time refusal is about: the key of its leading
  ## ``[Section] Key=value`` or ``Key=value`` (optionally after a path and
  ## "by the floor's rules: ", and after "a drop-in's "), "" when none.
  var m = msg
  let marker = "by the floor's rules: "
  let i = m.find(marker)
  if i >= 0: m = m[i + marker.len .. ^1]
  if m.startsWith("a drop-in's "): m = m["a drop-in's ".len .. ^1]
  if m.startsWith("["):
    let j = m.find("] ")
    if j > 0: m = m[j + 2 .. ^1]
  let eq = m.find('=')
  if eq <= 0: return ""
  let k = m[0 ..< eq]
  if k.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9'}): k else: ""

const
  ActivatorDefaults* = [
    ("Mark", @["-1"]), ("Transparent", @["no"]), ("BindToDevice", @[""]),
    ("FreeBind", @["no"]), ("PassSecurity", @["no"]), ("ReusePort", @["no"]),
    ("ReceiveBuffer", @["0"]), ("SendBuffer", @["0"]), ("TCPCongestion", @[""]),
    ("SmackLabel", @[""]), ("SmackLabelIPIn", @[""]), ("SmackLabelIPOut", @[""]),
    ("SELinuxContextFromNet", @["", "no"]), ("Symlinks", @[""]),
    ("Writable", @["no"]), ("PipeSize", @["0"]),
    ("MessageQueueMaxMessages", @["0"]), ("MessageQueueMessageSize", @["0"]),
    ("PassFileDescriptorsToExec", @["", "no"]), ("WakeSystem", @["", "no"]),
    ("MakeDirectory", @["", "no"]), ("AllowIsolate", @["", "no"]),
    ("OnFailureJobMode", @["", "replace", "fail"]),
    ("OnSuccessJobMode", @["", "replace", "fail"])]
    ## The reported value each refused option of an activator must have:
    ## its default, as ``systemctl show --all`` prints it on systemd 252,
    ## 255, 257 and 259 for a unit that does not set it
    ## (``tests/fixtures/systemd_properties/show-all-{socket,timer,path}-*``;
    ## A9 review round 7, findings 3 and 5). The socket options that need a
    ## capability (``Mark=``, ``Transparent=``, ``BindToDevice=``, the forced
    ## buffers, ``TCPCongestion=``), that act on paths (``Symlinks=``,
    ## ``MakeDirectory=``), that wake the host (``WakeSystem=``), and the job
    ## modes and isolation (finding 4).

const ListenerKeys* = "Listen,ListenStream,ListenDatagram,ListenSequentialPacket," &
  "ListenFIFO,ListenSpecial,ListenNetlink,ListenMessageQueue,ListenUSBFunction"
  ## The key a listener refusal names: systemd reports every listener as
  ## ``Listen=``, and a unit file writes it under one of these
  ## (systemd.socket(5)), so the parse-time rules' rerun over the file does
  ## not report the listener the dedicated rule already refused.

proc isAddonHold*(path, content: string): bool =
  ## ``path`` is one of the add-on's own holds, which the rules about
  ## loaded files do not judge: the switch's start hold, or a revert's
  ## persistent hold (§13 decision 133) holding exactly ``RevertHoldText``.
  ## A file of that name with other content is judged like any drop-in,
  ## and so is a start hold that is not exactly ``StartHoldText`` (or the
  ## boot-hold unit's ``MinimalStartHoldText``) in a
  ## regular file under the runtime unit directory: the hold the switch
  ## writes on an activator (§13 decisions 151 and 155) is exempt, a file
  ## planted under its name is not.
  if path.endsWith("/" & StartHoldName):
    when mutated("start-hold-any-content"):
      # Falsifying build: a start hold exempted by its name alone.
      return true
    else:
      # The boot-hold unit's minimal hold is the add-on's too (A9 review
      # round 20): the boot puts it where the switch's start hold was, and
      # the replay's or the revert's check that follows must not judge it
      # as a planted drop-in.
      return path.startsWith(RuntimeHoldDir & "/") and not symlinkExists(path) and
        (content == StartHoldText or
         (content == MinimalStartHoldText and not mutated("boot-hold-minimal-hold-judged")))
  when mutated("revert-hold-any-content"):
    # Falsifying build: a revert hold exempted by its name alone.
    path.endsWith("/" & RevertHoldName)
  else:
    path.endsWith("/" & RevertHoldName) and content == RevertHoldText

proc writablePlacesOf*(show: ShowProps): seq[string] =
  ## The places the unit can write, as systemd reports its settings
  ## (``floorWritablePlaces`` over ``ReadWritePaths=``, writable binds,
  ## tmpfs and every ``*Directory=``), for spec
  ## §10.1 round 12, "A listener below a place its service can write".
  var ds: seq[tuple[key, value: string]]
  for k in ["ReadWritePaths", "BindPaths", "TemporaryFileSystem", "StateDirectory",
            "RuntimeDirectory", "CacheDirectory", "LogsDirectory",
            "ConfigurationDirectory"]:
    let v = show.getOrDefault(k)
    if v.len > 0: ds.add((key: k, value: v))
  floorWritablePlaces(ds)

proc bootHoldCycleOf*(unit: string; show: ShowProps;
                      orderedBeforeOf: proc (u: string): seq[string] = nil): string =
  ## §13 decision 172, the effective half, for any unit of the generation
  ## (the owner's decision of 2026-11-16 on A9 review round 18, M2): a unit
  ## systemd orders after ``sysinit.target`` -- ``After=`` naming it,
  ## ``basic.target`` or the boot-hold unit, as default dependencies or an
  ## explicit line put there -- that is ordered, by any chain of
  ## ``Before=`` systemd reports (its own, then every other unit's,
  ## implicit ones included), before a unit that runs before
  ## ``sysinit.target``: an ordering cycle through the boot-hold unit or
  ## ``sysinit.target``. The refusal's text, or "".
  when mutated("boot-hold-cycle-effective-unchecked"):
    return ""
  let reportedAfter = words(show.getOrDefault("After"))
  if "sysinit.target" notin reportedAfter and "basic.target" notin reportedAfter and
      BootHoldUnitName notin reportedAfter:
    return ""
  let route = earlyOrderingRoute(unit,
    proc (u: string): seq[string] =
      if u == unit: words(show.getOrDefault("Before"))
      elif orderedBeforeOf != nil: orderedBeforeOf(u)
      else: @[])
  if route.len > 0: earlyOrderingReason(route) else: ""

proc activatorProblems*(unit: string; show: ShowProps; lines: ShowLines;
                        fragment: string; ownDropIns: openArray[string];
                        loaded: openArray[tuple[path, content: string]] = [];
                        startsOf: proc (u: string): seq[string] = nil;
                        ownUnits = initHashSet[string]();
                        conflictsOf: proc (unit: string): seq[string] = nil;
                        listenerProvenance: proc (path: string): string = nil;
                        serviceWritable: seq[string] = @[];
                        orderedBeforeOf: proc (u: string): seq[string] = nil):
                        seq[string] =
  ## A socket, timer or path unit that triggers a floored service, as
  ## systemd reads it (A9 review rounds 5 and 7): loaded from the add-on's
  ## file with only its drop-ins; no command line; each listener a stream,
  ## datagram or sequential-packet socket at an address the floor allows
  ## (``listenerRefusal``); each refused option at its default
  ## (``ActivatorDefaults``); ``Priority=`` 0-6; socket accounts not root; no
  ## system-state unit reached by any route; and the parse-time rules
  ## (``activatorRefusal``) applied again to the files it loaded. The other
  ## properties a socket reports are its execution context, used only by
  ## its command lines, which are refused here and in its files.
  var keysRefused = initHashSet[string]()
  template problem2(code, key, s: string) =
    result.add(unit & ": " & s & " [rule:" & code & (if key.len > 0: " key:" & key else: "") & "]")
    for k in key.split(','): keysRefused.incl(k)
  # §13 decision 78: the service the activator starts names its listeners,
  # and the activator is never named after a base tree.
  let service = words(show.getOrDefault("Triggers")).filterIt(not it.endsWith(".socket"))
  let serviceName = if service.len > 0: service[0] else: ""
  block:
    let bn = baseTreeActivatorRefusal(unit)
    if bn.len > 0: problem2("unit-name", "Id", bn)
  # §13 decision 163: ordered after sysinit.target as systemd reports it
  # (its After= carries the default dependencies' sysinit.target), and
  # never before a unit the boot-hold unit runs before.
  when not mutated("activator-boot-order-effective-unchecked"):
    block:
      let why = activatorBootOrderRefusal(unit, defaultDeps = false,
        words(show.getOrDefault("After")), words(show.getOrDefault("Before")))
      if why.len > 0: problem2("boot-order", "After,Before,DefaultDependencies", why)
  # §13 decision 172: and never, by any chain of Before= systemd reports
  # (its own, then every other unit's, implicit ones included), before a
  # unit that runs before sysinit.target -- the boot-hold unit and what it
  # follows among them: an ordering cycle through the boot-hold unit.
  block:
    let why = bootHoldCycleOf(unit, show, orderedBeforeOf)
    if why.len > 0: problem2("boot-hold-cycle", "Before", why)
  if show.getOrDefault("FragmentPath") != fragment:
    problem2("provenance", "FragmentPath", "FragmentPath=" & show.getOrDefault("FragmentPath") &
            ", not a unit file the add-on wrote (" & fragment & ")")
  for d in words(show.getOrDefault("DropInPaths")):
    if d notin ownDropIns:
      problem2("foreign-drop-in", "DropInPaths", "the drop-in " & d & " is not one the add-on installed")
  for k, v in show:
    if k.startsWith("Exec") and not k.startsWith("ExecMain") and v.len > 0:
      problem2("commands", k, k & " runs a command as root")
  for l in lines.getOrDefault("Listen"):
    let open = l.rfind('(')
    let kind = if open >= 0: l[open + 1 .. ^1].strip(chars = {')', ' '}) else: ""
    if kind notin ["Stream", "Datagram", "SequentialPacket"]:
      problem2("listener", ListenerKeys, "listener " & l & " is opened as root and handed to the service")
      continue
    when not mutated("activator-show-unjudged"):
      let address = (if open >= 0: l[0 ..< open] else: l).strip()
      let why = listenerRefusal(unit, address, serviceName, serviceWritable)
      if why.len > 0:
        problem2("listener", ListenerKeys, "listener " & l & ": " & why)
      elif address.startsWith("/") and listenerProvenance != nil:
        # §13 decision 78: a unix listener the manager would bind at a path
        # that already exists and was not created for this activator (it
        # unlinks an existing socket and binds its own).
        when not mutated("existing-listeners-allowed"):
          let ex = listenerProvenance(normalisedPath(address))
          if ex.len > 0:
            problem2("existing-listener", ListenerKeys, "listener " & l & ": " & ex &
                     "; it exists and was not created for this unit (§13 decision 78)")
  when not mutated("activator-show-unjudged"):
    for (k, allowed) in ActivatorDefaults:
      if k in show and show[k] notin allowed:
        problem2("socket-option", k, k & "=" & show[k] & " is refused on a unit that activates " &
                "a floored service (only " & allowed.join(" or ") & ")")
    if "Priority" in show:
      let n = (try: parseInt(show["Priority"]) except ValueError: 99)
      if n != -1 and n notin 0 .. 6:
        problem2("socket-option", "Priority", "Priority=" & show["Priority"] & " needs CAP_NET_ADMIN (0-6 only)")
    for k in ["SocketUser", "SocketGroup"]:
      if show.getOrDefault(k) in ["root", "0"]:
        problem2("socket-option", k, k & "=" & show[k] & " (the floor allows only a non-root account)")
    let deps = depsFrom(unit, show, startsOf, ownUnits, triggers = true)
    let route = systemStateRoute([unit], deps)
    if route.len > 0:
      problem2("system-state", StartingDependencyKeys.join(","), "starts " & route[^1] & " (" & route.join(" -> ") &
              "), which changes the whole system's state")
    # The units the activator reaches are held to decision 55 as the
    # floored service's are: the same walk, the same check (A9 review round
    # 10, finding 3).
    when not mutated("activator-reach-unchecked"):
      for (u, t) in reachedConflicts(unit, deps, ownUnits, conflictsOf):
        problem2("conflicts", "Conflicts", u & " (reached from " & unit &
                 "): Conflicts=" & t & " names a unit the generation " &
                 "does not install")
    for (path, content) in loaded:
      let why = activatorRefusal(unit, content, dropIn = path != fragment,
                                 half = fhEffective)
      if why.len > 0:
        let k = refusedKeyOf(why)
        when mutated("rerun-not-suppressed"):
          problem2("parse-rule", k, path & ", by the floor's rules: " & why)
        else:
          if k.len == 0 or k notin keysRefused:
            problem2("parse-rule", k, path & ", by the floor's rules: " & why)
      let c = conflictsRefusal(unit, content,
        proc (u: string): bool = ownUnitOf(u, ownUnits), half = fhEffective)
      if c.len > 0: problem2("conflicts", "Conflicts", path & ", by the floor's rules: " & c)
  result.add(conflictsProblems(unit, show, ownUnits))

type
  EffectiveInput* = object
    ## What the check compares: the unit as systemd reports it, and what
    ## the generation installed for it.
    unit*: string             ## the unit (an instance, for a template)
    rendered*: string         ## the unit file the generation wrote
    version*: string          ## the floor version it was rendered under
    exceptions*: seq[string]  ## its ``floorExceptions``
    show*: ShowProps          ## ``systemctl show``, last line per key
    lines*: ShowLines         ## ``systemctl show``, every line per key
    fragment*: string         ## the unit file systemd must load it from
    ownDropIns*: seq[tuple[path, content: string]]
      ## the drop-ins the generation installed for it (and the start
      ## hold), with their bytes
    loaded*: seq[tuple[path, content: string]]
      ## the files systemd says it loaded (``FragmentPath``,
      ## ``DropInPaths``), with their bytes as read now
    denied*: HashSet[string]  ## the calls the floor's deny line names
    uidOf*: proc (name: string): int
    groupsOf*: proc (name: string): seq[string]
    inspectFile*: proc (path: string): string
      ## why the manager may not read ``path`` as root for the service (an
      ## ``EnvironmentFile=``), "" when it may (``environmentFileProblem``)
    gidOf*: proc (group: string): int
      ## a group's gid, -1 when unknown (``systemGid``)
    userOfUid*: proc (uid: int): string
      ## a uid's account name, "" when none (``systemUserOfUid``)
    dynamicUserOf*: proc (uid: int): string
      ## the name systemd's record of the allocated dynamic user ``uid``
      ## holds, "" when none (``systemDynamicUserOf``)
    createdGroups*: seq[string]
      ## the groups the add-on created for the profile
      ## (``addon_apply.addonCreatedGroups``): the only groups the host has
      ## that a ``DynamicUser=yes`` unit may hold
    reservedNames*: seq[string]
      ## the add-on's own units' dynamic users, which no unit of the
      ## profile may take, as its user or a group
    heldUids*, heldGids*: seq[int]
      ## the dynamic ids the profile's units, and the instances of its
      ## templates, hold (``addon_apply.profileDynamicIds``): theirs to
      ## share, not existing accounts or groups
    otherWritable*: seq[string]
      ## the writable places of every other floored unit of the generation
    ownUnits*: HashSet[string]
      ## the units the generation installs (``Sockets=`` may name only these)
    partialShow*: bool
      ## ``show`` is a hand-written excerpt (unit tests), not ``systemctl
      ## show --all``: ``RequiredProps`` are not all expected. The floor's
      ## own settings must be there either way.
    limitCeilings*: Table[string, string]
      ## the manager's ``DefaultLimit<X>`` per ``Limit<X>`` (``managerLimits``)
    storeObjects*: seq[string]
      ## the store objects the generation owns and has a recorded digest
      ## for (§13 decisions 46 and 48); when empty, the unit's own closure
      ## (``referencedStoreObjects`` of its rendering)
    ownFiles*: seq[string]
      ## the ``fs.systemFile`` paths the generation installs (as links into
      ## its store)
    adoptedFiles*: Table[string, string]
      ## the ``fs.systemFile`` paths the generation adopts (``collision =
      ## adopt``), each with the sha256 its ledger records
    createdDirs*: Table[string, CreatedDir]
      ## the directories the add-on recorded as created for a unit by its
      ## own start, with their identity (``floor-created-dirs``, §13
      ## decisions 57, 67 and 68)
    ledgerDirs*: HashSet[string]
      ## the directories the ledger records as the add-on's (``lcDir``):
      ## created for the profile, so for its unit (§13 decision 67)
    pathIdentity*: proc (path: string): PathIdentity
      ## a path's identity now (``identityOfPath``; a test stands in for it)
    systemdView*: proc (path, unit: string; show: ShowProps): SystemdView
      ## systemd's own state of a directory of the unit (§13 decision 71);
      ## ``nil``: none is consulted, so a changed identity is refused
    runningInstances*: proc (tmpl: string): seq[string]
      ## the instances of the template ``tmpl`` (``a@.service``) systemd
      ## reports running; a template's remade directory is judged against
      ## the instance that ran (A9 review round 12, finding 4); ``nil``:
      ## only the instance the record names
    templateInstances*: seq[string]
      ## for an instance of a template, or its observation instance: the
      ## instances of that template the generation names
      ## (``floorInstancesOf``). A template's remade directory is judged
      ## against the same instances whichever name is checked (§13
      ## decision 71; issue 2026-11-13, floor template observation
      ## instance); empty: none beyond the recorded and running ones
    templateRefused*: ref HashSet[string]
      ## shared by every name of one template within one effective check:
      ## the directories an earlier name refused (rule existing-tree). One
      ## in it is not accepted as made again for a later name, and
      ## ``commitRecreatedProblems`` writes none an earlier name accepted, so the
      ## names reach one verdict and a refused check does not rewrite the
      ## record it refused (§13 decision 71; same issue); ``nil``: each
      ## name is judged alone
    onRecreated*: proc (path, unit: string; v: SystemdView): bool
      ## told of each directory decision 71 would accept: it records the
      ## directory again under its new identity and writes the audit
      ## record, and says whether both were written. An acceptance that
      ## cannot be logged is not made (A9 review round 11, finding 6);
      ## ``nil`` accepts nothing
    conflictsOf*: proc (unit: string): seq[string]
      ## what another unit's ``Conflicts=`` names, as systemd reports it
    startsOf*: proc (unit: string): seq[string]
      ## what another unit starts, as systemd reports it (``nil``: only the
      ## unit's own dependencies are followed)
    orderedBeforeOf*: proc (unit: string): seq[string]
      ## the units another unit is ordered before (its ``Before=``), as
      ## systemd reports it (``nil``: only the unit's own ``Before=`` is
      ## followed)
    inspectPath*: proc (path: string; uid: int; dynamic: bool): string
      ## why the manager may not create ``path`` for the unit, as it is on
      ## the host now (``managerPathProblem``)

proc expectedCommands*(files: openArray[string]; key: string): seq[string] =
  ## The executables ``key`` runs when systemd reads ``files`` in order (a
  ## unit file, then its drop-ins): each assignment adds its commands, an
  ## empty one resets the list (systemd.service(5)).
  for content in files:
    for d in sectionDirectives(content, ["Service"]):
      if d.key != key: continue
      if d.value.strip().len == 0:
        result.setLen(0)
        continue
      for c in commands(d.value): result.add(c.path)

proc effectiveDepsOf*(e: EffectiveInput): proc (u: string): seq[string] =
  ## ``depsFrom`` for the checked unit.
  depsFrom(e.unit, e.show, e.startsOf, e.ownUnits)

proc effectiveReach*(e: EffectiveInput): seq[string] =
  ## Every unit the checked unit reaches, by the floor's one reach
  ## (``walkReach``, the routine the parse-time half uses too; A9 review
  ## round 9, finding 2).
  reachedUnits([e.unit], effectiveDepsOf(e)).units

proc effectiveFloorProblems*(e: EffectiveInput): seq[string] =
  ## Where ``unit``'s effective configuration (``show``) does not hold the
  ## floor it was rendered under (``rendered``, ``version``, minus
  ## ``exceptions``): one line each, empty when it holds. ``ownDropIns``
  ## are the drop-ins the add-on installed for it, ``denied`` the calls the
  ## floor's deny line names (expanded, add-backs removed), ``uidOf`` an
  ## account's uid (-1 when unknown), ``groupsOf`` the names of every group
  ## a static account is in (its primary group first; ``systemGroups``).
  let (unit, rendered, version, show) = (e.unit, e.rendered, e.version, e.show)
  let exceptions = e.exceptions
  let denied = e.denied
  let fb = floorBlock(rendered)
  # Only what the generation owns with a recorded digest (§13 decisions 48
  # and 50; A9 review round 8, finding 3): never the unit's own references,
  # which would vouch for themselves. On a host realised before custody
  # nothing has a digest yet, and a store-sourced EnvironmentFile= or bind
  # is refused, naming the remedy (``NoDigestRemedy``).
  let owned = when mutated("owned-objects-fall-back"):
                (if e.storeObjects.len > 0: e.storeObjects
                 else: referencedStoreObjects(rendered))
              else: e.storeObjects
  let remedy = if owned.len == 0: NoDigestRemedy else: ""
  let ex = exceptionKeys(exceptions)
  let v = versionNumber(version)
  var ownDropIns: seq[string]
  for d in e.ownDropIns: ownDropIns.add(d.path)
  # Every refusal carries the rule that made it and the setting it judges
  # (A9 review round 8's gate, round 9 finding 3): ``[rule:<code> key:<Key>]``.
  var keysRefused = initHashSet[string]()
  template problem2(code, key, s: string) =
    result.add(unit & ": " & s & " [rule:" & code &
               (if key.len > 0: " key:" & key else: "") & "]")
    for k in key.split(','): keysRefused.incl(k)
  template problem(s: string) = problem2("other", "", s)
  # A parse-time rule run again over the loaded files (round 7, finding 5)
  # reports a setting only when no rule of this half already refused that
  # setting: the effective half's own rule is the authority, and the rerun
  # stays the backstop for what systemd's report hides (quoting, the
  # settings it does not print).
  template rerun(code, msg: string) =
    let k = refusedKeyOf(msg)
    when mutated("rerun-not-suppressed"):
      problem2(code, k, msg)
    else:
      if k.len == 0 or k notin keysRefused:
        problem2(code, k, msg)
  if show.getOrDefault("LoadState") != "loaded":
    problem2("load-state", "LoadState", "LoadState=" & show.getOrDefault("LoadState") & ", not loaded")
  # §13 decisions 57 and 70: a floored unit is never named after a base
  # tree, whatever directories it declares.
  block:
    let bn = baseTreeUnitRefusal(unit)
    if bn.len > 0: problem2("unit-name", "Id", bn)
  for k in ScalarFloorKeys:
    if k in fb:
      let want = fb[k][^1]
      if show.getOrDefault(k) != want:
        problem2("floor-setting", k, k & "=" & show.getOrDefault(k) & ", the floor's is " & want)
  for k in ["CapabilityBoundingSet", "AmbientCapabilities"]:
    if k in fb:
      var want, got: HashSet[string]
      for t in words(fb[k][^1]): want.incl(t.toLowerAscii())
      for t in words(show.getOrDefault(k)): got.incl(t.toLowerAscii())
      if want != got:
        problem2("floor-setting", k, k & "=" & show.getOrDefault(k) & ", the floor's is " &
                fb[k][^1])
  if "RestrictAddressFamilies" in fb:
    var want, got: HashSet[string]
    for t in words(fb["RestrictAddressFamilies"][^1]): want.incl(t)
    for t in words(show.getOrDefault("RestrictAddressFamilies")): got.incl(t)
    if want != got:
      problem2("address-families", "RestrictAddressFamilies", "RestrictAddressFamilies=" &
        show.getOrDefault("RestrictAddressFamilies") & ", the floor's is " &
        fb["RestrictAddressFamilies"][^1])
  if "DynamicUser" in fb and show.getOrDefault("DynamicUser") != "yes":
    problem2("account", "User,Group,DynamicUser,SupplementaryGroups", "DynamicUser=" & show.getOrDefault("DynamicUser") &
            ", the floor's is yes")
  let noExec = pathSet(show.getOrDefault("NoExecPaths"))
  if "NoExecPaths" in fb:
    for line in fb["NoExecPaths"]:
      for p in pathSet(line):
        if p notin noExec:
          problem2("exec-confinement", "NoExecPaths", "NoExecPaths= lacks " & p & ", which the floor names")
  let execPaths = pathSet(show.getOrDefault("ExecPaths"))
  if "ExecPaths" in fb:
    var want: HashSet[string]
    for line in fb["ExecPaths"]:
      for p in pathSet(line): want.incl(p)
    if want != execPaths:
      problem2("exec-confinement", "ExecPaths", "ExecPaths=" & show.getOrDefault("ExecPaths") &
              ", the floor's is " & fb["ExecPaths"].join(" "))
  elif "NoExecPaths" in fb and execPaths.len > 0:
    problem2("exec-confinement", "ExecPaths", "ExecPaths=" & show.getOrDefault("ExecPaths") &
            ", the floor renders none")
  if "ReadOnlyPaths" in fb:
    let ro = pathSet(show.getOrDefault("ReadOnlyPaths"))
    for line in fb["ReadOnlyPaths"]:
      for p in pathSet(line):
        if p notin ro: problem2("proc-read-only", "ReadOnlyPaths", "ReadOnlyPaths= lacks " & p)
  if "SystemCallFilter" in fb:
    let f = show.getOrDefault("SystemCallFilter")
    if f.startsWith("~"):
      problem2("syscall-filter", "SystemCallFilter", "SystemCallFilter is a deny list, the floor's an allow list")
    else:
      var bad: seq[string]
      for t in words(f):
        if t in denied: bad.add(t)
      if bad.len > 0:
        bad.sort()
        problem2("syscall-filter", "SystemCallFilter", "SystemCallFilter allows " & bad.join(" ") &
                ", which the floor denies")
  # Provenance (A9 review round 4, finding 3): the unit is loaded from the
  # file the generation wrote, with exactly the drop-ins it installed --
  # a vendor drop-in under /usr/lib/systemd, a type-wide service.d/ or a
  # prefix drop-in included -- so everything systemd reports below comes
  # from bytes the generation wrote.
  when not mutated("dropins-from-the-distribution-trusted"):
    for d in words(show.getOrDefault("DropInPaths")):
      if d notin ownDropIns:
        problem2("foreign-drop-in", "DropInPaths", "the drop-in " & d & " is not one the add-on installed")
  else:
    for d in words(show.getOrDefault("DropInPaths")):
      if d notin ownDropIns and not d.startsWith("/usr/lib/systemd/") and
          not d.startsWith("/lib/systemd/"):
        problem2("foreign-drop-in", "DropInPaths", "the drop-in " & d & " is not one the add-on installed")
  if e.fragment.len > 0 and show.getOrDefault("FragmentPath") != e.fragment:
    problem2("provenance", "FragmentPath", "FragmentPath=" & show.getOrDefault("FragmentPath") &
            ", not the unit file the add-on wrote (" & e.fragment & ")")
  if show.getOrDefault("SourcePath").len > 0:
    problem2("provenance", "SourcePath", "SourcePath=" & show.getOrDefault("SourcePath") &
            ": generated from another file")
  if v >= 2:
    # Root is refused whatever the unit's exceptions (A9 review round 4,
    # finding 4: a User= or DynamicUser= exception lifts the account's
    # spelling rules, never uid 0), and so is every privileged group the
    # service runs with (round 4, finding 1; by gid, round 5, finding 4).
    #
    # The account is the one systemd will use (A9 review round 6, finding
    # 1), resolved by the shared resolver (``service_account``) over the
    # live host's account databases: specifiers expanded, a static account
    # of the configured name winning over DynamicUser=yes for the user and
    # the group, a second name for uid 0 being root, and the user's
    # /etc/group memberships held. Whatever does not resolve is refused.
    try:
      for p in accountProblems(show.getOrDefault("User"),
          show.getOrDefault("Group"), show.getOrDefault("SupplementaryGroups"),
          show.getOrDefault("DynamicUser"), unit,
          (if e.uidOf != nil: e.uidOf else: systemUid),
          (if e.groupsOf != nil: e.groupsOf else: systemGroups),
          (if e.gidOf != nil: e.gidOf else: systemGid),
          (if e.userOfUid != nil: e.userOfUid else: systemUserOfUid),
          (if e.dynamicUserOf != nil: e.dynamicUserOf else: systemDynamicUserOf),
          showId(show, "UID"), showId(show, "GID"), e.createdGroups,
          e.reservedNames, e.heldUids, e.heldGids):
        problem2("account", "User,Group,DynamicUser,SupplementaryGroups", p)
    except AccountLookupFailed as x:
      problem2("account", "User,Group,DynamicUser,SupplementaryGroups", "the account databases cannot be read (" & x.msg & "); refused")
    if "RootDirectory" notin ex:
      for k in ["RootDirectory", "RootImage"]:
        if show.getOrDefault(k).len > 0:
          problem2("root-image", k, k & "=" & show.getOrDefault(k))
  if v >= 4:
    if show.getOrDefault("PAMName").len > 0:
      problem2("pam", "PAMName", "PAMName=" & show.getOrDefault("PAMName"))
    for k in ["MountImages", "ExtensionImages", "ExtensionDirectories"]:
      if k notin ex and show.getOrDefault(k).len > 0:
        problem2("images", k, k & "=" & show.getOrDefault(k))
    if ExecConfinementException notin ex:
      for w in writablePlaces(show):
        let p = normalisedPath(w)
        for kt in KernelTrees:
          if p == kt or p.startsWith(kt & "/") or kt.startsWith(p & "/"):
            problem2("writable-place", WritablePlaceKeys, "the writable place " & p & " is in or over " & kt)
        if p notin noExec:
          problem2("writable-place", WritablePlaceKeys, "the writable place " & p & " is not in NoExecPaths=")
        for x in execPaths:
          if p == x or p.startsWith(x & "/") or x.startsWith(p & "/"):
            problem2("writable-place", WritablePlaceKeys, "the writable place " & p & " overlaps ExecPaths= " & x)

  # Default-deny over everything systemd reports (A9 review round 4,
  # finding 3): each property is compared with the floor, is a command
  # compared with the generation's own rendering, or is reviewed as inert.
  when not mutated("properties-not-default-denied"):
    for k, val in show:
      if k in FileJudgedProps:
        # Judged from the loaded files because systemd prints it as
        # [unprintable] or not at all; a systemd that prints a value has not
        # been reviewed (round 7: a printed Sockets= was accepted unjudged).
        if val in ["", "[unprintable]"] or mutated("printed-file-settings-trusted"):
          continue
        problem2("file-judged-printed", k, "the property " & k & "=" & val & " is one the floor reads " &
                "from the loaded files; this systemd prints it, which is " &
                "not reviewed; refused")
        continue
      if k in ComparedProps or k in LimitProps or
          isExecProp(k) or isInertProp(k): continue
      problem2("default-deny", k, "the property " & k & "=" & val & " is neither compared " &
              "with the floor nor reviewed as inert; refused")
    # The commands, from the Ex forms (which carry the flags).
    var files = @[rendered]
    for d in e.ownDropIns: files.add(d.content)
    var execRoots: seq[string]
    for line in fb.getOrDefault("ExecPaths"):
      for q in pathSet(line): execRoots.add(q)
    for k in ExecProps:
      let got = execEntries(e.lines, k)
      let want = expectedCommands(files, k)
      if got.len != want.len:
        problem2("commands", k, k & " runs " & $got.len & " command(s), the generation's " &
                "rendering " & $want.len)
      for i, c in got:
        for f in c.flags:
          if f notin AllowedExecFlags:
            problem2("commands", k, k & " " & c.path & " carries the flag " & f &
                    " (it runs outside the user or the sandbox)")
        if i < want.len and want[i].startsWith("/") and
            normalisedPath(want[i]) != normalisedPath(c.path):
          problem2("commands", k, k & " runs " & c.path & ", the rendering " & want[i])
        if "NoExecPaths" in fb and ExecConfinementException notin ex:
          let cp = normalisedPath(c.path)
          var inside = false
          for r in execRoots:
            if cp == r or cp.startsWith(r & "/"): inside = true
          if not inside:
            problem2("commands", k, k & " runs " & c.path & ", outside ExecPaths=")
    # The files systemd opens for the service, as root, before the sandbox.
    if show.getOrDefault("OpenFile").len > 0:
      problem2("open-as-root", "OpenFile", "OpenFile=" & show["OpenFile"] & " opens a file as root")
    let sin = show.getOrDefault("StandardInput")
    if sin.len > 0 and sin notin AllowedStdin:
      problem2("open-as-root", "StandardInput", "StandardInput=" & sin & " opens a file or terminal")
    for k in ["StandardOutput", "StandardError"]:
      let so = show.getOrDefault(k)
      if so.len > 0 and so notin AllowedStdout:
        problem2("open-as-root", k, k & "=" & so & " opens a file or terminal")
    if show.getOrDefault("TTYPath").len > 0:
      problem2("open-as-root", "TTYPath", "TTYPath=" & show["TTYPath"])
    if show.getOrDefault("SecureBits") notin ["", "0"]:
      problem2("secure-bits", "SecureBits", "SecureBits=" & show["SecureBits"])
    if show.getOrDefault("KeyringMode") notin ["", "private"]:
      problem2("keyring", "KeyringMode", "KeyringMode=" & show["KeyringMode"] & ", not private")
    for k in ["Personality", "JoinsNamespaceOf", "NetworkNamespacePath",
              "IPCNamespacePath", "BPFProgram", "USBFunctionDescriptors",
              "USBFunctionStrings", "ExecSearchPath", "RootHash",
              "RootHashSignature", "RootVerity", "RootHashPath",
              "RootHashSignaturePath",
              "UserNamespacePath", "SELinuxContext",
              "AccessSELinuxContext", "AppArmorProfile", "SmackProcessLabel",
              "BPFDelegateCommands", "BPFDelegateMaps", "BPFDelegatePrograms",
              "BPFDelegateAttachments"]:
      if show.getOrDefault(k).len > 0:
        problem2("must-be-no", k, k & "=" & show[k])
    for k in ["RootDirectoryStartOnly", "Delegate", "CoredumpReceive",
              "RootEphemeral", "Transient"]:
      if show.getOrDefault(k) notin ["", "no"]:
        problem2("must-be-no", k, k & "=" & show[k])
    if show.getOrDefault("MountFlags") notin ["", "0"]:
      problem2("mount-flags", "MountFlags", "MountFlags=" & show["MountFlags"] & " (mount propagation)")
    # A ``*Directory=`` entry is shown again with its symlinks
    # (``name:link``, systemd 254+): each link stays inside the directory
    # root, under a name without ``/`` or ``..``.
    for (k, _) in DirectoryRoots:
      for t in words(show.getOrDefault(k & "Symlink")):
        let c = t.find(':')
        let link = if c >= 0: t[c + 1 .. ^1] else: ""
        if link.len > 0 and (link.startsWith("/") or hasDotDot(link)):
          problem2("directories", k, k & "Symlink=" & t & ": a link outside the directory root")
        elif link.len > 0 and '/' in link and not mutated("manager-paths-unchecked"):
          # Round 7, finding 2: a link of more than one name is created by
          # the manager, as root, inside a tree other software reads.
          problem2("directories", k, k & "Symlink=" & t & ": a directory's link is one name")
    # The paths the manager creates for the unit, as root (A9 review round
    # 7, finding 2): none in the add-on's own trees -- where its start hold
    # and its decisions live -- and none that already exists and belongs to
    # someone else, which the manager would hand over to the service.
    when not mutated("manager-paths-unchecked"):
      var created: seq[tuple[key, path: string]]
      for (k, root) in DirectoryRoots:
        for t in words(show.getOrDefault(k)):
          created.add((k, normalisedPath(root & "/" & t.split(':')[0])))
        for t in words(show.getOrDefault(k & "Symlink")):
          let c = t.find(':')
          if c >= 0 and t[c + 1 .. ^1].len > 0 and not t[c + 1 .. ^1].startsWith("/"):
            created.add((k & "Symlink", normalisedPath(root & "/" & t[c + 1 .. ^1])))
      let dynamic = show.getOrDefault("DynamicUser") == "yes"
      let user = show.getOrDefault("User")
      var uid = -1
      if user.len > 0 and e.uidOf != nil:
        try: uid = e.uidOf(user)
        except AccountLookupFailed: uid = -1   # refused by accountProblems
      # One rule per value: one the shape rule refuses is not judged again
      # by whether it exists.
      var shapeRefused = initHashSet[string]()
      for (k, root) in DirectoryRoots:
        for t in words(show.getOrDefault(k)) & words(show.getOrDefault(k & "Symlink")):
          let why = managerDirectoryRefusal(unit, k, t)
          if why.len > 0:
            problem2("directories", k, why)
            shapeRefused.incl(normalisedPath(root & "/" & t.split(':')[0].split('/')[0]))
      # §13 decisions 57, 67 and 68, on every apply: the first component of
      # each directory, if it exists, was created for this unit -- the add-on
      # recorded it when the unit's own start made it, and it is still that
      # directory, or the ledger names it. Ownership never counts. A tree
      # another package put there is refused; one installed after this
      # check is caught at the next apply (the residual the decision names).
      when not mutated("existing-trees-allowed"):
        for fp in firstComponentPaths(show):
          if fp.path in shapeRefused or inAddOnTree(fp.path): continue
          let why = (if e.inspectPath != nil: e.inspectPath(fp.path, uid, dynamic)
                     else: managerPathProblem(fp.path, uid, dynamic))
          if why.len == 0: continue
          when not mutated("created-dirs-ignored"):
            let now = (if e.pathIdentity != nil: e.pathIdentity(fp.path)
                       else: identityOfPath(fp.path))
            if createdForUnit(fp.path, unit, now, e.createdDirs, e.ledgerDirs): continue
            # §13 decision 71: made again by systemd for the unit's current
            # invocation, outside a switch.
            if fp.path in e.createdDirs and e.systemdView != nil:
              # A template's directory is judged against the instances
              # that can have run and made it again: the one the record
              # names, every one systemd reports running, and every one
              # the generation names -- never the observation instance,
              # which never runs. The set is the same whichever name of
              # the template is checked, so every name reaches one verdict
              # (A9 review round 12, finding 4; §13 decision 71; issue
              # 2026-11-13-floor-template-observation-instance-refuses-a-
              # directory-its-instance-restart-made). Condition 1 still
              # holds the record to this template.
              let recorded = e.createdDirs[fp.path].unit
              var runUnits: seq[string]
              when mutated("observation-instance-judged-alone"):
                runUnits = @[unit]
              else:
                if flooredKey(recorded) == flooredKey(unit) and '@' in unit:
                  var cands: seq[string]
                  cands.add(recorded)
                  if e.runningInstances != nil:
                    cands.add(e.runningInstances(flooredKey(unit)))
                  when not mutated("template-instances-unjudged"):
                    # Falsifying build: the generation's instances left
                    # out, so a record naming the observation instance
                    # falls back to the name checked.
                    cands.add(e.templateInstances)
                  for i in cands:
                    if i notin runUnits and not isObservationInstance(i) and
                        flooredKey(i) == flooredKey(unit):
                      runUnits.add(i)
                if runUnits.len == 0: runUnits = @[unit]
              # Refused for an earlier name of this template in this check:
              # not accepted for a later one, even if systemd's state moved
              # between the two reads, so the check does not rewrite the
              # record of an apply it refuses (same issue).
              let refusedBefore =
                when mutated("template-refusal-forgotten"): false
                else: e.templateRefused != nil and fp.path in e.templateRefused[]
              var runUnit = ""
              var v: SystemdView
              var accepted = false
              if not refusedBefore:
                for cand in runUnits:
                  let cv = e.systemdView(fp.path, cand, show)
                  if systemdRecreated(fp.path, unit, declaredDirectories(show),
                                      e.createdDirs, dynamic, cv).len == 0:
                    runUnit = cand
                    v = cv
                    accepted = true
                    break
              if accepted:
                when mutated("unlogged-acceptance"):
                  if e.onRecreated != nil: discard e.onRecreated(fp.path, runUnit, v)
                  continue
                else:
                  if e.onRecreated != nil and e.onRecreated(fp.path, runUnit, v): continue
                  if e.templateRefused != nil: e.templateRefused[].incl(fp.path)
                  problem2("existing-tree", fp.key, fp.key & " " & fp.path &
                           ": systemd made it again for the unit, but the " &
                           "acceptance could not be recorded and logged (§13 " &
                           "decision 71); it stays refused")
                  continue
          if e.templateRefused != nil: e.templateRefused[].incl(fp.path)
          problem2("existing-tree", fp.key, fp.key & " " & fp.path & ": " & why &
                   "; it exists and was not created for this unit (§13 decision 57)")
      for (k, p) in created:
        if inAddOnTree(p):
          problem2("directories", k, k & " creates " & p & ", in the add-on's own tree")
          continue
        # (Whether it exists, and whose it is, is decision 57's check of
        # the first component below: a path inside the unit's own directory
        # is the unit's.)
    if show.getOrDefault("DeviceAllow").len > 0 and
        show.getOrDefault("PrivateDevices") != "yes":
      problem2("devices", "DeviceAllow", "DeviceAllow=" & show["DeviceAllow"] & " without PrivateDevices=yes")
    let svc = unit[0 ..< max(0, unit.rfind('.'))]
    # The settings systemd shows as [unprintable], from the files it
    # loaded (round 6, finding 4).
    when not mutated("file-only-settings-unread"):
      for (path, content) in e.loaded:
        for d in sectionDirectives(content, ["Service"]):
          case d.key
          of "LoadCredential", "LoadCredentialEncrypted":
            let c = d.value.find(':')
            let src = if c >= 0: d.value[c + 1 .. ^1].strip() else: ""
            if src.startsWith("/") and
                not normalisedPath(src).startsWith(CredentialRoot & "/" & svc & "/"):
              problem2("credentials", d.key, d.key & " reads " & src & ", outside the service's " &
                      "own credentials (" & CredentialRoot & "/" & svc & ")")
          of "Sockets":
            for t in d.value.splitWhitespace():
              if t notin e.ownUnits:
                problem2("sockets", "Sockets", "Sockets=" & t & " is not a socket unit the add-on installed")
          of "ImportCredential", "NFTSet", "RootImageOptions":
            if d.value.strip().len > 0:
              problem2("file-judged", d.key, d.key & "=" & d.value & " (in " & path & ")")
          else: discard
    # A compared property every supported systemd prints must be there
    # (round 6, finding 3): its absence is not a pass.
    when not mutated("absent-property-passes"):
      for k, _ in fb:
        if k notin show:
          problem2("absent-property", k, "the floor's " & k & " is missing from systemctl show")
      if not e.partialShow:
        for k in RequiredProps:
          if k notin show:
            problem2("absent-property", k, "the property " & k & " is missing from systemctl show")
    # A read-only bind over the executable paths replaces what may run
    # (round 6, finding 4): only a store object's own tree may be bound
    # there (the apt closure's /usr).
    when not mutated("read-only-binds-unjudged"):
      for t in words(show.getOrDefault("BindReadOnlyPaths")):
        let parts = t.strip(leading = true, trailing = false,
                            chars = {'-', '+'}).split(':')
        if parts.len < 2: continue
        # A source in a store object the generation owns, compared by path
        # component after systemd's normalisation; a `..` is refused, since
        # systemd resolves it on the file system, not lexically (round 7,
        # finding 5).
        if hasDotDot(parts[0]):
          problem2("bind-source", "BindReadOnlyPaths", "BindReadOnlyPaths=" & t & ": a source with `..` is " &
                  "resolved by systemd at run time; refused")
          continue
        let src = normalisedPath(parts[0])
        let dst = normalisedPath(parts[1])
        when mutated("bind-sources-by-prefix"):
          if src.startsWith("/repro/store/"): continue
        else:
          if ownedStorePath(src, owned): continue
        for x in execPaths:
          if dst == x or dst.startsWith(x & "/") or x.startsWith(dst & "/"):
            problem2("bind-source", "BindReadOnlyPaths", "BindReadOnlyPaths=" & t & " binds " & src &
                    " over the executable path " & x & remedy)
    # EnvironmentFile= (round 5, finding 1): read by the manager as root, so
    # named exactly, existing, root-owned under root-owned parents nothing
    # but root can write, and outside every floored unit's writable place.
    var places: seq[string]
    for w in writablePlaces(show): places.add(normalisedPath(w))
    for w in e.otherWritable: places.add(normalisedPath(w))
    for t in words(show.getOrDefault("EnvironmentFiles")):
      when mutated("environment-files-trusted"): break
      if not t.startsWith("/"): continue
      let np = normalisedPath(t)
      if t.anyIt(it in {'*', '?', '['}):
        problem2("environment-file", "EnvironmentFile", "EnvironmentFile " & t & " is a wildcard the manager expands as root")
        continue
      # Default-deny by its form (§13 decision 50): a store path, a file the
      # generation installs, or the service's own secrets.
      let form = environmentFileRefusal(unit, t, e.ownFiles)
      if form.len > 0:
        problem2("environment-file", "EnvironmentFile", "EnvironmentFile " & t & ": " & form)
        continue
      var inWritable = false
      for w in places:
        if placeCovers(w, np):
          problem2("environment-file-writable", "EnvironmentFile", "EnvironmentFile " & np & " lies in the writable place " & w)
          inWritable = true
      # One rule per refusal: a file in a writable place is refused whatever
      # it resolves to, so where it resolves is not judged on top.
      when not mutated("writable-env-judged-twice"):
        if inWritable: continue
      # And by where it resolves, every link followed.
      let why = (if e.inspectFile != nil: e.inspectFile(np)
                 else: environmentFileProblem(np, credentialServiceOf(unit), owned,
                                              e.adoptedFiles))
      if why.len > 0: problem2("environment-file", "EnvironmentFile", "EnvironmentFile " & np & ": " & why & remedy)
    # Sockets= names only profile sockets (round 5, finding 2), read from
    # the loaded files: systemctl show never prints it (round 6, finding 4).
    # Realtime scheduling under RestrictRealtime= (finding 3).
    if "RestrictRealtime" in fb and "RestrictRealtime" notin ex:
      if show.getOrDefault("CPUSchedulingPolicy") in ["1", "2", "fifo", "rr"]:
        problem2("realtime", "CPUSchedulingPolicy", "CPUSchedulingPolicy=" & show["CPUSchedulingPolicy"] &
                " is realtime, which RestrictRealtime=yes forbids")
      if show.getOrDefault("IOSchedulingClass") in ["1", "realtime"]:
        problem2("realtime", "IOSchedulingClass", "IOSchedulingClass=" & show["IOSchedulingClass"] &
                " is realtime, which RestrictRealtime=yes forbids")
    # What the unit reaches, by the floor's one reach (``walkReach``,
    # shared with the parse-time half: A9 review round 9, finding 2): its
    # own starting dependencies, then what each reached unit starts as
    # systemd reports it, through units the generation does not install.
    let depsOf = effectiveDepsOf(e)
    # A system-state unit reached by any route (§13 decision 49).
    when not mutated("state-targets-allowed"):
      let route = systemStateRoute([unit], depsOf)
      if route.len > 0:
        problem2("system-state", StartingDependencyKeys.join(","), "starts " &
                 route[^1] & " (" & route.join(" -> ") &
                 "), which changes the whole system's state")
    # Spec §10.1, "A floored unit's own ordering": a unit systemd orders
    # after the boot re-assertion (the floor's ``FloorBootOrdering``) must
    # not also be ordered before it, by any chain of ``Before=`` systemd
    # reports (its own and every other unit's, implicit ones included):
    # that is an ordering cycle, broken at every boot by deleting a job of
    # systemd's choosing.
    if FloorReassertUnit in words(show.getOrDefault("After")):
      let orderedBeforeOf = e.orderedBeforeOf
      let route = bootOrderingCycleRoute(unit,
        proc (u: string): seq[string] =
          if u == unit: words(show.getOrDefault("Before"))
          elif orderedBeforeOf != nil: orderedBeforeOf(u)
          else: @[])
      if route.len > 0:
        problem2("boot-ordering", "Before", bootOrderingCycleReason(route))
    result.add(conflictsProblems(unit, show, e.ownUnits))
    # Every unit of the generation the unit reaches is held to decision 55:
    # starting it stops what its Conflicts= names.
    when not mutated("reached-conflicts-unchecked"):
      for (u, t) in reachedConflicts(unit, effectiveDepsOf(e), e.ownUnits, e.conflictsOf):
        problem2("conflicts", "Conflicts", u & " (reached from " & unit &
                 "): Conflicts=" & t & " names a unit the generation " &
                 "does not install")
    for k in ["OnFailureJobMode", "OnSuccessJobMode"]:
      if show.getOrDefault(k) notin ["", "replace", "fail"]:
        problem2("job-mode", k, k & "=" & show[k] & " changes the system's state beyond " &
                "the unit (only replace or fail)")
    if show.getOrDefault("AllowIsolate") notin ["", "no"]:
      problem2("job-mode", "AllowIsolate", "AllowIsolate=" & show["AllowIsolate"] & " lets a job stop " &
              "every unit the target does not want")
    for k in ["FailureAction", "SuccessAction", "StartLimitAction",
              "JobTimeoutAction"]:
      if show.getOrDefault(k) notin ["", "none"]:
        problem2("actions", k, k & "=" & show[k] & " (the floor allows only none)")
    for k in LimitProps:
      if k notin show: continue
      let base = if k.endsWith("Soft"): k[0 ..< k.len - 4] else: k
      let ceilKey = "Default" & base & (if k.endsWith("Soft"): "Soft" else: "")
      let ceil = e.limitCeilings.getOrDefault(ceilKey)
      if ceil.len == 0:
        problem2("limits", k, k & "=" & show[k] & ": no manager default to compare with")
      elif limitValue(show[k]) > limitValue(ceil):
        problem2("limits", k, k & "=" & show[k] & " raises the manager's default " & ceil)
    # The settings systemd does not report back (PermissionsStartOnly= is
    # applied at exec time and has no property): the files it loaded may
    # carry only keys the floor knows.
    for (path, content) in e.loaded:
      if isAddonHold(path, content): continue   # the add-on's own hold
      let dropIn = path != e.fragment
      for d in sectionDirectives(content):
        # Only the settings systemd does not report (PermissionsStartOnly=):
        # a reported one is judged from systemd's report.
        if d.key in show: continue
        if not floorKnowsKey(d.section, d.key, dropIn):
          problem2("file-keys", d.key, path & " sets " & d.key & "=, which the floor does not " &
                  "know (it is refused as systemd would not report it)")
  # Every rule of the parse-time half, applied again to the files systemd
  # loaded (A9 review round 7, finding 5): the effective-unit check is the
  # authority, so a rule enforced only at parse time is enforced here too,
  # on the same functions (``service_floor``, ``fhEffective``). The
  # fragment is judged without the floor's own block, exactly as the floor
  # judged the unit before appending it; each drop-in as a drop-in.
  if v >= 4:
    when not mutated("effective-skips-parse-rules"):
      var exParsed: seq[FloorException]
      try: exParsed = parseFloorExceptions(unit, exceptions)
      except EServiceFloor as x: problem2("exceptions", "", x.msg)
      var own = ""
      for (path, content) in e.loaded:
        if path == e.fragment or (e.fragment.len == 0 and own.len == 0):
          own = withoutFloorBlock(content)
      let ownUnits = e.ownUnits
      let isOwn = proc (u: string): bool = ownUnitOf(u, ownUnits)
      for (path, content) in e.loaded:
        if isAddonHold(path, content): continue
        let why = conflictsRefusal(unit, content, isOwn, half = fhEffective)
        if why.len > 0: rerun("conflicts", path & ", by the floor's rules: " & why)
      if own.len > 0:
        try:
          for why in [allowlistRefusal(unit, own, exParsed, dropIn = false,
                                       half = fhEffective),
                      floorRefusal(unit, serviceDirectives(own), exParsed,
                                   floorExecPaths(unit, own, exParsed),
                                   dropIn = false, half = fhEffective)]:
            if why.len > 0: rerun("parse-rule", "by the floor's rules: " & why)
        except EServiceFloor as x: rerun("parse-rule", "by the floor's rules: " & x.msg)
        for (path, content) in e.loaded:
          if path == e.fragment or isAddonHold(path, content): continue
          try:
            let why = dropInFloorRefusal(unit, own, content, exParsed,
                                         half = fhEffective)
            if why.len > 0: rerun("parse-rule-drop-in", path & ", by the floor's rules: " & why)
          except EServiceFloor as x: rerun("parse-rule-drop-in", path & ": " & x.msg)

# ---------------------------------------------------------------------------
# The deny line, expanded with the base's own systemd.
# ---------------------------------------------------------------------------

proc withoutEscapes(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '\e' and i + 1 < s.len and s[i + 1] == '[':
      var j = i + 2
      while j < s.len and s[j] notin {'A'..'Z', 'a'..'z'}: inc j
      i = j + 1
    else:
      result.add(s[i])
      inc i

proc parseSyscallGroups*(text: string): Table[string, seq[string]] =
  ## ``systemd-analyze syscall-filter`` (escape sequences removed: systemd
  ## 255 writes one before each nested group even with no terminal).
  var cur = ""
  for raw0 in text.splitLines():
    let raw = withoutEscapes(raw0)
    let l = raw.strip()
    if l.len == 0 or l.startsWith("#"): continue
    if not raw.startsWith(" ") and l.startsWith("@"):
      cur = l
      result[cur] = @[]
    elif cur.len > 0:
      result[cur].add(l)

proc expandCalls*(groups: Table[string, seq[string]];
                  items: openArray[string]): HashSet[string] =
  proc go(item: string; acc: var HashSet[string]) =
    if item.startsWith("@"):
      if item in groups:
        for m in groups[item]: go(m, acc)
    else: acc.incl(item)
  for i in items: go(i, result)

proc deniedCalls*(rendered: string;
                  groups: Table[string, seq[string]]): HashSet[string] =
  ## The calls the floor block's ``~`` line denies, less what a later
  ## ``SystemCallFilter=`` line (an exception's add-back) allows again.
  let fb = floorBlock(rendered)
  if "SystemCallFilter" notin fb: return
  var deny, back: seq[string]
  var seenDeny = false
  for line in fb["SystemCallFilter"]:
    if line.startsWith("~"):
      seenDeny = true
      deny.add(words(line[1 .. ^1]))
    elif seenDeny:
      back.add(words(line))
  result = expandCalls(groups, deny) - expandCalls(groups, back)

proc baseSyscallGroups*(): Table[string, seq[string]] =
  ## The base's own syscall groups, from its ``systemd-analyze`` (by
  ## absolute path; ``host_exec``).
  let exe = resolveHostTool(SystemdAnalyzeCandidates)
  if exe.len == 0:
    raise newException(HostToolMissing, "systemd-analyze not found at " &
                       SystemdAnalyzeCandidates.join(" or "))
  let r = runHostTool([exe, "syscall-filter", "--no-pager"])
  if r.exitCode != 0:
    raise newException(OSError, "systemd-analyze syscall-filter: " &
                       r.output.strip())
  parseSyscallGroups(r.output)


