## M83 Phase D — `ProfileIntent -> SystemProfile` (system-scope) adapter.
##
## The Phase A `repro_profile` macro library builds a `ProfileIntent`
## value at compile-time. The system-apply pipeline (M69-M82) was
## written before the compile-then-apply pipeline existed and consumes
## a parsed `SystemProfile` (the M69 declarative-text IR from
## `libs/repro_infra/src/repro_infra/profile.nim`).
##
## This adapter builds a `SystemProfile` value that is BYTE-EQUIVALENT
## — under the apply pipeline's reads — to what `parseSystemProfile`
## would have produced from the equivalent legacy text. Only
## system-scope resource kinds appear in the resulting profile, and only
## those that apply on the planned host: system scope selects per host as
## home scope does -- runtime predicates and `activity <name>:` blocks,
## the activities chosen by the home profile's host registry
## (`adaptSystemProfile`, spec ReproOS-Add-On-Mode §8.2). For an add-on
## host every selected field is classified by the `add-on-debian`
## realisation profile (`addon_realisation`). The output is still bare
## resource stanzas: selection happens here, before the M69 text.
##
## Resource-kind mapping (macro side -> apply parser side):
##
##   windows.registryValueHKLM  ->  windows.registryValue
##
## All other kinds use the same string form on both sides because the
## Phase A constructor names are themselves derived from the M69
## `SystemResourceKind` string-enum values.

import std/[algorithm, sets, strutils, tables]

import repro_elevation
import repro_core/system_file_holding
import repro_profile
import repro_infra
import repro_home_intent
import ./resource_scope
import ./adapter_home
import ./addon_realisation

proc fieldString(r: ResourceIntent; key: string;
                 default: string = ""): string =
  if key notin r.fields:
    return default
  let fv = r.fields[key]
  case fv.kind
  of fvkString: fv.s
  of fvkInt: $fv.i
  of fvkBool: (if fv.b: "true" else: "false")
  of fvkExpr: fv.expr
  of fvkList:
    var s = ""
    for i, item in fv.items:
      if i > 0:
        s.add(',')
      s.add(item)
    s

proc fieldBool(r: ResourceIntent; key: string;
               default: bool = false): bool =
  if key notin r.fields:
    return default
  let fv = r.fields[key]
  case fv.kind
  of fvkBool: fv.b
  of fvkString:
    case fv.s.toLowerAscii()
    of "true", "yes", "on", "1": true
    of "false", "no", "off", "0": false
    else: default
  of fvkInt: fv.i != 0
  of fvkExpr: default
  of fvkList: default

proc fieldList(r: ResourceIntent; key: string): seq[string] =
  if key notin r.fields:
    return @[]
  let fv = r.fields[key]
  case fv.kind
  of fvkList: fv.items
  of fvkString:
    if fv.s.len == 0:
      return @[]
    var items: seq[string]
    for piece in fv.s.split(','):
      let t = piece.strip()
      if t.len > 0:
        items.add(t)
    items
  else: @[]

proc buildSystemResource(r: ResourceIntent): SystemResource =
  ## Map a `ResourceIntent` to a `SystemResource`. The caller is
  ## responsible for filtering out non-system-scope kinds before
  ## invoking this proc.
  case r.kind
  of "windows.registryValueHKLM", "windows.registryValue":
    let key = fieldString(r, "key")
    let valueKindTag = fieldString(r, "kind", "string")
    if not isKnownSystemRegistryValueKind(valueKindTag):
      raise newException(ValueError,
        "windows.registryValueHKLM 'kind' '" & valueKindTag &
        "' is not a known typed value kind")
    result = SystemResource(kind: srkWindowsRegistryValue,
      regKey: key,
      regName: fieldString(r, "name"),
      regValueKind: systemRegistryValueKindFromString(valueKindTag),
      regValueLiteral: fieldString(r, "value"))
  of "windows.optionalFeature":
    result = SystemResource(kind: srkWindowsOptionalFeature,
      featureName: fieldString(r, "name"),
      featureEnabled: fieldBool(r, "enabled", true))
  of "windows.capability":
    result = SystemResource(kind: srkWindowsCapability,
      capabilityName: fieldString(r, "name"),
      capabilityInstalled: fieldBool(r, "installed", true))
  of "windows.service":
    let st = fieldString(r, "startType", "Automatic")
    let stateStr = fieldString(r, "state", "running").toLowerAscii()
    # Windows-System-Resources Phase B: the four new optional fields.
    # The adapter is the third surface (after the template and the text
    # parser) the validator crosses; each layer rejects the same
    # malformed shape so a bypass through any one path still fails
    # closed.
    let svcName = fieldString(r, "name")
    let svcDisplay = fieldString(r, "displayName")
    let svcBinPath = fieldString(r, "binPath")
    var svcRecovery: seq[WindowsServiceRecoverySpec] = @[]
    let recoveryTokens = fieldList(r, "recoveryActions")
    if recoveryTokens.len > 3:
      raise newException(ValueError,
        "windows.service '" & svcName &
        "' recoveryActions has " & $recoveryTokens.len &
        " entries — sc.exe failure consumes at most 3 slots")
    for tok in recoveryTokens:
      let sep = tok.find(':')
      if sep <= 0 or sep == tok.len - 1:
        raise newException(ValueError,
          "windows.service '" & svcName &
          "' recoveryActions entry '" & tok &
          "' is malformed (expected '<action>:<delayMs>')")
      let actionTok = tok[0 ..< sep]
      let delayStr = tok[sep + 1 .. ^1]
      if not isKnownWindowsServiceRecoveryActionToken(actionTok):
        raise newException(ValueError,
          "windows.service '" & svcName &
          "' recoveryActions entry '" & tok &
          "' names an unknown action '" & actionTok &
          "' (expected restart / runcommand / reboot / none)")
      var delayMs: int
      try:
        delayMs = parseInt(delayStr)
      except ValueError:
        raise newException(ValueError,
          "windows.service '" & svcName &
          "' recoveryActions entry '" & tok &
          "' has a non-integer delay '" & delayStr & "'")
      if delayMs < 0:
        raise newException(ValueError,
          "windows.service '" & svcName &
          "' recoveryActions entry '" & tok &
          "' has a negative delay (must be >= 0)")
      svcRecovery.add(WindowsServiceRecoverySpec(
        action: windowsServiceRecoveryActionFromToken(actionTok),
        delayMs: delayMs))
    var svcRecoveryReset = 0
    if "recoveryResetSeconds" in r.fields:
      let fv = r.fields["recoveryResetSeconds"]
      case fv.kind
      of fvkInt: svcRecoveryReset = fv.i
      of fvkString:
        if fv.s.strip().len > 0:
          try:
            svcRecoveryReset = parseInt(fv.s.strip())
          except ValueError:
            raise newException(ValueError,
              "windows.service '" & svcName &
              "' recoveryResetSeconds '" & fv.s &
              "' is not an integer")
      else:
        raise newException(ValueError,
          "windows.service '" & svcName &
          "' recoveryResetSeconds must be an integer field")
    if svcRecoveryReset < 0:
      raise newException(ValueError,
        "windows.service '" & svcName &
        "' recoveryResetSeconds is negative (must be >= 0)")
    result = SystemResource(kind: srkWindowsService,
      serviceName: svcName,
      serviceStartType: st,
      serviceRunning: stateStr == "running",
      serviceDisplayName: svcDisplay,
      serviceBinPath: svcBinPath,
      serviceRecoveryActions: svcRecovery,
      serviceRecoveryResetSeconds: svcRecoveryReset)
  of "windows.scheduledTask":
    # Windows-System-Resources Phase C: third defence-in-depth layer
    # (after the template and the text parser). The adapter rejects the
    # same malformed shape each surface rejects so a bypass through any
    # one path still fails closed at the apply boundary.
    let wstTaskName = fieldString(r, "taskName")
    if wstTaskName.len == 0:
      raise newException(ValueError,
        "windows.scheduledTask requires a non-empty taskName")
    let wstExecutable = fieldString(r, "executable")
    if wstExecutable.len == 0:
      raise newException(ValueError,
        "windows.scheduledTask '" & wstTaskName &
        "' requires a non-empty executable")
    let wstArguments = fieldList(r, "arguments")
    let wstWorkingDirectory = fieldString(r, "workingDirectory")
    let wstRunAsUser = fieldString(r, "runAsUser", "SYSTEM")
    let wstRunWithHighest = fieldBool(r,
      "runWithHighestPrivileges", wstRunAsUser == "SYSTEM")
    let wstEnabled = fieldBool(r, "enabled", true)
    # Schedule arrives as a single-element list of canonical wire
    # tokens. A missing or multi-element list is a typed error.
    let scheduleTokens = fieldList(r, "schedule")
    if scheduleTokens.len != 1:
      raise newException(ValueError,
        "windows.scheduledTask '" & wstTaskName &
        "' schedule must be a single-element list (got " &
        $scheduleTokens.len & " entries)")
    var wstSchedule: ScheduledTaskScheduleSpec
    try:
      wstSchedule = decodeScheduledTaskScheduleToken(scheduleTokens[0])
    except ValueError as e:
      raise newException(ValueError,
        "windows.scheduledTask '" & wstTaskName &
        "' schedule: " & e.msg)
    result = SystemResource(kind: srkWindowsScheduledTask,
      wstTaskName: wstTaskName,
      wstExecutable: wstExecutable,
      wstArguments: wstArguments,
      wstWorkingDirectory: wstWorkingDirectory,
      wstRunAsUser: wstRunAsUser,
      wstRunWithHighestPrivileges: wstRunWithHighest,
      wstSchedule: wstSchedule,
      wstEnabled: wstEnabled)
  of "windows.vsInstaller":
    result = SystemResource(kind: srkWindowsVsInstaller,
      vsEdition: fieldString(r, "edition", fieldString(r, "version")),
      vsChannel: fieldString(r, "channel", "Release"),
      vsInstallPath: fieldString(r, "installPath"),
      vsWorkloads: fieldList(r, "workloads"),
      vsComponents: fieldList(r, "components"),
      vsStrict: fieldBool(r, "strict", false))
  of "windows.firewallRule":
    let protocol = fieldString(r, "protocol")
    if protocol notin FirewallProtocols:
      raise newException(ValueError,
        "windows.firewallRule protocol '" & protocol &
        "' is not one of " & FirewallProtocols.join(" / "))
    let direction = fieldString(r, "direction")
    if direction notin FirewallDirections:
      raise newException(ValueError,
        "windows.firewallRule direction '" & direction &
        "' is not one of " & FirewallDirections.join(" / "))
    let action = fieldString(r, "action")
    if action notin FirewallActions:
      raise newException(ValueError,
        "windows.firewallRule action '" & action &
        "' is not one of " & FirewallActions.join(" / "))
    result = SystemResource(kind: srkWindowsFirewallRule,
      fwName: fieldString(r, "name"),
      fwDisplayName: fieldString(r, "displayName"),
      fwProtocol: protocol,
      fwDirection: direction,
      fwAction: action,
      fwLocalPort: fieldString(r, "localPort"),
      fwEnabled: fieldBool(r, "enabled", true))
  of "windows.acl":
    let aclPath = fieldString(r, "path")
    if not isSafeAclPath(aclPath):
      raise newException(ValueError,
        "windows.acl path '" & aclPath &
        "' contains characters outside the safe-path charset")
    let aclOwner = fieldString(r, "owner")
    if aclOwner.len > 0 and not isSafeAclPrincipal(aclOwner):
      raise newException(ValueError,
        "windows.acl owner '" & aclOwner &
        "' contains characters outside the principal charset")
    let inheritanceMode = fieldString(r, "inheritanceMode")
    if inheritanceMode.len > 0 and
       inheritanceMode notin AclInheritanceModes:
      raise newException(ValueError,
        "windows.acl inheritanceMode '" & inheritanceMode &
        "' is not one of " & AclInheritanceModes.join(" / "))
    let entries = fieldList(r, "accessControlEntries")
    if entries.len == 0:
      raise newException(ValueError,
        "windows.acl '" & aclPath &
        "' requires a non-empty accessControlEntries list")
    for e in entries:
      if not isSafeAclEntry(e):
        raise newException(ValueError,
          "windows.acl entry '" & e &
          "' is not a safe `<principal>:<perms>` ACE spec")
    result = SystemResource(kind: srkWindowsAcl,
      aclPath: aclPath,
      aclOwner: aclOwner,
      aclEntries: entries,
      aclInheritanceMode: inheritanceMode)
  of "macos.systemDefault":
    result = SystemResource(kind: srkMacosSystemDefault,
      sdDomain: fieldString(r, "domain"),
      sdKey: fieldString(r, "key"),
      sdValueType: fieldString(r, "type", "-string"),
      sdValueLiteral: fieldString(r, "value"),
      sdRestartTarget: fieldString(r, "restartTarget"))
  of "systemd.systemUnit":
    result = SystemResource(kind: srkSystemdSystemUnit,
      suName: fieldString(r, "name"),
      suContent: fieldString(r, "content"),
      suEnabled: fieldBool(r, "enabled", true),
      suAptClosureLock: fieldString(r, "aptClosureLock"),
      suRestartHeld: not fieldBool(r, "restartIfChanged", true),
      suCollision: parseCollisionField("systemd.systemUnit",
        fieldString(r, "collision"), UnitCollisionOptIns),
      suDropInName: fieldString(r, "dropInName"),
      suStopHeld: not fieldBool(r, "stopOnRemoval", true),
      suReloadIfChanged: fieldBool(r, "reloadIfChanged", false),
      suExclusive: fieldBool(r, "exclusive", false),
      suHealthCheck: fieldString(r, "healthCheck"),
      suCredentials: fieldList(r, "credentials"),
      suHardening: fieldString(r, "hardening"),
      suFloorExceptions: fieldList(r, "floorExceptions"))
    try:
      result.suStateDirectories = parseStateDirectories(result.suName,
        fieldList(r, "stateDirectories"))
    except ESystemProfileInvalid as e:
      raise newException(ValueError, e.msg)
    if result.suHealthCheck.len > 0:
      discard parseHealthCheck(result.suHealthCheck)
    if result.suDropInName.len > 0 and result.suCollision != "dropIn":
      raise newException(ValueError, "systemd.systemUnit '" &
        result.suName & "' sets dropInName without `collision = \"dropIn\"`")
    if result.suDropInName.len > 0 and not isSafeDropInName(result.suDropInName):
      raise newException(ValueError, "systemd.systemUnit '" &
        result.suName & "' dropInName '" & result.suDropInName &
        "' must be one path segment of letters, digits, '.', '-' or '_'")
    # Same parse-time refusal as the text path (`parseSystemProfile`).
    discard renderedSystemUnitContent(result)
  of "launchd.systemDaemon":
    result = SystemResource(kind: srkLaunchdSystemDaemon,
      sdaLabel: fieldString(r, "label"),
      sdaProgramArgs: fieldList(r, "programArgs"),
      sdaRunAtLoad: fieldBool(r, "runAtLoad", true))
  of "fs.systemFile":
    let sfPath = fieldString(r, "path")
    let sfContent = fieldString(r, "content")
    let sfSourceUrl = fieldString(r, "sourceUrl")
    let sfSha256 = fieldString(r, "sha256")
    let sfSourceLocal = fieldString(r, "sourceLocal")
    # Mutual-exclusion + sha256-pairing — same shape the template
    # raises at compile time and `parseSystemProfile` raises in the
    # text parser. The adapter is the third surface; all three layers
    # reject the same malformed intent so a bypass through any one
    # path still fails closed.
    let nonEmptySources = (if sfContent.len > 0: 1 else: 0) +
                          (if sfSourceUrl.len > 0: 1 else: 0) +
                          (if sfSourceLocal.len > 0: 1 else: 0)
    if nonEmptySources > 1:
      raise newException(ValueError,
        "fs.systemFile '" & sfPath &
        "' declares more than one content source — at most one of " &
        "`content`, `sourceUrl`, `sourceLocal` may be non-empty")
    if sfSourceUrl.len > 0 and sfSha256.len == 0:
      raise newException(ValueError,
        "fs.systemFile '" & sfPath &
        "' sets `sourceUrl` but no `sha256` — the URL fetch requires " &
        "a lowercase 64-char BLAKE3 hex digest to verify against")
    if sfSha256.len > 0 and sfSourceUrl.len == 0:
      raise newException(ValueError,
        "fs.systemFile '" & sfPath &
        "' sets `sha256` but no `sourceUrl` — the digest is only " &
        "meaningful when paired with a URL fetch")
    # How the file is held. These fields were once accepted by the
    # constructor and dropped here, so a `mode = "0640"` secret was written
    # 0644 (reprobuild-pm issue
    # 2026-11-12-fs-systemfile-cannot-express-mode-group-or-copy-form).
    let sfMode = fieldString(r, "mode")
    let sfGroup = fieldString(r, "group")
    let sfForm = fieldString(r, "form")
    let holdingError = systemFileHoldingError(sfMode, sfGroup, sfForm)
    if holdingError.len > 0:
      raise newException(ValueError,
        "fs.systemFile '" & sfPath & "' " & holdingError)
    result = SystemResource(kind: srkFsSystemFile,
      sfPath: sfPath,
      sfContent: sfContent,
      sfSourceUrl: sfSourceUrl,
      sfSha256: sfSha256,
      sfSourceLocal: sfSourceLocal,
      sfCollision: parseCollisionField("fs.systemFile",
        fieldString(r, "collision"), FileCollisionOptIns),
      sfMode: sfMode,
      sfGroup: sfGroup,
      sfForm: sfForm)
  of "fs.systemDirectory":
    let dirPath = fieldString(r, "path")
    # ACL is optional. The fsSystemDirectory template emits the three
    # acl* fields only when the user passes a non-default `acl`; mirror
    # that: aclEntries is the load-bearing field — if missing, the ACL
    # is unmanaged. The presence of any ACL field without aclEntries is
    # a typed error.
    let aclEntries = fieldList(r, "aclEntries")
    let aclOwner = fieldString(r, "aclOwner")
    let aclInheritance = fieldString(r, "aclInheritance")
    let aclPresent = aclEntries.len > 0 or aclOwner.len > 0 or
                     aclInheritance.len > 0
    if aclPresent and aclEntries.len == 0:
      raise newException(ValueError,
        "fs.systemDirectory '" & dirPath &
        "' has aclOwner / aclInheritance but no aclEntries")
    for e in aclEntries:
      if not isSafeAclEntry(e):
        raise newException(ValueError,
          "fs.systemDirectory aclEntry '" & e &
          "' is not a safe `<principal>:<perms>` ACE spec")
    if aclOwner.len > 0 and not isSafeAclPrincipal(aclOwner):
      raise newException(ValueError,
        "fs.systemDirectory aclOwner '" & aclOwner &
        "' contains characters outside the principal charset")
    if aclInheritance.len > 0 and
       aclInheritance notin DirectoryAclInheritanceModes:
      raise newException(ValueError,
        "fs.systemDirectory aclInheritance '" & aclInheritance &
        "' is not one of " & DirectoryAclInheritanceModes.join(" / "))
    result = SystemResource(kind: srkFsSystemDirectory,
      dirPath: dirPath,
      dirAclPresent: aclPresent,
      dirAclOwner: aclOwner,
      dirAclEntries: aclEntries,
      dirAclInheritance: aclInheritance)
  of "env.systemVariable":
    result = SystemResource(kind: srkEnvSystemVariable,
      evName: fieldString(r, "name"),
      evContribution: fieldList(r, "contribute"),
      evIsPathList: fieldBool(r, "isPathList", false))
  of "passwd.user":
    result = SystemResource(kind: srkPasswdUser,
      puName: fieldString(r, "name"),
      puHome: fieldString(r, "home"),
      puShell: fieldString(r, "shell"),
      puGroups: fieldList(r, "extraGroups"))
  of "os.timezone":
    let iana = fieldString(r, "tz")
    if not isSafeIanaTimezone(iana):
      raise newException(ValueError,
        "os.timezone tz '" & iana &
        "' contains characters outside the IANA charset")
    if not isMappedIanaTimezone(iana):
      raise newException(ValueError,
        "os.timezone tz '" & iana &
        "' is not in the embedded IANA -> Windows mapping table")
    result = SystemResource(kind: srkOsTimezone, tzIana: iana)
  of "os.hostname":
    let h = fieldString(r, "hostname")
    if not isSafeHostname(h):
      raise newException(ValueError,
        "os.hostname '" & h & "' is not a valid RFC 1123 hostname")
    result = SystemResource(kind: srkOsHostname, hostnameName: h)
  of "linux.sysctl":
    let k = fieldString(r, "key")
    let v = fieldString(r, "value")
    if not isSafeSysctlKey(k):
      raise newException(ValueError,
        "linux.sysctl key '" & k &
        "' contains characters outside the sysctl-key charset")
    if not isSafeSysctlValue(v):
      raise newException(ValueError,
        "linux.sysctl value for key '" & k &
        "' contains a newline")
    let filename = fieldString(r, "filename")
    if filename.len > 0:
      if not isSafeDropInBasename(filename):
        raise newException(ValueError,
          "linux.sysctl filename '" & filename &
          "' is not a safe single-segment basename")
      if not filename.endsWith(".conf"):
        raise newException(ValueError,
          "linux.sysctl filename '" & filename &
          "' must end with '.conf'")
    result = SystemResource(kind: srkLinuxSysctl,
      sysctlKey: k, sysctlValue: v, sysctlFilename: filename)
  of "linux.udevRule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "linux.udevRule name '" & n &
        "' is not a safe single-segment basename")
    if not n.endsWith(".rules"):
      raise newException(ValueError,
        "linux.udevRule name '" & n & "' must end with '.rules'")
    result = SystemResource(kind: srkLinuxUdevRule,
      udevName: n, udevContent: c)
  of "linux.polkitRule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "linux.polkitRule name '" & n &
        "' is not a safe single-segment basename")
    if not n.endsWith(".rules"):
      raise newException(ValueError,
        "linux.polkitRule name '" & n & "' must end with '.rules'")
    result = SystemResource(kind: srkLinuxPolkitRule,
      polkitName: n, polkitContent: c)
  of "linux.tmpfilesRule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "linux.tmpfilesRule name '" & n &
        "' is not a safe single-segment basename")
    if not n.endsWith(".conf"):
      raise newException(ValueError,
        "linux.tmpfilesRule name '" & n & "' must end with '.conf'")
    result = SystemResource(kind: srkLinuxTmpfilesRule,
      tmpfilesName: n, tmpfilesContent: c,
      tmpfilesApplyNow: fieldBool(r, "applyNow", true))
  of "linux.sudoersRule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "linux.sudoersRule name '" & n &
        "' is not a safe single-segment basename")
    if n.contains('.'):
      raise newException(ValueError,
        "linux.sudoersRule name '" & n &
        "' must not contain '.' (sudo silently ignores dotted files)")
    result = SystemResource(kind: srkLinuxSudoersRule,
      sudoersName: n, sudoersContent: c)
  of "passwd.group":
    let n = fieldString(r, "name")
    if not isSafePosixUserOrGroupName(n):
      raise newException(ValueError,
        "passwd.group name '" & n &
        "' is not a valid POSIX group name")
    let gidStr = fieldString(r, "gid")
    if not isSafeGid(gidStr):
      raise newException(ValueError,
        "passwd.group gid '" & gidStr &
        "' is not a non-negative decimal integer")
    let members = fieldList(r, "members")
    for m in members:
      if not isSafePosixUserOrGroupName(m):
        raise newException(ValueError,
          "passwd.group member '" & m &
          "' is not a valid POSIX user name")
    result = SystemResource(kind: srkPasswdGroup,
      pgName: n, pgGid: gidStr, pgMembers: members)
  of "linux.nixDaemonSetting":
    let k = fieldString(r, "key")
    let v = fieldString(r, "value")
    if not isSafeNixDaemonKey(k):
      raise newException(ValueError,
        "linux.nixDaemonSetting key '" & k &
        "' contains characters outside the Nix-key charset")
    if not isSafeNixDaemonValue(v):
      raise newException(ValueError,
        "linux.nixDaemonSetting value for key '" & k &
        "' contains a newline")
    let filename = fieldString(r, "filename")
    if filename.len > 0:
      if not isSafeDropInBasename(filename):
        raise newException(ValueError,
          "linux.nixDaemonSetting filename '" & filename &
          "' is not a safe single-segment basename")
      if not filename.endsWith(".conf"):
        raise newException(ValueError,
          "linux.nixDaemonSetting filename '" & filename &
          "' must end with '.conf'")
    result = SystemResource(kind: srkLinuxNixDaemonSetting,
      nixKey: k, nixValue: v, nixFilename: filename)
  of "systemd.systemTimer":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeUnitName(n):
      raise newException(ValueError,
        "systemd.systemTimer name '" & n &
        "' is not a safe single-segment unit file name")
    if not n.endsWith(".timer"):
      raise newException(ValueError,
        "systemd.systemTimer name '" & n &
        "' must end with '.timer'")
    let stateStr = fieldString(r, "state", "Running").toLowerAscii()
    if stateStr notin ["running", "stopped"]:
      raise newException(ValueError,
        "systemd.systemTimer state '" & stateStr &
        "' is not one of Running / Stopped")
    result = SystemResource(kind: srkSystemdSystemTimer,
      stName: n, stContent: c,
      stEnabled: fieldBool(r, "enabled", true),
      stRunning: stateStr == "running")
  of "linux.firewallRule":
    let chain = fieldString(r, "chain")
    let lname = fieldString(r, "name")
    let protocol = fieldString(r, "protocol")
    let action = fieldString(r, "action")
    if not isSafeNftChain(chain):
      raise newException(ValueError,
        "linux.firewallRule chain '" & chain &
        "' is not a `<family> <table> <chain>` triple")
    if not isSafeNftRuleName(lname):
      raise newException(ValueError,
        "linux.firewallRule name '" & lname &
        "' contains characters outside the rule-identifier charset")
    if protocol notin LinuxFirewallProtocols:
      raise newException(ValueError,
        "linux.firewallRule protocol '" & protocol &
        "' is not one of " & LinuxFirewallProtocols.join(" / "))
    if action notin LinuxFirewallActions:
      raise newException(ValueError,
        "linux.firewallRule action '" & action &
        "' is not one of " & LinuxFirewallActions.join(" / "))
    let direction = fieldString(r, "direction", "inbound")
    if direction notin LinuxFirewallDirections:
      raise newException(ValueError,
        "linux.firewallRule direction '" & direction &
        "' is not one of " & LinuxFirewallDirections.join(" / "))
    let localPort = fieldString(r, "localPort")
    if localPort.len > 0 and not isSafeNftPort(localPort):
      raise newException(ValueError,
        "linux.firewallRule localPort '" & localPort &
        "' is not a port number, range, comma list, or 'any'")
    if protocol in ["tcp", "udp"] and
       (localPort.strip().len == 0 or localPort.strip() == "any"):
      raise newException(ValueError,
        "linux.firewallRule for protocol '" & protocol &
        "' requires a non-empty localPort")
    result = SystemResource(kind: srkLinuxFirewallRule,
      lfwChain: chain, lfwName: lname,
      lfwProtocol: protocol, lfwDirection: direction,
      lfwLocalPort: localPort, lfwAction: action)
  of "linux.nixosSystemModule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "linux.nixosSystemModule name '" & n &
        "' is not a safe single-segment basename")
    if not n.endsWith(".nix"):
      raise newException(ValueError,
        "linux.nixosSystemModule name '" & n &
        "' must end with '.nix'")
    result = SystemResource(kind: srkLinuxNixosSystemModule,
      nixosModuleName: n, nixosModuleContent: c)
  of "macos.darwinSystemModule":
    let n = fieldString(r, "name")
    let c = fieldString(r, "content")
    if not isSafeDropInBasename(n):
      raise newException(ValueError,
        "macos.darwinSystemModule name '" & n &
        "' is not a safe single-segment basename")
    if not n.endsWith(".nix"):
      raise newException(ValueError,
        "macos.darwinSystemModule name '" & n &
        "' must end with '.nix'")
    result = SystemResource(kind: srkMacosDarwinSystemModule,
      darwinModuleName: n, darwinModuleContent: c)
  of "systemd.unitState":
    let stateStr = fieldString(r, "state", "Running").toLowerAscii()
    if stateStr notin ["running", "stopped"]:
      raise newException(ValueError,
        "systemd.unitState state '" & stateStr &
        "' is not one of Running / Stopped")
    result = SystemResource(kind: srkSystemdUnitState,
      usName: fieldString(r, "name"),
      usEnabled: fieldBool(r, "enabled", true),
      usRunning: stateStr == "running")
    # Same parse-time refusals as the text path.
    checkUnitStateResource(result)
  of "linux.addOnTool":
    let command = fieldString(r, "command")
    result = SystemResource(kind: srkLinuxAddOnTool,
      atCommand: command,
      atAptClosureLock: fieldString(r, "aptClosureLock"),
      atProgram: fieldString(r, "program", "/usr/bin/" & command))
    checkAddOnToolResource(result)
  of "systemd.systemDropIn":
    result = SystemResource(kind: srkSystemdSystemDropIn,
      diUnit: fieldString(r, "unit"),
      diName: fieldString(r, "name", "addon"),
      diContent: fieldString(r, "content"),
      diRestartHeld: not fieldBool(r, "restartIfChanged", true))
    # Same parse-time refusals as the text path.
    checkDropInResource(result)
  of "linux.sysusersEntry":
    result = SystemResource(kind: srkLinuxSysusersEntry,
      seName: fieldString(r, "name"),
      seKind: fieldString(r, "kind", "user"),
      seId: fieldString(r, "id"),
      seDescription: fieldString(r, "description"),
      seHome: fieldString(r, "home"),
      seShell: fieldString(r, "shell"))
    checkSysusersEntryResource(result)
  of "linux.networkLink":
    # The text form's own field checks (`repro_infra.parseNetworkLinkFields`),
    # fed the intent's fields as the text form would carry them, so a
    # compiled and a hand-written link are judged by one routine.
    var fields, rawFields = initTable[string, string]()
    for k, v in r.fields:
      fields[k] = fieldString(r, k)
      if v.kind == fvkList:
        var items: seq[string]
        for it in v.items: items.add(quoteSystemValue(it))
        rawFields[k] = "[" & items.join(", ") & "]"
      else:
        rawFields[k] = quoteSystemValue(fields[k])
    result = parseNetworkLinkFields(fields, rawFields)
  of "linux.fhsSandbox":
    # Linux-Third-Party-Sandbox-MVP M1. The closed-set / shape checks
    # mirror the `parseSystemProfile` arm in repro_infra/profile.nim
    # — both flow through the same `posix_system_driver` apply path.
    let binPath = fieldString(r, "binPath")
    if not isPosixAbsolutePath(binPath):
      raise newException(ValueError,
        "linux.fhsSandbox binPath '" & binPath &
        "' is not an absolute path (must start with '/')")
    if containsNul(binPath):
      raise newException(ValueError,
        "linux.fhsSandbox binPath contains a NUL byte")
    let fhsTrees = fieldList(r, "fhsTrees")
    if fhsTrees.len == 0:
      raise newException(ValueError,
        "linux.fhsSandbox '" & binPath &
        "' requires a non-empty fhsTrees list (M1 uses the first " &
        "entry; M2 will compose multiple)")
    for root in fhsTrees:
      if not isPosixAbsolutePath(root):
        raise newException(ValueError,
          "linux.fhsSandbox fhsTrees entry '" & root &
          "' is not an absolute path (must start with '/')")
      if containsNul(root):
        raise newException(ValueError,
          "linux.fhsSandbox fhsTrees entry contains a NUL byte")
    let argv = fieldList(r, "argv")
    for a in argv:
      if containsNul(a):
        raise newException(ValueError,
          "linux.fhsSandbox argv entry contains a NUL byte")
    result = SystemResource(kind: srkLinuxFhsSandbox,
      fsbBinPath: binPath, fsbFhsTreeRoots: fhsTrees, fsbArgv: argv)
  else:
    raise newException(ValueError,
      "unknown system-scope resource kind: '" & r.kind & "'")
  result.address =
    if r.address.len > 0: r.address
    else: realWorldIdentity(result)
  var deps: seq[ResourceDependency] = @[]
  for d in r.dependsOn:
    deps.add((kind: d.kind, name: d.name))
  result.dependsOn = deps

proc systemResourceLabel(r: ResourceIntent): string =
  ## `pkg.homebrewCask `ghostty`` -- the kind, and the address when it has
  ## one, the way the planner's other diagnostics name a resource.
  r.kind & (if r.address.len > 0: " `" & r.address & "`" else: "")

type
  SystemRealisation* = enum
    ## How the selected resources are realised on the planned host.
    srFull = "full"
      ## The host's whole system is this configuration's (ReproOS, or a host
      ## the registry does not mark): every system-scope kind the planner
      ## knows is applied as is.
    srAddOnDebian = "add-on-debian"
      ## ReproOS add-on mode on a Debian-family distribution: every field is
      ## classified by the `add-on-debian` realisation profile
      ## (`addon_realisation`), and an invalid one is `EAddOnOutOfScope`.
    srAddOnArch = "add-on-arch"
      ## ReproOS add-on mode on an Arch-family distribution (Arch Linux,
      ## Omarchy): the `add-on-arch` profile, which refuses `.deb` closures
      ## and diversions (spec §8.1, §8.3).

  SystemPlanTarget* = object
    ## The host a system profile is planned for. System scope selects per
    ## host exactly as home scope does (spec ReproOS-Add-On-Mode §8.2): the
    ## runtime predicates of guarded resources are evaluated against `facts`,
    ## and an activity-scoped resource is planned only when `activities`
    ## enables its activity.
    facts*: HostContext
      ## The planned host: its name (`facts.host`, the resolved identity) and
      ## platform facts.
    activities*: HashSet[string]
      ## The system activities the host enables: `default` plus what its
      ## host-registry entry selects (`host_system.enabledSystemActivities`).
    realisation*: SystemRealisation

  SystemAdaptation* = object
    ## The adapter's result for one target.
    profile*: SystemProfile
      ## The resources the target gets, in declaration order.
    projection*: Projection
      ## `srAddOnDebian` only: the classification of every field of every
      ## selected resource -- the plan reports the ignored ones.

proc systemPlanTarget*(host: string; activities: HashSet[string];
                       realisation = srFull): SystemPlanTarget =
  ## A target for `host` on the running machine: the platform facts are the
  ## running machine's (`currentHostContext`), the name is `host` (the
  ## identity the command resolved, which may differ from the OS hostname).
  result.facts = currentHostContext()
  if host.len > 0:
    result.facts.host = host
  result.activities = activities
  if DefaultSystemActivity notin result.activities:
    result.activities.incl DefaultSystemActivity
  result.realisation = realisation

const AddonMutation {.strdefine: "reproAddonMutation".} = ""
  ## The add-on's falsifying-mutation switch (``repro_addon/mutations``),
  ## read here directly because this module cannot import that one.

proc selectedBuildActions*(actions: openArray[ProfileBuildAction];
                           target: SystemPlanTarget): seq[ProfileBuildAction] =
  ## The action edges ``target`` realises: every profile-level edge, and an
  ## activity's edges only when the target selects that activity (spec
  ## ReproOS-Add-On-Mode §8.2), so a host fetches only the store packages
  ## its activities use.
  for a in actions:
    when AddonMutation == "activity-edges-unselected":
      # FALSIFYING MUTATION (t_system_activity_selects_its_store_packages,
      # e2e_addon_reproos_service_parity): every edge on every host.
      result.add a
    else:
      if a.activity.len == 0 or a.activity in target.activities:
        result.add a

proc runtimePathTexts(r: SystemResource):
    seq[tuple[what, text: string]] =
  ## Every text of ``r`` from which a unit's executables and paths can come
  ## when it runs (A12 round-2 review): the unit body and its health check
  ## (`exec:/repro/store/...`), a drop-in for another unit (which can set
  ## `ExecStart=` or `Environment=`), a timer, a file a unit execs or reads
  ## (a wrapper script, an `EnvironmentFile=`), a system variable, an
  ## account's home and shell, and the other rule files that name programs
  ## (udev `RUN+=`, tmpfiles symlinks, polkit, sudoers), plus the paths of
  ## an FHS sandbox, an add-on tool and a launchd daemon. A kind that cannot
  ## name a path (a sysctl, a group, a firewall rule) has none.
  ## ``what`` names the resource the way a refusal shows it.
  case r.kind
  of srkSystemdSystemUnit:
    result.add ("unit " & r.suName, r.suContent)
    if r.suHealthCheck.len > 0:
      result.add ("the health check of unit " & r.suName, r.suHealthCheck)
  of srkSystemdSystemDropIn:
    result.add ("drop-in " & r.diName & " of unit " & r.diUnit, r.diContent)
  of srkSystemdSystemTimer:
    result.add ("timer " & r.stName, r.stContent)
  of srkFsSystemFile:
    result.add ("file " & r.sfPath, r.sfContent)
  of srkEnvSystemVariable:
    result.add ("system variable " & r.evName, r.evContribution.join("\n"))
  of srkPasswdUser:
    result.add ("user " & r.puName, r.puHome & "\n" & r.puShell)
  of srkLinuxSysusersEntry:
    result.add ("sysusers entry " & r.seName, r.seHome & "\n" & r.seShell)
  of srkLinuxUdevRule:
    result.add ("udev rule " & r.udevName, r.udevContent)
  of srkLinuxPolkitRule:
    result.add ("polkit rule " & r.polkitName, r.polkitContent)
  of srkLinuxTmpfilesRule:
    result.add ("tmpfiles rule " & r.tmpfilesName, r.tmpfilesContent)
  of srkLinuxSudoersRule:
    result.add ("sudoers rule " & r.sudoersName, r.sudoersContent)
  of srkLinuxFhsSandbox:
    result.add ("FHS sandbox " & r.fsbBinPath, (@[r.fsbBinPath] &
      r.fsbFhsTreeRoots & r.fsbArgv).join("\n"))
  of srkLinuxAddOnTool:
    result.add ("add-on tool " & r.atCommand, r.atProgram)
  of srkLaunchdSystemDaemon:
    result.add ("launchd daemon " & r.sdaLabel, r.sdaProgramArgs.join("\n"))
  else:
    discard

const
  PrefixLeftBounds = {'=', ' ', '\t', '\n', ':', '"', '\'', ',', '(', '[',
                      '@', '-', '+', '!', '|'}
    ## What may stand before a store prefix where it is used as a path:
    ## an assignment, whitespace, a separator, a quote, and the systemd
    ## `Exec*=` prefixes (`@`, `-`, `+`, `!`, `|`... `-` also opens an
    ## optional `EnvironmentFile=-/path`).
  PrefixRightBounds = {'/', ' ', '\t', '\n', ':', '"', '\'', ',', ')', ']',
                       ';'}
    ## What may follow it: a path below it, or the end of the token.

proc namesPrefix(text, prefix: string): bool =
  ## Whether ``text`` uses the store ``prefix`` as a path -- bounded on both
  ## sides, so `/…/geth-prefix/12` does not match `/…/geth-prefix/1`.
  var i = text.find(prefix)
  while i >= 0:
    let after = i + prefix.len
    if (i == 0 or text[i - 1] in PrefixLeftBounds) and
       (after >= text.len or text[after] in PrefixRightBounds):
      return true
    i = text.find(prefix, i + 1)
  false

proc unitPrefixRefusal*(profile: SystemProfile;
                        actions, selected: openArray[ProfileBuildAction]):
    string =
  ## Why the selected resources cannot run on this target, or "": a
  ## resource names the store prefix of an action edge the target does not
  ## realise (A12 review finding 12, spec ReproOS-Add-On-Mode §8.2). An
  ## activity's edges are realised only where the activity is selected
  ## (``selectedBuildActions``), so a unit that runs from another activity's
  ## package would start without its executable on a host that selects the
  ## unit's activity but not the package's. The executable can come from the
  ## unit body, but equally from a drop-in, a health check, a wrapper file
  ## the unit execs, an environment file or variable, or an account's shell
  ## (``runtimePathTexts``), and each is checked (A12 round-2 review).
  ## Refused at plan time, naming the resource, the prefix and the activity
  ## that owns it; declare the package in the resource's own activity (or at
  ## profile level) instead.
  when AddonMutation == "unit-prefix-unchecked":
    # FALSIFYING MUTATION (t_system_activity_selects_its_store_packages).
    return ""
  var realised: HashSet[string]
  for a in selected:
    realised.incl a.id
  for a in actions:
    if a.id in realised or a.cwd.len == 0 or not a.cwd.startsWith("/"):
      continue
    let prefix = a.cwd.strip(leading = false, chars = {'/'})
    for r in profile.resources:
      when AddonMutation == "unit-prefix-bodies-only":
        # FALSIFYING MUTATION (t_system_activity_selects_its_store_packages):
        # the round-1 check, which read unit bodies and nothing else.
        if r.kind != srkSystemdSystemUnit: continue
        let texts = @[("unit " & r.suName, r.suContent)]
      else:
        let texts = runtimePathTexts(r)
      for (what, text) in texts:
        if namesPrefix(text, prefix):
          return what & " runs from the store prefix " & prefix &
            ", which action edge `" & a.id & "` of activity `" & a.activity &
            "` produces, and this host does not select that activity, so " &
            "the prefix would never be realised; declare the package in " &
            "the resource's own activity or at profile level"
  ""

proc defaultSystemPlanTarget*(host = ""): SystemPlanTarget =
  ## The target of a plan that reads no host registry: the running machine
  ## (named `host` when given), the `default` system activity only, realised
  ## in full -- what `repro infra` did for a host the registry does not
  ## declare before system scope had host selection, and still does.
  systemPlanTarget(host, toHashSet([DefaultSystemActivity]))

proc activityBodyHasPackages(body: seq[ActivityElement]): bool =
  for el in body:
    case el.kind
    of aekPackageRef:
      return true
    of aekWhenGuard:
      if activityBodyHasPackages(el.guardedBody):
        return true

proc adaptSystemProfile*(p: ProfileIntent;
                         target: SystemPlanTarget): SystemAdaptation =
  ## Build the `SystemProfile` `target` gets from the compiled system
  ## profile `p`: equivalent to what `parseSystemProfile(text)` would return
  ## for the resources that apply on the target.
  ##
  ## Selection (spec ReproOS-Add-On-Mode §8.2, the home rule): a resource
  ## under a runtime predicate (`when linux():`, `when host() == "x":`)
  ## applies where the predicate holds on `target.facts`, and a resource in
  ## `activity <name>:` applies where `target.activities` enables the
  ## activity. Both are decided by ONE walker, the home planner's
  ## `applicableResourceEntries`, so the two scopes cannot disagree.
  ##
  ## Refusals (Core-Invariants.md §Unrecognised Input Is Rejected, Not
  ## Skipped): a declaration system scope does not apply is refused, naming
  ## it, rather than left out -- data files, catalogs, `stow:` claims,
  ## package references in activities, a `hosts:` block (system activities
  ## are selected by the home profile's host registry), a home-scope or
  ## unknown resource kind, a resource of an undeclared activity, and a
  ## target that enables an activity the profile does not declare. For an
  ## add-on target every selected resource is then projected through the
  ## `add-on-debian` profile (`EAddOnOutOfScope` on an invalid field).
  # GM4: data-file rows expand into ACTIVITIES' package references, which
  # system scope does not apply. Ignoring the `data:` section would leave its
  # rows declared but never applied while the run reports success.
  if p.dataFiles.len > 0:
    raise newException(ValueError,
      "system profiles do not read plan-time data files (`data:` declares " &
      p.dataFiles.join(", ") & "); data rows expand into activity package " &
      "references, which only home profiles apply")
  # System profiles carry no package references yet, so there is nothing
  # an imported contribution catalog could reach; accepting the section
  # would make it look effective.
  if p.catalogImports.len > 0:
    raise newException(ValueError,
      "system profiles do not import contribution catalogs (`catalogs:` " &
      "declares " & p.catalogImports.join(", ") & "); catalogs serve " &
      "package references, which only home profiles have")
  # GM11: a `stow:` block claims `stow/` packages, which only a home apply
  # materializes.
  if p.stowScopes.len > 0:
    raise newException(ValueError,
      "system profiles have no `stow/` tree: activity `" &
      p.stowScopes[0].activity & "` claims stow package `" &
      p.stowScopes[0].package & "`; declare `stow:` blocks in the home " &
      "profile")
  # The host registry is the home profile's `hosts:` (Gradual-Nix-To-
  # Reprobuild-Migration.md §Hosts): it says how a host's system is managed
  # (GM10, add-on mode) and which system activities it selects (§8.2). A
  # `hosts:` block in a system profile would be a second registry that
  # nothing reads, so it is refused rather than ignored.
  if p.hostSystems.len > 0 or p.hosts.len > 0:
    var hosts: seq[string]
    for h in p.hosts.keys:
      hosts.add h
    for h in p.hostSystems.keys:
      if h notin hosts:
        hosts.add h
    hosts.sort()
    raise newException(ValueError,
      "a system profile's `hosts:` (" & hosts.join(", ") & ") would be a " &
      "second host registry that nothing reads; declare each host in the " &
      "home profile's `hosts:` registry, which `repro infra plan` / " &
      "`apply` read -- `system: managedElsewhere(...)`, `system: addOn`, or " &
      "`system: {mode: addOn, activities: [...]}` to select system " &
      "activities")
  # An activity's package references are home scope's; the system planner
  # applies resources only, so a package listed in a system activity would
  # look installed and never be.
  var declaredActivities: seq[string]
  for act in p.activities:
    declaredActivities.add act.name
    if activityBodyHasPackages(act.body):
      raise newException(ValueError,
        "system profile activity `" & act.name & "` lists package " &
        "references; the system planner applies only the activity's " &
        "`resources:`. Declare packages in the home profile")
  # The selection must name activities the profile has. `default` is always
  # enabled and needs no `activity default:` block (a profile without one
  # simply has no resources in it).
  var undeclared: seq[string]
  for a in target.activities:
    if a != DefaultSystemActivity and a notin declaredActivities:
      undeclared.add a
  if undeclared.len > 0:
    undeclared.sort()
    raise newException(ValueError,
      "host `" & target.facts.host & "` selects system activit" &
      (if undeclared.len == 1: "y " else: "ies ") & undeclared.join(", ") &
      " (host registry `system:` entry), which the system profile does " &
      "not declare (declared: " &
      (if declaredActivities.len > 0: declaredActivities.join(", ")
       else: "none") & ")")
  var nodes: seq[IntentNode]
  for i, r in p.resources:
    # A resource the system planner does not apply is refused, naming it,
    # rather than left out -- whether or not it is selected on this host:
    # the declaration is misplaced everywhere. The home adapter refuses the
    # converse; both read `resource_scope.resourceScope`.
    case resourceScope(r.kind)
    of rsSystem:
      discard
    of rsHome:
      raise newException(ValueError,
        "system profile resource " & systemResourceLabel(r) & " is " &
        "home-scope: the system planner (`repro infra apply`) does not " &
        "apply it. Declare it in the home profile (`home.nim`, applied by " &
        "`repro home apply`)")
    of rsUnknown:
      raise newException(ValueError,
        "system profile resource " & systemResourceLabel(r) & " has a " &
        "kind that neither the home nor the system planner applies")
    # GM9's rule: an activity-scoped resource names a declared activity; an
    # unknown one would be planned on no host at all.
    if r.activity.len > 0 and r.activity notin declaredActivities:
      raise newException(ValueError,
        "system profile resource " & systemResourceLabel(r) & " belongs " &
        "to activity `" & r.activity & "`, which the profile does not " &
        "declare (declared: " &
        (if declaredActivities.len > 0: declaredActivities.join(", ")
         else: "none") & ")")
    nodes.add guardedBy(r.guard, IntentNode(kind: nkResourceEntry,
      resourceKind: r.kind, resourceAddress: r.address,
      resourceIntentOrdinal: i + 1, resourceActivity: r.activity))
  var selected: seq[ResourceIntent]
  for entry in applicableResourceEntries(nodes, target.facts,
      target.activities):
    selected.add p.resources[entry.resourceIntentOrdinal - 1]
  case target.realisation
  of srFull:
    discard
  of srAddOnDebian:
    result.projection = projectResources(addOnDebianProfile(), selected)
  of srAddOnArch:
    result.projection = projectResources(addOnArchProfile(), selected)
  # The `addOn:` section is carried whatever the target: it is what the
  # text form's `addOn { ... }` stanza renders, and the add-on apply is what
  # gives it meaning. Each prefix is validated as the text parser would.
  if p.addOn.declared:
    result.profile.addOn.declared = true
    for prefix in p.addOn.managedEtcPrefixes:
      let problem = managedPrefixError(prefix)
      if problem.len > 0:
        raise newException(ValueError, "addOn: " & problem)
      if prefix notin result.profile.addOn.managedEtcPrefixes:
        result.profile.addOn.managedEtcPrefixes.add prefix
    if p.addOn.confirmTimeoutSec != 0:
      if p.addOn.confirmTimeoutSec notin 1 .. MaxConfirmTimeoutSec:
        raise newException(ValueError, "addOn: confirmTimeout " &
          $p.addOn.confirmTimeoutSec & " must be between 1 and " &
          $MaxConfirmTimeoutSec & " seconds")
      result.profile.addOn.confirmTimeoutSec = p.addOn.confirmTimeoutSec
    if p.addOn.omarchyAccount.len > 0:
      let problem = omarchyAccountNameError(p.addOn.omarchyAccount)
      if problem.len > 0:
        raise newException(ValueError, "addOn: " & problem)
      result.profile.addOn.omarchyAccount = p.addOn.omarchyAccount
    if p.addOn.rootSnapshot.len > 0:
      let problem = rootSnapshotValueError("\"" & p.addOn.rootSnapshot & "\"")
      if problem.len > 0:
        raise newException(ValueError, "addOn: " & problem)
      result.profile.addOn.rootSnapshot =
        parseRootSnapshotSetting("\"" & p.addOn.rootSnapshot & "\"")
      result.profile.addOn.rootSnapshotDeclared = true
    if p.addOn.networkGuardDeclared:
      # Rendered and parsed as the text form's stanza, so a compiled
      # profile is held to exactly the hand-written one's rules (§8.5).
      var body = ""
      if p.addOn.networkGuardTimeoutSec > 0:
        body.add("timeout = " & $p.addOn.networkGuardTimeoutSec & "\n")
      var keep, oob: seq[string]
      for k in p.addOn.networkGuardKeep: keep.add(quoteSystemValue(k))
      for l in p.addOn.networkGuardOutOfBand: oob.add(quoteSystemValue(l))
      body.add("keep = [" & keep.join(", ") & "]\n")
      body.add("outOfBand = [" & oob.join(", ") & "]\n")
      try:
        result.profile.addOn.networkGuard = parseNetworkGuardStanza(body)
      except ESystemProfileInvalid as e:
        raise newException(ValueError, "addOn: " & e.msg)
  for r in selected:
    if r.kind == SecretFileStanzaTag:
      # A declaration, not a resource (`SecretFileDecl`): it is carried
      # beside the resources, as the text form's stanza is.
      let d = SecretFileDecl(service: fieldString(r, "service"),
                             name: fieldString(r, "name"))
      for (what, v) in [("service", d.service), ("name", d.name)]:
        if not isSafeSecretComponent(v):
          raise newException(ValueError, SecretFileStanzaTag & " " & what &
            " '" & v & "' must be one path segment of letters, digits, " &
            "'.', '-' or '_', at most 64 bytes, not starting with '.'")
      result.profile.secretFiles.add(d)
      continue
    result.profile.resources.add(buildSystemResource(r))
  # The add-on realisation's default hardening (spec §10.1): the same
  # default the add-on's own parse applies (`parseSystemProfile(...,
  # addOnDefaults = true)`), so the canonical text a producer compiles for
  # an add-on host names the floor explicitly.
  if target.realisation in {srAddOnDebian, srAddOnArch}:
    applyAddOnServiceFloor(result.profile)
  # Same cross-resource refusal as the text path (`parseSystemProfile`).
  checkUnitStateConflicts(result.profile.resources)
  checkPasswdPrimaryGroups(result.profile.resources)
  checkPasswdMembershipOwners(result.profile.resources)
  checkSecretDeclarations(result.profile)
  checkStateDirectories(result.profile)

proc profileIntentToSystemProfile*(p: ProfileIntent;
                                   target: SystemPlanTarget): SystemProfile =
  ## The resources `target` gets (`adaptSystemProfile`), without the
  ## projection report.
  adaptSystemProfile(p, target).profile

proc profileIntentToSystemProfile*(p: ProfileIntent): SystemProfile =
  ## The resources the running machine gets when no host registry selects
  ## anything (`defaultSystemPlanTarget`): runtime predicates evaluated for
  ## this machine, the `default` system activity only, realised in full.
  profileIntentToSystemProfile(p, defaultSystemPlanTarget())

# ---------------------------------------------------------------------------
# `SystemProfile -> text` round-tripper.
#
# Phase D wires the compile-then-adapt path into `repro infra apply`. The
# infra library's public entry points (`runInfraApply`, `producePlan`,
# `detectStaleResources`, `plannedOperationsFor`, every rollback hook)
# all take `profileText: string` and reparse it internally via
# `parseSystemProfile`. To minimise the touch surface of Phase D, the
# CLI re-emits a CANONICAL text representation of the adapted profile
# and feeds THAT down — `parseSystemProfile` of the rendered text is
# equal to the adapted `SystemProfile` by construction.
#
# This is NOT a general-purpose serializer; the rendering is just
# correct enough to round-trip every `SystemResource` field the M69
# parser reads. Comments, ordering of unrelated fields, and exact
# whitespace are not preserved (they have no semantic meaning).
# ---------------------------------------------------------------------------

# Values are quoted with `repro_infra`'s `quoteSystemValue`, the format's
# one encoder: verbatim, with a `"` doubled. Every string a profile can hold
# round-trips through it, so YAML, udev rules, unit files with quoted
# `Environment=` values and shell scripts can be declared inline. (It used
# to raise on any embedded `"`, which forced such content out of the
# profile and onto a side channel.)

proc renderListLiteral(items: openArray[string]): string =
  result = "["
  for i, item in items:
    if i > 0:
      result.add(", ")
    result.add(quoteSystemValue(item))
  result.add(']')

proc renderDependsOnLiteral(deps: openArray[ResourceDependency]): string =
  result = "["
  for i, d in deps:
    if i > 0:
      result.add(", ")
    result.add(quoteSystemValue(d.kind & ":" & d.name))
  result.add(']')

proc appendStanza(buf: var string; kindTag: string;
                  pairs: seq[(string, string)];
                  deps: openArray[ResourceDependency]) =
  buf.add(kindTag)
  buf.add(" {\n")
  for (k, v) in pairs:
    buf.add("  ")
    buf.add(k)
    buf.add(" = ")
    buf.add(v)
    buf.add('\n')
  if deps.len > 0:
    buf.add("  depends_on = ")
    buf.add(renderDependsOnLiteral(deps))
    buf.add('\n')
  buf.add("}\n\n")

proc renderSystemProfileToText*(sp: SystemProfile): string =
  ## Serialize a `SystemProfile` into the canonical declarative text
  ## that `parseSystemProfile` consumes. The result is the SAME profile
  ## by structural equality: `parseSystemProfile(renderSystemProfileToText(sp))`
  ## produces a `SystemProfile` byte-equal to `sp`. Used by the Phase D
  ## `repro infra apply` integration to feed the existing
  ## `runInfraApply(text, opts)` lib entry point with the
  ## compile-then-adapt output without restructuring the infra lib API.
  # The profile-wide `addOn` stanza first, as `parseSystemProfile` reads it
  # anywhere and the editor's renderer puts it first too.
  if sp.addOn.declared:
    result.add(AddOnStanzaTag & " {\n  managedEtcPrefixes = " &
      renderListLiteral(sp.addOn.managedEtcPrefixes) & "\n" &
      (if sp.addOn.confirmTimeoutSec > 0:
         "  confirmTimeout = " & $sp.addOn.confirmTimeoutSec & "\n"
       else: "") &
      (if sp.addOn.omarchyAccount.len > 0:
         "  omarchyAccount = " & quoteSystemValue(sp.addOn.omarchyAccount) &
           "\n"
       else: "") &
      (if sp.addOn.rootSnapshotDeclared:
         "  rootSnapshot = " & quoteSystemValue($sp.addOn.rootSnapshot) & "\n"
       else: "") &
      (block:
        var g = ""
        for line in renderNetworkGuardStanza(sp.addOn.networkGuard):
          g.add(line & "\n")
        g) & "}\n\n")
  # The secrets the profile declares (`secrets.secretFile`), each once and
  # in profile order: they are not resources, but a unit's `credentials`
  # must name one, and the apply materialises exactly these (spec
  # ReproOS-Add-On-Mode §10.3). Leaving them out of the text would make a
  # compiled profile lose every secret its units load.
  for d in sp.secretFiles:
    result.add(SecretFileStanzaTag & " {\n  service = " &
      quoteSystemValue(d.service) & "\n  name = " & quoteSystemValue(d.name) &
      "\n}\n\n")
  for r in sp.resources:
    var pairs: seq[(string, string)] = @[]
    case r.kind
    of srkWindowsRegistryValue:
      pairs.add(("key", quoteSystemValue(r.regKey)))
      pairs.add(("name", quoteSystemValue(r.regName)))
      pairs.add(("kind", quoteSystemValue($r.regValueKind)))
      pairs.add(("value", quoteSystemValue(r.regValueLiteral)))
    of srkWindowsOptionalFeature:
      pairs.add(("name", quoteSystemValue(r.featureName)))
      pairs.add(("enabled", (if r.featureEnabled: "true" else: "false")))
    of srkWindowsCapability:
      pairs.add(("name", quoteSystemValue(r.capabilityName)))
      pairs.add(("installed",
        (if r.capabilityInstalled: "true" else: "false")))
    of srkWindowsService:
      pairs.add(("name", quoteSystemValue(r.serviceName)))
      pairs.add(("startType", quoteSystemValue(r.serviceStartType)))
      pairs.add(("state",
        quoteSystemValue(if r.serviceRunning: "running" else: "stopped")))
      # Windows-System-Resources Phase B: emit the four new optional
      # fields ONLY when set. A profile that omits them re-renders
      # with NO `displayName` / `binPath` / `recoveryActions` /
      # `recoveryResetSeconds` lines — backward-compat with the
      # pre-Phase-B canonical text.
      if r.serviceDisplayName.len > 0:
        pairs.add(("displayName", quoteSystemValue(r.serviceDisplayName)))
      if r.serviceBinPath.len > 0:
        pairs.add(("binPath", quoteSystemValue(r.serviceBinPath)))
      if r.serviceRecoveryActions.len > 0:
        var tokens = newSeq[string]()
        for slot in r.serviceRecoveryActions:
          tokens.add(windowsServiceRecoveryActionToken(slot.action) &
                     ":" & $slot.delayMs)
        pairs.add(("recoveryActions", renderListLiteral(tokens)))
      if r.serviceRecoveryResetSeconds > 0:
        pairs.add(("recoveryResetSeconds",
          $r.serviceRecoveryResetSeconds))
    of srkWindowsScheduledTask:
      # Windows-System-Resources Phase C: canonical text rendering.
      # Mirrors the field-emission rule the template + the SystemResource
      # parser agree on; back-compat-shaped optional fields stay
      # byte-identical on omission.
      pairs.add(("taskName", quoteSystemValue(r.wstTaskName)))
      pairs.add(("executable", quoteSystemValue(r.wstExecutable)))
      if r.wstArguments.len > 0:
        pairs.add(("arguments", renderListLiteral(r.wstArguments)))
      if r.wstWorkingDirectory.len > 0:
        pairs.add(("workingDirectory",
          quoteSystemValue(r.wstWorkingDirectory)))
      pairs.add(("runAsUser", quoteSystemValue(r.wstRunAsUser)))
      pairs.add(("runWithHighestPrivileges",
        (if r.wstRunWithHighestPrivileges: "true" else: "false")))
      pairs.add(("schedule",
        renderListLiteral(@[encodeScheduledTaskScheduleSpec(r.wstSchedule)])))
      pairs.add(("enabled",
        (if r.wstEnabled: "true" else: "false")))
    of srkWindowsVsInstaller:
      pairs.add(("edition", quoteSystemValue(r.vsEdition)))
      pairs.add(("channel", quoteSystemValue(r.vsChannel)))
      if r.vsInstallPath.len > 0:
        pairs.add(("installPath", quoteSystemValue(r.vsInstallPath)))
      pairs.add(("workloads", renderListLiteral(r.vsWorkloads)))
      pairs.add(("components", renderListLiteral(r.vsComponents)))
      pairs.add(("strict", (if r.vsStrict: "true" else: "false")))
    of srkWindowsFirewallRule:
      pairs.add(("name", quoteSystemValue(r.fwName)))
      if r.fwDisplayName.len > 0:
        pairs.add(("displayName", quoteSystemValue(r.fwDisplayName)))
      pairs.add(("protocol", quoteSystemValue(r.fwProtocol)))
      pairs.add(("direction", quoteSystemValue(r.fwDirection)))
      pairs.add(("action", quoteSystemValue(r.fwAction)))
      if r.fwLocalPort.len > 0:
        pairs.add(("localPort", quoteSystemValue(r.fwLocalPort)))
      pairs.add(("enabled", (if r.fwEnabled: "true" else: "false")))
    of srkWindowsAcl:
      pairs.add(("path", quoteSystemValue(r.aclPath)))
      if r.aclOwner.len > 0:
        pairs.add(("owner", quoteSystemValue(r.aclOwner)))
      pairs.add(("accessControlEntries", renderListLiteral(r.aclEntries)))
      if r.aclInheritanceMode.len > 0 and
         r.aclInheritanceMode != "enabled":
        pairs.add(("inheritanceMode",
          quoteSystemValue(r.aclInheritanceMode)))
    of srkMacosSystemDefault:
      pairs.add(("domain", quoteSystemValue(r.sdDomain)))
      pairs.add(("key", quoteSystemValue(r.sdKey)))
      pairs.add(("type", quoteSystemValue(r.sdValueType)))
      pairs.add(("value", quoteSystemValue(r.sdValueLiteral)))
      if r.sdRestartTarget.len > 0:
        pairs.add(("restartTarget", quoteSystemValue(r.sdRestartTarget)))
    of srkSystemdSystemUnit:
      pairs.add(("name", quoteSystemValue(r.suName)))
      pairs.add(("content", quoteSystemValue(r.suContent)))
      pairs.add(("enabled", (if r.suEnabled: "true" else: "false")))
      if r.suAptClosureLock.len > 0:
        pairs.add(("aptClosureLock", quoteSystemValue(r.suAptClosureLock)))
      if r.suRestartHeld:
        pairs.add(("restartIfChanged", "false"))
      if r.suCollision.len > 0:
        pairs.add(("collision", quoteSystemValue(r.suCollision)))
      if r.suDropInName.len > 0:
        pairs.add(("dropInName", quoteSystemValue(r.suDropInName)))
      if r.suStopHeld:
        pairs.add(("stopOnRemoval", "false"))
      if r.suReloadIfChanged:
        pairs.add(("reloadIfChanged", "true"))
      if r.suExclusive:
        pairs.add(("exclusive", "true"))
      if r.suHealthCheck.len > 0:
        pairs.add(("healthCheck", quoteSystemValue(r.suHealthCheck)))
      if r.suCredentials.len > 0:
        pairs.add(("credentials", renderListLiteral(r.suCredentials)))
      if r.suHardening.len > 0:
        pairs.add(("hardening", quoteSystemValue(r.suHardening)))
      if r.suFloorExceptions.len > 0:
        pairs.add(("floorExceptions", renderListLiteral(r.suFloorExceptions)))
      if r.suStateDirectories.len > 0:
        pairs.add(("stateDirectories",
          renderListLiteral(stateDirectoryEntries(r))))
    of srkLaunchdSystemDaemon:
      pairs.add(("label", quoteSystemValue(r.sdaLabel)))
      pairs.add(("programArgs", renderListLiteral(r.sdaProgramArgs)))
      pairs.add(("runAtLoad",
        (if r.sdaRunAtLoad: "true" else: "false")))
    of srkFsSystemFile:
      pairs.add(("path", quoteSystemValue(r.sfPath)))
      pairs.add(("content", quoteSystemValue(r.sfContent)))
      # External-source fields (Windows-System-Resources Phase A): emit
      # only when present, mirroring the template + ACL-fields pattern.
      # A profile that uses inline content alone re-renders with NO
      # `sourceUrl` / `sha256` / `sourceLocal` lines — backward-compat
      # with the pre-Phase-A canonical text.
      if r.sfSourceUrl.len > 0:
        pairs.add(("sourceUrl", quoteSystemValue(r.sfSourceUrl)))
      if r.sfSha256.len > 0:
        pairs.add(("sha256", quoteSystemValue(r.sfSha256)))
      if r.sfSourceLocal.len > 0:
        pairs.add(("sourceLocal", quoteSystemValue(r.sfSourceLocal)))
      if r.sfCollision.len > 0:
        pairs.add(("collision", quoteSystemValue(r.sfCollision)))
      # How the file is held: only when declared, so an undeclared file
      # renders exactly as before the fields existed.
      if r.sfMode.len > 0:
        pairs.add(("mode", quoteSystemValue(r.sfMode)))
      if r.sfGroup.len > 0:
        pairs.add(("group", quoteSystemValue(r.sfGroup)))
      if r.sfForm.len > 0:
        pairs.add(("form", quoteSystemValue(r.sfForm)))
    of srkFsSystemDirectory:
      pairs.add(("path", quoteSystemValue(r.dirPath)))
      if r.dirAclPresent:
        if r.dirAclOwner.len > 0:
          pairs.add(("aclOwner", quoteSystemValue(r.dirAclOwner)))
        pairs.add(("aclEntries", renderListLiteral(r.dirAclEntries)))
        if r.dirAclInheritance.len > 0:
          pairs.add(("aclInheritance",
            quoteSystemValue(r.dirAclInheritance)))
    of srkEnvSystemVariable:
      pairs.add(("name", quoteSystemValue(r.evName)))
      pairs.add(("contribute", renderListLiteral(r.evContribution)))
      pairs.add(("isPathList",
        (if r.evIsPathList: "true" else: "false")))
    of srkPasswdUser:
      pairs.add(("name", quoteSystemValue(r.puName)))
      if r.puHome.len > 0:
        pairs.add(("home", quoteSystemValue(r.puHome)))
      if r.puShell.len > 0:
        pairs.add(("shell", quoteSystemValue(r.puShell)))
      pairs.add(("groups", renderListLiteral(r.puGroups)))
    of srkOsTimezone:
      pairs.add(("tz", quoteSystemValue(r.tzIana)))
    of srkOsHostname:
      pairs.add(("hostname", quoteSystemValue(r.hostnameName)))
    of srkLinuxSysctl:
      pairs.add(("key", quoteSystemValue(r.sysctlKey)))
      pairs.add(("value", quoteSystemValue(r.sysctlValue)))
      if r.sysctlFilename.len > 0:
        pairs.add(("filename", quoteSystemValue(r.sysctlFilename)))
    of srkLinuxUdevRule:
      pairs.add(("name", quoteSystemValue(r.udevName)))
      pairs.add(("content", quoteSystemValue(r.udevContent)))
    of srkLinuxPolkitRule:
      pairs.add(("name", quoteSystemValue(r.polkitName)))
      pairs.add(("content", quoteSystemValue(r.polkitContent)))
    of srkLinuxTmpfilesRule:
      pairs.add(("name", quoteSystemValue(r.tmpfilesName)))
      pairs.add(("content", quoteSystemValue(r.tmpfilesContent)))
      pairs.add(("applyNow",
        (if r.tmpfilesApplyNow: "true" else: "false")))
    of srkLinuxSudoersRule:
      pairs.add(("name", quoteSystemValue(r.sudoersName)))
      pairs.add(("content", quoteSystemValue(r.sudoersContent)))
    of srkPasswdGroup:
      pairs.add(("name", quoteSystemValue(r.pgName)))
      if r.pgGid.len > 0:
        pairs.add(("gid", quoteSystemValue(r.pgGid)))
      pairs.add(("members", renderListLiteral(r.pgMembers)))
    of srkLinuxNixDaemonSetting:
      pairs.add(("key", quoteSystemValue(r.nixKey)))
      pairs.add(("value", quoteSystemValue(r.nixValue)))
      if r.nixFilename.len > 0:
        pairs.add(("filename", quoteSystemValue(r.nixFilename)))
    of srkSystemdSystemTimer:
      pairs.add(("name", quoteSystemValue(r.stName)))
      pairs.add(("content", quoteSystemValue(r.stContent)))
      pairs.add(("enabled", (if r.stEnabled: "true" else: "false")))
      pairs.add(("state",
        quoteSystemValue(if r.stRunning: "Running" else: "Stopped")))
    of srkLinuxFirewallRule:
      pairs.add(("chain", quoteSystemValue(r.lfwChain)))
      pairs.add(("name", quoteSystemValue(r.lfwName)))
      pairs.add(("protocol", quoteSystemValue(r.lfwProtocol)))
      pairs.add(("direction", quoteSystemValue(r.lfwDirection)))
      if r.lfwLocalPort.len > 0:
        pairs.add(("localPort", quoteSystemValue(r.lfwLocalPort)))
      pairs.add(("action", quoteSystemValue(r.lfwAction)))
    of srkLinuxNixosSystemModule:
      pairs.add(("name", quoteSystemValue(r.nixosModuleName)))
      pairs.add(("content", quoteSystemValue(r.nixosModuleContent)))
    of srkMacosDarwinSystemModule:
      pairs.add(("name", quoteSystemValue(r.darwinModuleName)))
      pairs.add(("content", quoteSystemValue(r.darwinModuleContent)))
    of srkLinuxDpkgDiversion:
      pairs.add(("path", quoteSystemValue(r.ddPath)))
    of srkSystemdUnitState:
      pairs.add(("name", quoteSystemValue(r.usName)))
      pairs.add(("enabled", (if r.usEnabled: "true" else: "false")))
      pairs.add(("state",
        quoteSystemValue(if r.usRunning: "Running" else: "Stopped")))
    of srkLinuxAddOnTool:
      pairs.add(("command", quoteSystemValue(r.atCommand)))
      pairs.add(("aptClosureLock", quoteSystemValue(r.atAptClosureLock)))
      pairs.add(("program", quoteSystemValue(r.atProgram)))
    of srkSystemdSystemDropIn:
      pairs.add(("unit", quoteSystemValue(r.diUnit)))
      pairs.add(("name", quoteSystemValue(r.diName)))
      pairs.add(("content", quoteSystemValue(r.diContent)))
      if r.diRestartHeld:
        pairs.add(("restartIfChanged", "false"))
    of srkLinuxSysusersEntry:
      pairs.add(("name", quoteSystemValue(r.seName)))
      pairs.add(("kind", quoteSystemValue(
        if r.seKind.len > 0: r.seKind else: "user")))
      if r.seId.len > 0:
        pairs.add(("id", quoteSystemValue(r.seId)))
      if r.seDescription.len > 0:
        pairs.add(("description", quoteSystemValue(r.seDescription)))
      if r.seHome.len > 0:
        pairs.add(("home", quoteSystemValue(r.seHome)))
      if r.seShell.len > 0:
        pairs.add(("shell", quoteSystemValue(r.seShell)))
    of srkLinuxNetworkLink:
      pairs.add(("name", quoteSystemValue(r.nlName)))
      pairs.add(("kind", quoteSystemValue(r.nlKind)))
      if r.nlParentMac.len > 0:
        pairs.add(("parentMac", quoteSystemValue(r.nlParentMac)))
      pairs.add(("addresses", renderListLiteral(r.nlAddresses)))
      if r.nlDnsServers.len > 0:
        pairs.add(("dnsServers", renderListLiteral(r.nlDnsServers)))
      if r.nlDnsDomains.len > 0:
        pairs.add(("dnsDomains", renderListLiteral(r.nlDnsDomains)))
      # What §4.5 refuses is carried, so the add-on's plan refuses it by
      # name rather than the profile losing it on the way.
      for (f, v) in r.nlUndeclarable:
        # (A server with no routing domain is re-derived from dnsServers.)
        if f != "globalDnsServers":
          pairs.add((f, quoteSystemValue(v)))
    of srkLinuxFhsSandbox:
      pairs.add(("binPath", quoteSystemValue(r.fsbBinPath)))
      pairs.add(("fhsTrees", renderListLiteral(r.fsbFhsTreeRoots)))
      if r.fsbArgv.len > 0:
        pairs.add(("argv", renderListLiteral(r.fsbArgv)))
    pairs.add(("address", quoteSystemValue(r.address)))
    appendStanza(result, $r.kind, pairs, r.dependsOn)
