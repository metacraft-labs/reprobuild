## ReproOS-Agent-Harbor-Integration M1 deliverables 2 and 4 at module
## level: the typed `agent-harbor` activity renders the host and agent
## user units, the desktop entry, the host's policy file and Agent Harbor's
## own configuration from a validated configuration; no-agent mode is a supported configuration; and
## a secret can never reach a rendered file, because a value shaped like
## one is refused where a credential handle belongs.
##
## Pure functions of the configuration; nothing to mock.

import std/[strutils, unittest]

import repro_dsl_stdlib/packages/system/agent_harbor

const
  Host = "/run/current-system/sw/bin/reproos-agent-host"
  Ah = "/run/current-system/sw/bin/ah"
  Gui = "/run/current-system/sw/bin/agent-harbor-gui"

  Alice = AgentAccount(name: "alice", home: "/home/alice",
                       runtimeDir: "/run/user/1000",
                       generationStateDir: "/home/alice/.local/state/repro")

proc sections(toml: string): seq[tuple[section, key, value: string]] =
  ## The assignments of a rendered file, with the table each is in.
  var section = ""
  for line in toml.splitLines:
    if line.len == 0 or line[0] == '#': continue
    if line[0] == '[':
      section = line[1 .. ^2]
      continue
    let eq = line.find(" = ")
    doAssert eq > 0, line
    result.add (section, line[0 ..< eq], line[eq + 3 .. ^1])

proc refused(cfg: AgentHarborActivityConfig): bool =
  try:
    validateAgentHarborConfig(cfg)
    false
  except EConfigViolation:
    true

suite "M1 — the agent-harbor activity":
  test "Agent Harbor is the default provider and renders every surface":
    let cfg = agentHarborConfig(credentialHandles = @["anthropic-main"])
    check cfg.provider == apAgentHarbor
    let spec = agentHarborActivity(cfg)
    check spec.systemPackages == @["reproos-agent-host", "agent-harbor"]
    check "ExecStart=" & Host & " --config" in renderHostUnit(cfg, Host)
    let agent = renderAgentUnit(cfg, Ah)
    check "ExecStart=" & Ah & " server start" in agent
    check "Wants=" & HostUnitName in agent
    # The unit names the file `renderAgentConfig` is written to.
    check "\nEnvironment=AH_MANAGED_CONFIG=" &
      agentConfigPath(Alice).replace("alice", "%u") & "\n" in agent
    check "Exec=" & Gui & " %u" in renderDesktopEntry(cfg, Gui)
    let toml = renderHostConfig(cfg)
    check "provider = \"agent-harbor\"" in toml
    check "credential_handles = [\"anthropic-main\"]" in toml

  test "no-agent mode installs and renders only the host":
    let cfg = agentHarborConfig(provider = apNone)
    let spec = agentHarborActivity(cfg)
    check spec.systemPackages == @["reproos-agent-host"]
    check renderAgentUnit(cfg, Ah) == ""
    check renderDesktopEntry(cfg, Gui) == ""
    check renderHostUnit(cfg, Host).len > 0
    check "provider = \"none\"" in renderHostConfig(cfg)
    # Provider settings without a provider are a contradiction.
    check renderAgentConfig(cfg, Alice) == ""
    check refused(agentHarborConfig(provider = apNone,
                                    modelServices = @[hostedModel("anthropic")]))
    check refused(agentHarborConfig(provider = apNone,
                                    credentialHandles = @["a"]))

  test "a secret value where a handle belongs is refused":
    for secret in ["sk-ant-api03-abcdefghijklmnop", "ghp_0123456789abcdef",
                   "AKIAIOSFODNN7EXAMPLE",
                   "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig",
                   "q8ZpW3nR7tY2uI9oP4aS6dF1gH5jK0lZxC",
                   "a123456789abcdef0123456789abcdef01234567"]:
      checkpoint secret
      check refused(agentHarborConfig(credentialHandles = @[secret]))
      check refused(agentHarborConfig(modelServices = @[hostedModel(secret)]))
      check refused(agentHarborConfig(modelServices = @[
        customModel("mine", secret)]))
      # Valid as an address in every other respect.
      check refused(agentHarborConfig(modelServices = @[
        customModel("mine", "https://example.org/" & secret & "/v1")]))
      check refused(agentHarborConfig(modelServices = @[
        customModel("mine", "https://example.org/key:" & secret)]))
    # Valid as a service's name in every other respect.
    check refused(agentHarborConfig(modelServices = @[
      customModel("sk-abcdefghijklmnop", "https://example.org/v1")]))

  test "handles, limits and enumerations are validated":
    check not refused(agentHarborConfig(credentialHandles = @["github.work"]))
    check refused(agentHarborConfig(credentialHandles = @["Has Spaces"]))
    check refused(agentHarborConfig(credentialHandles = @["../etc/passwd"]))
    check refused(agentHarborConfig(maxSessions = 0))
    check refused(agentHarborConfig(maxSessions = 17))
    check refused(agentHarborConfig(approvalLifetimeSeconds = 5))
    check refused(agentHarborConfig(logLevel = "trace"))
    check refused(agentHarborConfig(updateChannel = "nightly"))
    expect EConfigViolation:
      discard agentHarborActivity(agentHarborConfig(maxSessions = 99))

  test "one configuration renders one policy file":
    let a = agentHarborConfig(credentialHandles = @["b-key", "a-key"])
    let b = agentHarborConfig(credentialHandles = @["a-key", "b-key"])
    check renderHostConfig(a) == renderHostConfig(b)
    check "credential_handles = [\"a-key\", \"b-key\"]" in renderHostConfig(a)

  test "one named remote service is the only one the agent's proxy may use":
    let cfg = agentHarborConfig(modelServices = @[hostedModel("anthropic")])
    let agent = renderAgentConfig(cfg, Alice)
    check agentConfigPath(Alice) == "/etc/agent-harbor/users/alice.toml"
    check ("repo.llm-policy", "allowed-providers", "[\"anthropic\"]") in
      agent.sections
    # No other table names a service, and the sandbox has no other network.
    check "[llm-providers" notin agent
    check ("sandbox", "allow-network", "false") in agent.sections
    check ("sandbox", "allow-escape", "false") in agent.sections
    check ("sandbox", "mode", "\"static\"") in agent.sections
    # Pinned, so neither a repository's file nor the user's changes them. A
    # top-level key: it stands before the first table.
    check agent.sections[0] == ("", "enforced",
      "[\"llm-provider\", \"llm-providers\", \"llm-proxy\", \"network\", " &
      "\"repo.llm-policy\", \"sandbox\", \"sandbox-profiles\", \"sudo\"]")
    # The host enforces none of it, so its policy names none of it.
    var hostKeys: seq[string]
    for (section, key, _) in renderHostConfig(cfg).sections:
      check section == ""
      hostKeys.add key
    check hostKeys == @["provider", "max_sessions",
      "approval_lifetime_seconds", "log_level", "update_channel",
      "credential_handles"]

  test "no named service means none, not any":
    check ("repo.llm-policy", "allowed-providers", "[]") in
      renderAgentConfig(agentHarborConfig(), Alice).sections

  test "a service of the user's own is defined and allowed under its name":
    let s = renderAgentConfig(agentHarborConfig(modelServices = @[
      customModel("home-llm", "http://127.0.0.1:18081/v1"),
      hostedModel("anthropic")]), Alice).sections
    check ("repo.llm-policy", "allowed-providers",
           "[\"anthropic\", \"custom:home-llm\"]") in s
    check ("llm-providers.home-llm", "base-url",
           "\"http://127.0.0.1:18081/v1\"") in s
    check ("llm-providers.home-llm", "api", "\"openai-compatible\"") in s
    check ("llm-providers.lab", "api", "\"anthropic-compatible\"") in
      renderAgentConfig(agentHarborConfig(modelServices = @[
        customModel("lab", "https://lab.example/v1", msAnthropicCompatible)]),
        Alice).sections
    for bad in [hostedModel("mystery"), hostedModel(""),
                # An address left empty never selects the hosted service.
                customModel("openai", ""), customModel("mine", ""),
                ModelService(id: "openai", baseUrl: "https://example.org"),
                customModel("anthropic", "https://example.org"),
                customModel("Home", "https://example.org"),
                customModel("a]\nb", "https://example.org"),
                customModel("mine", "ftp://example.org"),
                customModel("mine", "https://user:pw@example.org"),
                customModel("mine", "https://example.org/?key=1"),
                customModel("mine", "https://example.org/\"\nx = 1"),
                customModel("mine", "https:///v1")]:
      checkpoint $bad
      check refused(agentHarborConfig(modelServices = @[bad]))
    check refused(agentHarborConfig(modelServices = @[
      hostedModel("anthropic"), hostedModel("anthropic")]))

  test "the sandbox shows the agent its workspace, not the user's files":
    let cfg = agentHarborConfig()
    let s = renderAgentConfig(cfg, Alice).sections
    check ("sandbox", "profile", "\"default-tight\"") in s
    check ("sandbox", "rw-paths", "[]") in s
    check ("sandbox", "blacklist-paths",
           "[\"/home/alice/.config/reproos\", " &
           "\"/home/alice/.local/state/repro\", " &
           "\"/run/user/1000/reproos-agent/consent.sock\"]") in s
    # Agent Harbor ignores a file it cannot read, so nothing is rendered
    # that would not be valid, whichever of the account's paths is wrong.
    for p in ["", "~/x", "relative", "/a/../b", "/a//b", "/a/", "/", "/a\"b",
              "/a\nb", "/a\xff"]:
      checkpoint p.escape
      var home, run, state = Alice
      home.home = p
      run.runtimeDir = p
      state.generationStateDir = p
      for account in [home, run, state]:
        expect EConfigViolation:
          discard renderAgentConfig(cfg, account)
    # Nor from a configuration that was never validated.
    expect EConfigViolation:
      discard renderAgentConfig(AgentHarborActivityConfig(
        modelServices: @[hostedModel("mystery")], maxSessions: 1,
        approvalLifetimeSeconds: 60, logLevel: "info",
        updateChannel: "stable"), Alice)
    for name in ["", "../root", "a/b", ".hidden"]:
      var other = Alice
      other.name = name
      expect EConfigViolation:
        discard renderAgentConfig(cfg, other)
