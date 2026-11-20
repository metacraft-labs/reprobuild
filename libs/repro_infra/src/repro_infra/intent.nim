## Formatting-preserving structural editor for the system-scope
## intent layer (`system.nim`) — M69 Phase B.
##
## The `repro system add` / `repro system remove` commands edit
## `system.nim` THROUGH this editor; they never string-munge the file.
##
## ## Why a parallel editor (and not the M60 `repro_home_intent` one)
##
## The M60 home-scope structural editor is built for `home.nim`'s
## structure: a `profile <name>:` root, indentation-nested `activity`
## blocks, `config:` / `hosts:` / `resources:` sub-blocks, and bare
## package-reference lines. `system.nim` (Phase A's `profile.nim`
## format) is structurally unrelated — a FLAT list of
## `kind { key = value ... }` brace stanzas, no profile root, no
## activities, no indentation-based nesting. The home editor's IR
## (`nkActivity`, `nkCondBlock`, `nkPackageRef`, …) has no node that
## maps onto a system-scope brace stanza. Reuse would mean bending the
## home IR into a shape it was not designed for; a small parallel
## editor on Phase A's own `profile.nim` parser is the honest choice.
##
## ## Round-trip invariant
##
## `addResource(p, …)` followed by `removeResource(p, address)` against
## a file that did not previously contain `address` produces a file
## byte-identical to the original — including comments, blank lines,
## the detected line ending, and the trailing-newline flag.
##
## ## Insertion-position rule
##
## A new stanza is appended at the END of the file, after the last
## non-blank/non-comment line and BEFORE any trailing blank/comment
## lines (so a file-footer comment stays at the foot). Insertion order
## is deterministic and reversible by `removeResource`.

import std/[os, strutils]
from repro_core/paths import extendedPath

import repro_elevation

import ./errors
import ./profile

type
  SystemIntentDoc* = object
    ## A loaded `system.nim`, kept as its raw lines so an edit
    ## preserves every byte the editor does not touch.
    path*: string
    lines*: seq[string]
    lineEnding*: string                ## "\n" or "\r\n"
    hasTrailingNewline*: bool

  StanzaSpan* = object
    ## The line range one resource stanza occupies in the document
    ## (0-based, inclusive). `leadingComments` is the count of
    ## comment / blank lines immediately above the stanza head that
    ## "belong" to it — they are removed together with the stanza so
    ## a remove is a clean inverse of an add.
    address*: string
    kindTag*: string
    startLine*: int                    ## the `kind {` head line
    endLine*: int                      ## the `}` line
    leadingBlankComments*: int

# ---------------------------------------------------------------------------
# Load / save.
# ---------------------------------------------------------------------------

proc detectLineEnding(raw: string): string =
  ## The document's line ending is decided by its FIRST line only. A value
  ## may legitimately hold the other ending (a CRLF `caches.conf` in an LF
  ## profile, or the reverse), and deciding from anywhere in the file made
  ## `lines` split on an ending that occurs inside a value, so the editor's
  ## line numbers no longer matched the parser's and an edit spliced the
  ## wrong lines (or indexed past the end).
  let nl = raw.find('\n')
  if nl > 0 and raw[nl - 1] == '\r': "\r\n" else: "\n"

proc loadSystemIntent*(path: string): SystemIntentDoc =
  ## Load `system.nim` into the editor document. Raises
  ## `ESystemProfileInvalid` (via `parseSystemProfile`'s validation,
  ## called by the editor's lookups) only when an edit needs a parsed
  ## view; the bare load just splits lines.
  if not fileExists(extendedPath(path)):
    raiseSystemProfileInvalid("no system profile at " & path)
  let raw = readFile(extendedPath(path))
  result.path = path
  result.lineEnding = detectLineEnding(raw)
  result.hasTrailingNewline = raw.len > 0 and
    (raw[^1] == '\n')
  # Split on the detected ending; normalize so each `lines` element is
  # ending-free.
  var body = raw
  if result.hasTrailingNewline:
    # Drop exactly one trailing newline (and its \r) so the split does
    # not yield a spurious empty final element.
    body.setLen(body.len - 1)
    if body.len > 0 and body[^1] == '\r':
      body.setLen(body.len - 1)
  for ln in body.split(result.lineEnding):
    result.lines.add(ln)
  if raw.len == 0:
    result.lines = @[]

proc serialize*(doc: SystemIntentDoc): string =
  ## Reassemble the document, preserving the detected line ending and
  ## the trailing-newline flag.
  for i, line in doc.lines:
    if i > 0:
      result.add(doc.lineEnding)
    result.add(line)
  if doc.hasTrailingNewline:
    result.add(doc.lineEnding)

proc writeSystemIntent*(doc: SystemIntentDoc) =
  ## Atomically write the document back: write a sibling `.tmp` and
  ## `moveFile` over the original.
  let payload = serialize(doc)
  let tmp = doc.path & ".tmp"
  writeFile(extendedPath(tmp), payload)
  if fileExists(extendedPath(doc.path)):
    removeFile(extendedPath(doc.path))
  moveFile(extendedPath(tmp), extendedPath(doc.path))

# ---------------------------------------------------------------------------
# Stanza discovery. The editor re-derives stanza spans from the raw
# lines by a brace walk that mirrors `profile.parseSystemProfile`'s
# brace walk — so the editor and the parser agree on stanza bounds.
# ---------------------------------------------------------------------------

proc lineIsBlankOrComment(s: string): bool =
  let t = s.strip()
  t.len == 0 or t.startsWith("#")

proc stanzaSpans*(doc: SystemIntentDoc): seq[StanzaSpan] =
  ## Walk the document and return one `StanzaSpan` per resource stanza,
  ## in file order. The `address` is the parsed resource's address
  ## (the parser's `realWorldIdentity` default, or an explicit
  ## `address = "..."` field). A structurally-invalid file raises
  ## `ESystemProfileInvalid` via `parseSystemProfile`.
  let text = serialize(doc)
  let profile = parseSystemProfile(text)
  # Stanza bounds come from the parser's own quote-aware brace walk. A
  # line-by-line search for `{` / `}` (what this used to do) ended a
  # stanza at the first `}` of a multi-line value, such as a unit file or
  # a polkit rule, and then removed or spliced the wrong lines.
  # Lines are counted by the DOCUMENT's ending, the one `lines` was split
  # on, so an ending of the other kind inside a value is value text to both.
  let spans = systemProfileStanzaLineSpans(text, doc.lineEnding)
  for resIdx, span in spans:
    let headLine = span.startLine
    let closeLine = span.endLine
    # Count the leading blank/comment lines that belong to this stanza
    # (contiguous run directly above the head).
    var lead = 0
    var j = headLine - 1
    while j >= 0 and lineIsBlankOrComment(doc.lines[j]):
      inc lead
      dec j
    if resIdx < profile.resources.len:
      result.add(StanzaSpan(
        address: profile.resources[resIdx].address,
        kindTag: $profile.resources[resIdx].kind,
        startLine: headLine,
        endLine: closeLine,
        leadingBlankComments: lead))

proc findStanza*(doc: SystemIntentDoc; address: string):
    int =
  ## Index into `stanzaSpans(doc)` of the stanza whose `address`
  ## matches, or -1.
  let spans = stanzaSpans(doc)
  for idx, s in spans:
    if s.address == address:
      return idx
  return -1

# ---------------------------------------------------------------------------
# Stanza rendering. A new stanza is rendered in the canonical
# multi-line form so a hand-author and the editor produce the same
# shape; the rendering is deterministic.
# ---------------------------------------------------------------------------

proc renderScalar(value: string): string =
  ## Render a scalar field value. A bool literal passes through
  ## unquoted; everything else goes through the format's one encoder,
  ## `profile.quoteSystemValue`: verbatim between double quotes, with a
  ## `"` written as `""` and nothing else escaped (a Windows path like
  ## `HKLM\SOFTWARE\...` keeps its single backslashes).
  case value.toLowerAscii()
  of "true", "false": value
  else: quoteSystemValue(value)

proc renderList(items: seq[string]): string =
  ## Render a `[a, b]` list literal. Each element is quoted.
  if items.len == 0:
    return "[]"
  result = "[\n"
  for i, it in items:
    result.add("    " & renderScalar(it))
    if i < items.len - 1:
      result.add(",")
    result.add("\n")
  result.add("  ]")

proc renderStanza*(r: SystemResource): seq[string] =
  ## Render a `SystemResource` to its canonical multi-line stanza
  ## lines (ending-free). The field order is fixed per kind so the
  ## rendering is deterministic and a round-trip is byte-stable.
  result.add($r.kind & " {")
  case r.kind
  of srkWindowsRegistryValue:
    result.add("  key = " & renderScalar(r.regKey))
    if r.regName.len > 0:
      result.add("  name = " & renderScalar(r.regName))
    result.add("  kind = " & $r.regValueKind)
    result.add("  value = " & renderScalar(r.regValueLiteral))
  of srkWindowsOptionalFeature:
    result.add("  name = " & renderScalar(r.featureName))
    if not r.featureEnabled:
      result.add("  enabled = false")
  of srkWindowsCapability:
    result.add("  name = " & renderScalar(r.capabilityName))
    if not r.capabilityInstalled:
      result.add("  installed = false")
  of srkWindowsService:
    result.add("  name = " & renderScalar(r.serviceName))
    result.add("  startType = " & r.serviceStartType)
    result.add("  state = " & (if r.serviceRunning: "Running" else: "Stopped"))
    # Windows-System-Resources Phase B: emit the four new fields ONLY
    # when set so a stanza that doesn't use them round-trips byte-
    # identically with the legacy three-field rendering.
    if r.serviceDisplayName.len > 0:
      result.add("  displayName = " & renderScalar(r.serviceDisplayName))
    if r.serviceBinPath.len > 0:
      result.add("  binPath = " & renderScalar(r.serviceBinPath))
    if r.serviceRecoveryActions.len > 0:
      var tokens = newSeq[string]()
      for slot in r.serviceRecoveryActions:
        tokens.add(windowsServiceRecoveryActionToken(slot.action) &
                   ":" & $slot.delayMs)
      result.add("  recoveryActions = " & renderList(tokens))
    if r.serviceRecoveryResetSeconds > 0:
      result.add("  recoveryResetSeconds = " &
        $r.serviceRecoveryResetSeconds)
  of srkWindowsScheduledTask:
    # Windows-System-Resources Phase C: render the canonical multi-line
    # shape — required fields first (taskName, executable, schedule),
    # optional fields only when non-default. The same shape
    # `parseSystemProfile` reads; a round-trip is byte-stable for the
    # core shape (operator-supplied optional fields stay byte-identical
    # on omission, exactly like Phase B's recoveryActions).
    result.add("  taskName = " & renderScalar(r.wstTaskName))
    result.add("  executable = " & renderScalar(r.wstExecutable))
    if r.wstArguments.len > 0:
      result.add("  arguments = " & renderList(r.wstArguments))
    if r.wstWorkingDirectory.len > 0:
      result.add("  workingDirectory = " &
        renderScalar(r.wstWorkingDirectory))
    if r.wstRunAsUser.len > 0 and r.wstRunAsUser != "SYSTEM":
      result.add("  runAsUser = " & renderScalar(r.wstRunAsUser))
    # `runWithHighestPrivileges` default depends on principal (true
    # for SYSTEM, false otherwise). Emit only when it deviates from
    # the principal-default so a back-compat-shaped stanza stays
    # byte-identical.
    let highestDefault = r.wstRunAsUser == "SYSTEM" or
      r.wstRunAsUser.len == 0
    if r.wstRunWithHighestPrivileges != highestDefault:
      result.add("  runWithHighestPrivileges = " &
        (if r.wstRunWithHighestPrivileges: "true" else: "false"))
    result.add("  schedule = " &
      renderList(@[encodeScheduledTaskScheduleSpec(r.wstSchedule)]))
    if not r.wstEnabled:
      result.add("  enabled = false")
  of srkWindowsVsInstaller:
    result.add("  edition = " & renderScalar(r.vsEdition))
    result.add("  channel = " & renderScalar(r.vsChannel))
    if r.vsInstallPath.len > 0:
      result.add("  installPath = " & renderScalar(r.vsInstallPath))
    if r.vsWorkloads.len > 0:
      result.add("  workloads = " & renderList(r.vsWorkloads))
    if r.vsComponents.len > 0:
      result.add("  components = " & renderList(r.vsComponents))
    if r.vsStrict:
      result.add("  strict = true")
  of srkWindowsFirewallRule:
    result.add("  name = " & renderScalar(r.fwName))
    if r.fwDisplayName.len > 0:
      result.add("  displayName = " & renderScalar(r.fwDisplayName))
    result.add("  protocol = " & r.fwProtocol)
    result.add("  direction = " & r.fwDirection)
    result.add("  action = " & r.fwAction)
    if r.fwLocalPort.len > 0:
      result.add("  localPort = " & renderScalar(r.fwLocalPort))
    if not r.fwEnabled:
      result.add("  enabled = false")
  of srkWindowsAcl:
    result.add("  path = " & renderScalar(r.aclPath))
    if r.aclOwner.len > 0:
      result.add("  owner = " & renderScalar(r.aclOwner))
    result.add("  accessControlEntries = " & renderList(r.aclEntries))
    if r.aclInheritanceMode.len > 0 and
       r.aclInheritanceMode != "enabled":
      result.add("  inheritanceMode = " & renderScalar(r.aclInheritanceMode))
  of srkMacosSystemDefault:
    result.add("  domain = " & renderScalar(r.sdDomain))
    result.add("  key = " & renderScalar(r.sdKey))
    if r.sdValueType.len > 0 and r.sdValueType != "-string":
      result.add("  type = " & renderScalar(r.sdValueType))
    if r.sdValueLiteral.len > 0:
      result.add("  value = " & renderScalar(r.sdValueLiteral))
    if r.sdRestartTarget.len > 0:
      result.add("  restartTarget = " & renderScalar(r.sdRestartTarget))
  of srkSystemdSystemUnit:
    result.add("  name = " & renderScalar(r.suName))
    result.add("  content = " & renderScalar(r.suContent))
    if not r.suEnabled:
      result.add("  enabled = false")
    if r.suAptClosureLock.len > 0:
      result.add("  aptClosureLock = " & renderScalar(r.suAptClosureLock))
    if r.suRestartHeld:
      result.add("  restartIfChanged = false")
    if r.suCollision.len > 0:
      result.add("  collision = " & renderScalar(r.suCollision))
    if r.suDropInName.len > 0:
      result.add("  dropInName = " & renderScalar(r.suDropInName))
    if r.suStopHeld:
      result.add("  stopOnRemoval = false")
    if r.suReloadIfChanged:
      result.add("  reloadIfChanged = true")
    if r.suExclusive:
      result.add("  exclusive = true")
    if r.suHealthCheck.len > 0:
      result.add("  healthCheck = " & renderScalar(r.suHealthCheck))
    if r.suCredentials.len > 0:
      result.add("  credentials = " & renderList(r.suCredentials))
    if r.suHardening.len > 0:
      result.add("  hardening = " & renderScalar(r.suHardening))
      # The floor version it renders with (spec §10.1, *Stored generations
      # and floor versions*): what a stored generation is re-rendered
      # under, byte for byte, whatever floor a later engine has.
      result.add("  floorVersion = " & renderScalar(
        if r.suFloorVersion.len > 0: r.suFloorVersion else: FloorVersion))
    if r.suFloorExceptions.len > 0:
      result.add("  floorExceptions = " & renderList(r.suFloorExceptions))
    if r.suStateDirectories.len > 0:
      result.add("  stateDirectories = " & renderList(stateDirectoryEntries(r)))
  of srkLaunchdSystemDaemon:
    result.add("  label = " & renderScalar(r.sdaLabel))
    result.add("  programArgs = " & renderList(r.sdaProgramArgs))
    if not r.sdaRunAtLoad:
      result.add("  runAtLoad = false")
  of srkFsSystemFile:
    result.add("  path = " & renderScalar(r.sfPath))
    if r.sfContent.len > 0:
      result.add("  content = " & renderScalar(r.sfContent))
    # External-source fields: emit only when present, so a profile
    # using `content` round-trips byte-identically with the legacy
    # rendering (the renderer never injects an empty key).
    if r.sfSourceUrl.len > 0:
      result.add("  sourceUrl = " & renderScalar(r.sfSourceUrl))
    if r.sfSha256.len > 0:
      result.add("  sha256 = " & renderScalar(r.sfSha256))
    if r.sfSourceLocal.len > 0:
      result.add("  sourceLocal = " & renderScalar(r.sfSourceLocal))
    if r.sfCollision.len > 0:
      result.add("  collision = " & renderScalar(r.sfCollision))
    # How the file is held: emitted only when declared, so a profile
    # that declares none renders byte-identically to the text from
    # before the fields existed (and keeps its generation digests).
    if r.sfMode.len > 0:
      result.add("  mode = " & renderScalar(r.sfMode))
    if r.sfGroup.len > 0:
      result.add("  group = " & renderScalar(r.sfGroup))
    if r.sfForm.len > 0:
      result.add("  form = " & renderScalar(r.sfForm))
  of srkFsSystemDirectory:
    result.add("  path = " & renderScalar(r.dirPath))
    if r.dirAclPresent:
      if r.dirAclOwner.len > 0:
        result.add("  aclOwner = " & renderScalar(r.dirAclOwner))
      result.add("  aclEntries = " & renderList(r.dirAclEntries))
      if r.dirAclInheritance.len > 0:
        result.add("  aclInheritance = " &
          renderScalar(r.dirAclInheritance))
  of srkEnvSystemVariable:
    result.add("  name = " & renderScalar(r.evName))
    if r.evContribution.len > 0:
      result.add("  contribute = " & renderList(r.evContribution))
    if r.evIsPathList:
      result.add("  isPathList = true")
  of srkPasswdUser:
    result.add("  name = " & renderScalar(r.puName))
    if r.puHome.len > 0:
      result.add("  home = " & renderScalar(r.puHome))
    if r.puShell.len > 0:
      result.add("  shell = " & renderScalar(r.puShell))
    if r.puGroups.len > 0:
      result.add("  groups = " & renderList(r.puGroups))
  of srkOsTimezone:
    result.add("  tz = " & renderScalar(r.tzIana))
  of srkOsHostname:
    result.add("  hostname = " & renderScalar(r.hostnameName))
  of srkLinuxSysctl:
    result.add("  key = " & renderScalar(r.sysctlKey))
    result.add("  value = " & renderScalar(r.sysctlValue))
    if r.sysctlFilename.len > 0:
      result.add("  filename = " & renderScalar(r.sysctlFilename))
  of srkLinuxUdevRule:
    result.add("  name = " & renderScalar(r.udevName))
    result.add("  content = " & renderScalar(r.udevContent))
  of srkLinuxPolkitRule:
    result.add("  name = " & renderScalar(r.polkitName))
    result.add("  content = " & renderScalar(r.polkitContent))
  of srkLinuxTmpfilesRule:
    result.add("  name = " & renderScalar(r.tmpfilesName))
    result.add("  content = " & renderScalar(r.tmpfilesContent))
    if not r.tmpfilesApplyNow:
      result.add("  applyNow = false")
  of srkLinuxSudoersRule:
    result.add("  name = " & renderScalar(r.sudoersName))
    result.add("  content = " & renderScalar(r.sudoersContent))
  of srkPasswdGroup:
    result.add("  name = " & renderScalar(r.pgName))
    if r.pgGid.len > 0:
      result.add("  gid = " & renderScalar(r.pgGid))
    if r.pgMembers.len > 0:
      result.add("  members = " & renderList(r.pgMembers))
  of srkLinuxNixDaemonSetting:
    result.add("  key = " & renderScalar(r.nixKey))
    result.add("  value = " & renderScalar(r.nixValue))
    if r.nixFilename.len > 0:
      result.add("  filename = " & renderScalar(r.nixFilename))
  of srkSystemdSystemTimer:
    result.add("  name = " & renderScalar(r.stName))
    result.add("  content = " & renderScalar(r.stContent))
    if not r.stEnabled:
      result.add("  enabled = false")
    result.add("  state = " &
      renderScalar(if r.stRunning: "Running" else: "Stopped"))
  of srkLinuxFirewallRule:
    result.add("  chain = " & renderScalar(r.lfwChain))
    result.add("  name = " & renderScalar(r.lfwName))
    result.add("  protocol = " & renderScalar(r.lfwProtocol))
    if r.lfwDirection.len > 0 and r.lfwDirection != "inbound":
      result.add("  direction = " & renderScalar(r.lfwDirection))
    if r.lfwLocalPort.len > 0:
      result.add("  localPort = " & renderScalar(r.lfwLocalPort))
    result.add("  action = " & renderScalar(r.lfwAction))
  of srkLinuxNixosSystemModule:
    result.add("  name = " & renderScalar(r.nixosModuleName))
    result.add("  content = " & renderScalar(r.nixosModuleContent))
  of srkMacosDarwinSystemModule:
    result.add("  name = " & renderScalar(r.darwinModuleName))
    result.add("  content = " & renderScalar(r.darwinModuleContent))
  of srkLinuxDpkgDiversion:
    result.add("  path = " & renderScalar(r.ddPath))
  of srkSystemdUnitState:
    result.add("  name = " & renderScalar(r.usName))
    if not r.usEnabled:
      result.add("  enabled = false")
    result.add("  state = " &
      renderScalar(if r.usRunning: "Running" else: "Stopped"))
  of srkLinuxAddOnTool:
    result.add("  command = " & renderScalar(r.atCommand))
    result.add("  aptClosureLock = " & renderScalar(r.atAptClosureLock))
    result.add("  program = " & renderScalar(r.atProgram))
  of srkSystemdSystemDropIn:
    result.add("  unit = " & renderScalar(r.diUnit))
    result.add("  name = " & renderScalar(r.diName))
    result.add("  content = " & renderScalar(r.diContent))
    if r.diRestartHeld:
      result.add("  restartIfChanged = false")
  of srkLinuxSysusersEntry:
    result.add("  name = " & renderScalar(r.seName))
    if r.seKind.len > 0 and r.seKind != "user":
      result.add("  kind = " & renderScalar(r.seKind))
    if r.seId.len > 0:
      result.add("  id = " & renderScalar(r.seId))
    if r.seDescription.len > 0:
      result.add("  description = " & renderScalar(r.seDescription))
    if r.seHome.len > 0:
      result.add("  home = " & renderScalar(r.seHome))
    if r.seShell.len > 0:
      result.add("  shell = " & renderScalar(r.seShell))
  of srkLinuxNetworkLink:
    # `nlUndeclarable` is never rendered: a profile carrying one is
    # refused at plan time, so never stored.
    result.add("  name = " & renderScalar(r.nlName))
    result.add("  kind = " & renderScalar(r.nlKind))
    if r.nlParentMac.len > 0:
      result.add("  parentMac = " & renderScalar(r.nlParentMac))
    result.add("  addresses = " & renderList(r.nlAddresses))
    if r.nlDnsServers.len > 0:
      result.add("  dnsServers = " & renderList(r.nlDnsServers))
    if r.nlDnsDomains.len > 0:
      result.add("  dnsDomains = " & renderList(r.nlDnsDomains))
  of srkLinuxFhsSandbox:
    result.add("  binPath = " & renderScalar(r.fsbBinPath))
    result.add("  fhsTrees = " & renderList(r.fsbFhsTreeRoots))
    if r.fsbArgv.len > 0:
      result.add("  argv = " & renderList(r.fsbArgv))
  # M82 Phase B: emit `depends_on` last so its presence is obvious in a
  # rendered stanza without disrupting the legacy kind-field order.
  # Absent / empty seq omits the line entirely (the common case), so
  # the existing structural-editor round-trips for resources without
  # declared dependencies stay byte-identical.
  if r.dependsOn.len > 0:
    var deps = newSeq[string]()
    for dep in r.dependsOn:
      deps.add(dep.kind & ":" & dep.name)
    result.add("  depends_on = " & renderList(deps))
  # An explicit address (one that is not the kind's default identity) is
  # part of the resource: the ledger and `depends_on` edges name it, so a
  # rendering that dropped it would change what the text means.
  if r.address.len > 0 and r.address != realWorldIdentity(r):
    result.add("  address = " & renderScalar(r.address))
  result.add("}")

proc renderNetworkGuardStanza*(g: NetworkGuardSettings): seq[string] =
  ## The nested `networkGuard { ... }` lines of the `addOn` stanza (§8.5),
  ## or nothing when it is not declared.
  if not g.declared: return @[]
  result.add("  networkGuard {")
  if g.timeoutSec > 0:
    result.add("    timeout = " & $g.timeoutSec)
  var keep: seq[string]
  for k in g.keep: keep.add(k.iface & " " & k.prefix)
  if keep.len > 0:
    result.add("    keep = " & renderList(keep))
  if g.outOfBand.len > 0:
    result.add("    outOfBand = " & renderList(g.outOfBand))
  result.add("  }")

proc renderAddOnStanza*(settings: AddOnSettings): seq[string] =
  ## The profile-wide `addOn { ... }` stanza (ReproOS-Add-On-Mode §4.4),
  ## or nothing when the profile declares none.
  if not settings.declared:
    return @[]
  result.add(AddOnStanzaTag & " {")
  result.add("  managedEtcPrefixes = " & renderList(settings.managedEtcPrefixes))
  if settings.confirmTimeoutSec > 0:
    result.add("  confirmTimeout = " & $settings.confirmTimeoutSec)
  if settings.omarchyAccount.len > 0:
    result.add("  omarchyAccount = " & quoteSystemValue(settings.omarchyAccount))
  if settings.rootSnapshotDeclared:
    result.add("  rootSnapshot = " & quoteSystemValue($settings.rootSnapshot))
  result.add(renderNetworkGuardStanza(settings.networkGuard))
  result.add("}")

proc renderSecretFileStanza*(d: SecretFileDecl): seq[string] =
  ## One `secrets.secretFile` declaration (ReproOS-Add-On-Mode §10.3).
  @[SecretFileStanzaTag & " {", "  service = " & renderScalar(d.service),
    "  name = " & renderScalar(d.name), "}"]

proc renderProfileText*(p: SystemProfile): string =
  ## A whole profile as canonical text: the `addOn` stanza first, the
  ## `secrets.secretFile` declarations, then every resource in apply order. `parseSystemProfile(renderProfileText(p))`
  ## yields `p` again; the add-on composes the profile it applies this way
  ## rather than by concatenating text.
  var blocks: seq[string]
  let addOn = renderAddOnStanza(p.addOn)
  if addOn.len > 0:
    blocks.add(addOn.join("\n"))
  for d in p.secretFiles:
    blocks.add(renderSecretFileStanza(d).join("\n"))
  for r in p.resources:
    blocks.add(renderStanza(r).join("\n"))
  blocks.join("\n\n") & "\n"

# ---------------------------------------------------------------------------
# addResource / removeResource.
# ---------------------------------------------------------------------------

proc addResource*(doc: var SystemIntentDoc; r: SystemResource) =
  ## Append `r` as a new stanza at the end of the document. The new
  ## stanza is preceded by exactly one blank line (when the file is
  ## non-empty and does not already end with a blank line) so stanzas
  ## stay visually separated; that blank line is counted as the
  ## stanza's `leadingBlankComments` and removed by `removeResource`,
  ## preserving the round-trip invariant.
  ##
  ## Raises `ESystemProfileInvalid` when a stanza with the same
  ## address already exists (an add must not silently duplicate).
  if findStanza(doc, r.address) >= 0:
    raiseSystemProfileInvalid("a system resource with address '" &
      r.address & "' already exists; use `repro system remove` first")
  # `doc.lines` holds one physical line per element: a multi-line value
  # (a unit file, a udev rule) is rendered as one `key = "..."` element
  # carrying newlines, so split it here, or the editor's line numbers and
  # the serialized file's disagree and the next `stanzaSpans` indexes past
  # the end.
  # Split on the document's own ending: a value holding the other kind of
  # ending keeps it inside one element, and `serialize` writes it back
  # byte for byte.
  var rendered: seq[string]
  for piece in renderStanza(r):
    for ln in piece.split(doc.lineEnding):
      rendered.add(ln)
  # Insert position: after the last non-blank/non-comment line.
  var lastReal = -1
  for i in 0 ..< doc.lines.len:
    if not lineIsBlankOrComment(doc.lines[i]):
      lastReal = i
  # A file with no stanza yet (a comment-only header) takes the new stanza
  # at its END, after the header, not in front of it.
  var insertAt = if lastReal >= 0: lastReal + 1 else: doc.lines.len
  # If there is content above, separate with one blank line — but only if
  # the line just above the insertion point is not already blank.
  var prefix: seq[string]
  if insertAt > 0 and doc.lines[insertAt - 1].strip().len != 0:
    prefix.add("")
  var newLines = prefix & rendered
  # Splice.
  var rebuilt: seq[string]
  for i in 0 ..< insertAt:
    rebuilt.add(doc.lines[i])
  for ln in newLines:
    rebuilt.add(ln)
  for i in insertAt ..< doc.lines.len:
    rebuilt.add(doc.lines[i])
  let wasEmpty = doc.lines.len == 0
  doc.lines = rebuilt
  # An empty file gains a trailing newline (the canonical stanza form
  # ends with one); a non-empty file keeps its original flag so the
  # round-trip stays byte-faithful.
  if wasEmpty and doc.lines.len > 0:
    doc.hasTrailingNewline = true

proc removeResource*(doc: var SystemIntentDoc; address: string): bool =
  ## Remove the stanza whose address matches, together with the run of
  ## blank/comment lines directly above it that the editor counts as
  ## the stanza's. Returns false when no such stanza exists (a remove
  ## of an absent resource is a no-op, not an error).
  let spans = stanzaSpans(doc)
  var target = -1
  for idx, s in spans:
    if s.address == address:
      target = idx
      break
  if target < 0:
    return false
  let s = spans[target]
  let removeFrom = s.startLine - s.leadingBlankComments
  let removeTo = s.endLine
  var rebuilt: seq[string]
  for i in 0 ..< doc.lines.len:
    if i >= removeFrom and i <= removeTo:
      continue
    rebuilt.add(doc.lines[i])
  # Removing the FIRST stanza leaves the blank line that separated it from
  # its successor at the top of the file; a file does not start with one.
  if removeFrom == 0:
    while rebuilt.len > 0 and rebuilt[0].strip().len == 0:
      rebuilt.delete(0)
  doc.lines = rebuilt
  return true
