## The `agent-harbor` activity: the local agent of ReproOS and the
## integration host it talks through
## (ReproOS-Agent-Harbor-Integration M1; protocol spec
## `ReproOS-Agent-Integration-Protocol.md`).
##
## Enabling it adds two per-user services and a desktop entry:
##
## - `reproos-agent-host.service`: the integration host. It holds sessions,
##   grants, approvals and the audit log, and is the only path by which an
##   agent changes anything outside its workspaces;
## - `agent-harbor.service`: the Agent Harbor daemon, the provider the host
##   serves (absent in no-agent mode);
## - `agent-harbor.desktop`: the desktop surface.
##
## and two files, one for each side of protocol §"The agentic harness":
##
## - the HOST's policy file: the provider it serves, the credential HANDLES
##   it may use on the provider's behalf, and its limits. It holds no model,
##   inference or sandbox setting, because the host enforces none;
## - AGENT HARBOR's managed configuration file: the model services its LLM
##   proxy may forward to (H2), a sandbox that shows the agent its
##   workspace and the system's programs but not the user's files (H1), and
##   no network but the proxy's (H3). It pins those settings (`enforced`),
##   so neither a configuration file in the repository the agent works on
##   nor the user's own changes them: they are changed in the profile. It is
##   one file per account, because the sandbox takes the paths in it
##   literally. The daemon's unit names it, so a variable of the user's
##   session does not replace it there; an `ah` the user starts in a shell
##   of their own follows that shell's `AH_MANAGED_CONFIG`.
##
## ## Typed configuration without a `config:` section
##
## Like `attestation` and `reproos_desktop`, this module's settings are
## ordinary Nim — `AgentHarborActivityConfig` and
## `validateAgentHarborConfig`, raising `EConfigViolation` — because the
## `activity` macro has no `config:` or `validate:` section yet
## (Activity-Module-DSL AM1, AM4). The renderers are pure functions of the
## validated config, so a profile compile that accepts a configuration can
## render every file, and one that refuses it never renders any. Agent
## Harbor's file also depends on the account, which `renderAgentConfig`
## checks.
##
## ## Secrets
##
## The configuration has no place for a secret: credentials are HANDLES,
## names of entries in the user's secret store that the host dereferences
## at use (protocol §"Capabilities", `credentials.use`). A handle, a model
## service's name or a part of its address that looks like a secret itself
## — a known token prefix, or a long random string — is refused, so pasting
## a token there is a plan-time error and not a token in a generation. The
## check knows the shapes of common tokens, not every secret.
##
## ## No-agent mode
##
## `provider = apNone` is a supported configuration, not a degraded one:
## the host still runs (other tools may be granted sessions through it)
## and no agent daemon, desktop entry or Agent Harbor configuration is
## rendered.
##
## ## Mocking
##
## None. Everything here is a pure function of the configuration.

import std/[algorithm, sequtils, strutils, unicode]

import repro_profile

import ./config_violation

export config_violation

const
  ActivityName* = "agent-harbor"
  HostPackage* = "reproos-agent-host"
  AgentPackage* = "agent-harbor"
  HostUnitName* = "reproos-agent-host.service"
  AgentUnitName* = "agent-harbor.service"
  DesktopEntryName* = "agent-harbor.desktop"
  AgentConfigDir* = "/etc/agent-harbor/users"
    ## Where Agent Harbor looks for an account's managed configuration.
  HostedModelServices* = ["anthropic", "openai", "google", "xai", "bedrock",
    "vertex", "cursor", "github", "openrouter"]
    ## The hosted services Agent Harbor's routing vocabulary names.
  PinnedTables = ["llm-provider", "llm-providers", "llm-proxy", "network",
    "repo.llm-policy", "sandbox", "sandbox-profiles", "sudo"]
  DefaultMaxSessions* = 4
  DefaultApprovalLifetimeSeconds* = 600

  SecretPrefixes = ["sk-", "sk_", "ghp_", "gho_", "ghs_", "github_pat_",
    "glpat-", "xoxb-", "xoxp-", "AKIA", "ASIA", "AIza", "ya29.", "eyJ"]
    ## Prefixes of widely used API tokens and JWTs. Not a secret scanner:
    ## the point is that a handle is a short name, so anything shaped like
    ## a token is refused rather than accepted.

type
  AgentProvider* = enum
    ## Which provider the host serves. Agent Harbor is the default;
    ## alternatives are admitted by curator policy after conformance (M7).
    apAgentHarbor = "agent-harbor"
    apNone = "none"

  ModelServiceApi* = enum
    ## The protocol a self-hosted model service speaks.
    msOpenaiCompatible = "openai-compatible"
    msAnthropicCompatible = "anthropic-compatible"

  ModelService* = object
    ## One service the agent's model traffic may go to: a hosted one, by
    ## Agent Harbor's name for it, or one the user runs, under a name of
    ## their own, at `baseUrl`. Which of the two is said, never inferred: an
    ## address left empty by mistake must not select a hosted service.
    id*: string
    selfHosted*: bool
    baseUrl*: string
    api*: ModelServiceApi

  AgentAccount* = object
    ## The account Agent Harbor's configuration is rendered for. Its paths
    ## are absolute.
    name*: string
    home*: string
    runtimeDir*: string
      ## `$XDG_RUNTIME_DIR`, which holds the host's sockets.
    generationStateDir*: string

  AgentHarborActivityConfig* = object
    provider*: AgentProvider
    modelServices*: seq[ModelService]
      ## Every service the agent's model traffic may reach. None named
      ## means none is reachable, never "any".
    credentialHandles*: seq[string]
      ## Secret-store entry names, never secret values.
    maxSessions*: int
    approvalLifetimeSeconds*: int
    logLevel*: string
    updateChannel*: string

proc hostedModel*(id: string): ModelService = ModelService(id: id)

proc customModel*(id, baseUrl: string;
                  api = msOpenaiCompatible): ModelService =
  ModelService(id: id, selfHosted: true, baseUrl: baseUrl, api: api)

proc agentHarborConfig*(provider = apAgentHarbor;
                        modelServices: seq[ModelService] = @[];
                        credentialHandles: seq[string] = @[];
                        maxSessions = DefaultMaxSessions;
                        approvalLifetimeSeconds = DefaultApprovalLifetimeSeconds;
                        logLevel = "info"; updateChannel = "stable"):
    AgentHarborActivityConfig =
  AgentHarborActivityConfig(provider: provider, modelServices: modelServices,
    credentialHandles: credentialHandles, maxSessions: maxSessions,
    approvalLifetimeSeconds: approvalLifetimeSeconds,
    logLevel: logLevel, updateChannel: updateChannel)

proc isHandle(s: string): bool =
  ## Secret-store entry names: 1..64 of `[a-z0-9._-]`, starting with a
  ## letter.
  if s.len == 0 or s.len > 64 or s[0] notin {'a'..'z'}:
    return false
  for c in s:
    if c notin {'a'..'z', '0'..'9', '.', '_', '-'}:
      return false
  true

proc looksLikeSecret*(s: string): bool =
  ## A known token prefix, or a long run with the character mix of a
  ## random token (letters of both cases and digits, or hexadecimal).
  for p in SecretPrefixes:
    if s.startsWith(p):
      return true
  if s.len >= 32:
    var lower, upper, digit = false
    for c in s:
      if c in {'a'..'z'}: lower = true
      elif c in {'A'..'Z'}: upper = true
      elif c in {'0'..'9'}: digit = true
    if lower and upper and digit:
      return true
    if digit and (lower or upper) and s.allCharsInSet(HexDigits):
      return true
  false

proc holdsSecret(address: string): bool =
  ## Whether any part of a service's address looks like a secret.
  address.split({'/', ':', '~', '%', '[', ']'}).anyIt(looksLikeSecret(it))

proc isPlainAbsolutePath(s: string): bool =
  ## Absolute, valid UTF-8 (a TOML file is), with no `.`, `..` or empty
  ## component, and no character a configuration file or a path list could
  ## read as something else.
  if s.len < 2 or s.len > 4096 or s[0] != '/' or validateUtf8(s) != -1:
    return false
  for c in s:
    if ord(c) < 0x20 or ord(c) == 0x7f or c in {'"', '\\', ':', ';'}:
      return false
  for part in s[1 .. ^1].split('/'):
    if part in ["", ".", ".."]:
      return false
  true

proc isServiceUrl(s: string): bool =
  ## `http://` or `https://`, a host, and at most a path: no credentials,
  ## query or fragment.
  let rest =
    if s.startsWith("https://"): s[8 .. ^1]
    elif s.startsWith("http://"): s[7 .. ^1]
    else: return false
  if s.len > 2048 or rest.len == 0 or rest[0] in {'/', ':'}:
    return false
  for c in rest:
    if c notin {'a'..'z', 'A'..'Z', '0'..'9', '.', '-', '_', '~', ':', '/',
                '[', ']', '%'}:
      return false
  true

proc validateModelServices(services: seq[ModelService]) =
  var seen: seq[string]
  for s in services:
    if looksLikeSecret(s.id) or holdsSecret(s.baseUrl):
      raise newException(EConfigViolation,
        "the agent-harbor activity was given a model service that looks " &
        "like a secret VALUE. A service is a name and, for one you run " &
        "yourself, a URL; its credential stays in the secret store.")
    if s.id in seen:
      raise newException(EConfigViolation,
        "the agent-harbor activity names the model service " & s.id.escape &
        " twice.")
    seen.add s.id
    if not s.selfHosted:
      if s.baseUrl.len > 0 or s.id notin HostedModelServices:
        raise newException(EConfigViolation,
          s.id.escape & " is not a hosted model service Agent Harbor " &
          "knows (" & HostedModelServices.join(", ") & "). Give a service " &
          "you run yourself its base URL.")
    else:
      if s.id in HostedModelServices or not isHandle(s.id) or
          '.' in s.id or '_' in s.id:
        raise newException(EConfigViolation,
          "a model service of your own needs a name of lowercase letters, " &
          "digits and '-', starting with a letter, that is not a hosted " &
          "service's, not " &
          s.id.escape & ".")
      if not isServiceUrl(s.baseUrl):
        raise newException(EConfigViolation,
          "the model service " & s.id.escape & " needs an http:// or " &
          "https:// base URL without credentials, query or fragment.")

proc validateAgentHarborConfig*(cfg: AgentHarborActivityConfig) =
  for h in cfg.credentialHandles:
    if looksLikeSecret(h):
      raise newException(EConfigViolation,
        "the agent-harbor activity was given a credential that looks like " &
        "a secret VALUE, not the name of a secret-store entry. A value " &
        "written here would be rendered into the generation, where every " &
        "user and every backup can read it. Store the secret in the " &
        "user's secret store and list the entry's name instead.")
    if not isHandle(h):
      raise newException(EConfigViolation,
        "the agent-harbor activity was given the credential handle " &
        h.escape & "; a handle is the name of a secret-store entry: " &
        "lowercase letters, digits, '.', '_' or '-', at most 64, " &
        "starting with a letter.")
  validateModelServices(cfg.modelServices)
  if cfg.maxSessions < 1 or cfg.maxSessions > 16:
    raise newException(EConfigViolation,
      "the agent-harbor activity allows 1..16 concurrent sessions " &
      "(the protocol's per-user bound), not " & $cfg.maxSessions & ".")
  if cfg.approvalLifetimeSeconds < 30 or cfg.approvalLifetimeSeconds > 3600:
    raise newException(EConfigViolation,
      "an approval must expire between 30 seconds and an hour after the " &
      "user gives it, not after " & $cfg.approvalLifetimeSeconds & ".")
  if cfg.logLevel notin ["error", "warn", "info", "debug"]:
    raise newException(EConfigViolation,
      "unknown agent-harbor log level " & cfg.logLevel.escape & ".")
  if cfg.updateChannel notin ["stable", "beta"]:
    raise newException(EConfigViolation,
      "unknown agent-harbor update channel " & cfg.updateChannel.escape & ".")
  if cfg.provider == apNone and (cfg.modelServices.len > 0 or
      cfg.credentialHandles.len > 0):
    raise newException(EConfigViolation,
      "the agent-harbor activity is in no-agent mode, which runs no " &
      "provider, but it was also given settings for one. " &
      "Choose a provider, or drop the provider settings.")

proc renderHostUnit*(cfg: AgentHarborActivityConfig; hostExe: string): string =
  ## The systemd USER unit of the integration host.
  ## https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html
  result = "[Unit]\nDescription=ReproOS agent integration host\n\n" &
    "[Service]\nType=simple\nExecStart=" & hostExe &
    " --config %h/.config/reproos/agent-host.toml\n" &
    "Restart=on-failure\nNoNewPrivileges=yes\n\n" &
    "[Install]\nWantedBy=default.target\n"

proc renderAgentUnit*(cfg: AgentHarborActivityConfig; ahExe: string): string =
  ## The Agent Harbor daemon's USER unit, the same command its own
  ## home-manager module runs (agent-harbor `nix/home-manager-module.nix`).
  ## It names the account's managed configuration (`%u` is the account's
  ## name), so that no variable of the user's session names another file.
  ## Empty in no-agent mode.
  if cfg.provider == apNone:
    return ""
  "[Unit]\nDescription=Agent Harbor user daemon\n" &
    "After=" & HostUnitName & "\nWants=" & HostUnitName & "\n\n" &
    "[Service]\nType=simple\nEnvironment=AH_MANAGED_CONFIG=" &
    AgentConfigDir & "/%u.toml\nExecStart=" & ahExe &
    " server start --no-access-point-loop\nRestart=on-failure\n\n" &
    "[Install]\nWantedBy=default.target\n"

proc renderDesktopEntry*(cfg: AgentHarborActivityConfig; guiExe: string): string =
  ## https://specifications.freedesktop.org/desktop-entry-spec/latest/
  ## Empty in no-agent mode.
  if cfg.provider == apNone:
    return ""
  "[Desktop Entry]\nType=Application\nName=Agent Harbor\n" &
    "Comment=Change installed software with the local agent\n" &
    "Exec=" & guiExe & " %u\nIcon=agent-harbor\n" &
    "Categories=Development;Utility;\n" &
    "MimeType=x-scheme-handler/agent-harbor;\nStartupWMClass=agent-harbor\n"

proc tomlString(s: string): string =
  ## A TOML basic string. Only validated values reach here.
  "\"" & s.replace("\\", "\\\\").replace("\"", "\\\"") & "\""

proc renderHostConfig*(cfg: AgentHarborActivityConfig): string =
  ## The host's policy file. Handles only; sorted, so one configuration
  ## renders one file.
  var handles = cfg.credentialHandles
  handles.sort()
  result = "# Rendered by the agent-harbor activity. Do not edit; change " &
    "the profile.\n" &
    "provider = " & tomlString($cfg.provider) & "\n" &
    "max_sessions = " & $cfg.maxSessions & "\n" &
    "approval_lifetime_seconds = " & $cfg.approvalLifetimeSeconds & "\n" &
    "log_level = " & tomlString(cfg.logLevel) & "\n" &
    "update_channel = " & tomlString(cfg.updateChannel) & "\n" &
    "credential_handles = ["
  for i, h in handles:
    if i > 0: result.add ", "
    result.add tomlString(h)
  result.add "]\n"

proc agentConfigPath*(account: AgentAccount): string =
  ## Agent Harbor's managed configuration file of `account`.
  AgentConfigDir & "/" & account.name & ".toml"

proc hiddenPaths*(account: AgentAccount): seq[string] =
  ## What the agent's sandbox hides by name (protocol §"The agentic
  ## harness", H3): the socket that carries the user's consent, the ReproOS
  ## configuration and the generation state.
  @[account.runtimeDir & "/reproos-agent/consent.sock",
    account.home & "/.config/reproos",
    account.generationStateDir]

proc renderAgentConfig*(cfg: AgentHarborActivityConfig;
                        account: AgentAccount): string =
  ## Agent Harbor's managed configuration of `account`. Empty in no-agent
  ## mode. Services and paths are sorted, so one configuration renders one
  ## file.
  ##
  ## - `profile = "default-tight"` shows the agent the system's programs and
  ##   its workspace instead of the whole host (H1). An Agent Harbor that
  ##   cannot enforce the profile refuses to start a session.
  ## - `mode = "static"`: only that mode hides `blacklist-paths`.
  ## - `rw-paths = []` is written although it is the default, so that the
  ##   machine's own file adds none.
  ## - `enforced` names whole tables, so that a setting this file leaves at
  ##   its default is pinned there too. Beside its own tables these are the
  ##   ones that could go round them: another address for an allowed service
  ##   (`llm-provider`), another proxy (`llm-proxy`), another definition of
  ##   the profile, network domains granted at run time, and `sudo`.
  if cfg.provider == apNone:
    return ""
  validateAgentHarborConfig(cfg)
  if account.name.len == 0 or account.name[0] in {'.', '-'} or
      not account.name.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '.', '_',
                                      '-'}):
    raise newException(EConfigViolation,
      "the agent-harbor activity cannot name a configuration file after " &
      "the account " & account.name.escape & ".")
  for p in [account.home, account.runtimeDir, account.generationStateDir]:
    if not isPlainAbsolutePath(p):
      raise newException(EConfigViolation,
        "the account " & account.name.escape & " has the path " & p.escape &
        "; Agent Harbor's sandbox needs plain absolute paths.")
  proc list(items: seq[string]): string =
    var quoted: seq[string]
    for i in items.sorted: quoted.add tomlString(i)
    "[" & quoted.join(", ") & "]"
  var allowed: seq[string]
  for s in cfg.modelServices:
    allowed.add(if s.selfHosted: "custom:" & s.id else: s.id)
  result = "# Rendered by the agent-harbor activity. Do not edit; change " &
    "the profile.\n" &
    "enforced = " & list(@PinnedTables) &
    "\n\n[repo.llm-policy]\nallowed-providers = " & list(allowed) & "\n"
  for s in cfg.modelServices.sortedByIt(it.id):
    if s.selfHosted:
      result.add "\n[llm-providers." & s.id & "]\n" &
        "base-url = " & tomlString(s.baseUrl) & "\n" &
        "api = " & tomlString($s.api) & "\n"
  result.add "\n[sandbox]\nprofile = \"default-tight\"\n" &
    "mode = \"static\"\nallow-network = false\nallow-escape = false\n" &
    "rw-paths = []\nblacklist-paths = " & list(hiddenPaths(account)) & "\n"

# The list sections are string LITERALS for the reason `attestation`
# gives: the macro takes an identifier's own name. The static block keeps
# the literals and the constants from parting.
static:
  doAssert ActivityName == "agent-harbor"
  doAssert HostPackage == "reproos-agent-host"
  doAssert AgentPackage == "agent-harbor"

proc agentHarborActivity*(cfg: AgentHarborActivityConfig): SystemActivitySpec =
  ## The activity, validated: there is no unchecked constructor. No-agent
  ## mode installs only the host.
  validateAgentHarborConfig(cfg)
  if cfg.provider == apNone:
    return buildActivitySpec("agent-harbor"):
      displayName: "Agent integration host (no agent)"
      description: "The ReproOS agent integration host, with no agent."
      systemPackages: ["reproos-agent-host"]
  buildActivitySpec("agent-harbor"):
    displayName: "Agent Harbor"
    description: "Agent Harbor, the local agent, and its integration host."
    systemPackages: ["reproos-agent-host", "agent-harbor"]
