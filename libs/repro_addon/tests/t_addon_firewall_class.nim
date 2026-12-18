## The opt-in ``firewall`` class renders ``linux.firewallRule`` into the
## host's own firewall manager (ReproOS Add-On Mode §4.1, §4.4, §7.2 step 6;
## milestone A18 deliverable 4; the owner's ruling of 2026-12-17, option C).
##
## What needs no root, pinned here:
##
## * detection: exactly one manager in use (``nftables.service``, ufw's
##   ``ENABLED=yes``, ``firewalld.service``) is chosen, none or two are
##   refused, never guessed;
## * rendering: allow and deny rules, in name order whatever order the
##   profile wrote, each into the chain it names; the add-on's block of a
##   host file is recognised exactly, so the host's bytes come back
##   byte-identically; edited blocks, foreign includes and bad rules are
##   refused;
## * the manager's own parser: the rendered ``/etc/nftables.conf`` (a
##   Debian 13 stock file plus the add-on's include) is checked by the real
##   ``nft -c -f``, and then loaded, in a private user and network
##   namespace, where a deny rule sits before the host's accept and an
##   allow before its drop, and a second load of the same file -- what
##   ``systemctl reload nftables`` runs -- leaves every rule of the add-on's
##   in place exactly once;
## * the ledger: the class's carriers are the files they are, a dpkg
##   conffile diverted, an unowned differing file refused without
##   ``--reconcile-drift`` or an adopt and preserved with one, and a stored
##   generation's carriers found again from its ledger for a removal;
## * agent applies: ``linux.firewallRule`` and every file of the class stay
##   refused (§13 decision 6), while an operator profile with a rule passes
##   the scope check.
##
## Falsifying mutations (``-d:reproAddonMutation=<name>``):
## ``firewall-own-table`` (a standalone ``inet repro`` table, the class's
## first design): the reload case goes red, the table gone after the
## distribution's ``flush ruleset``; ``firewall-skips-validation``: the
## parser's negative control goes red; ``firewall-guesses-manager``: the
## ambiguous host is no longer refused; ``firewall-agent-admits``: the agent
## refusal goes red; ``firewall-reloads-before-restore``: the step-6 order
## case goes red, the manager reloading over files that still carry the
## add-on's block.
##
## The VM gate ``e2e_addon_firewall_class`` runs the class on Debian 12, 13
## and Ubuntu 24.04 with real packets, through ``nftables.service`` reloads
## and restarts, rollback and uninstall.
##
## *Mocking.* None of the code under test: the real renderers, the real
## ``nft`` (the dev shell's), the real decision table over a fixture dpkg
## database and real files. The host's systemd answers are fixture values
## (the build host is not a Debian guest).

import std/[algorithm, os, osproc, strutils, tempfiles, unittest]

import repro_infra
import repro_infra/addon_diagnostics
import repro_test_support/reasoned_skip
import repro_addon/addon_apply
import repro_addon/agent_checks
import repro_addon/collision
import repro_addon/firewall_class
import repro_addon/fingerprint
import repro_addon/ledger

const
  DebianStockConf = "#!/usr/sbin/nft -f\n\nflush ruleset\n\n" &
    "table inet filter {\n\tchain input {\n\t\ttype filter hook input " &
    "priority filter;\n\t}\n\tchain forward {\n\t\ttype filter hook " &
    "forward priority filter;\n\t}\n\tchain output {\n\t\ttype filter " &
    "hook output priority filter;\n\t}\n}\n"
  # A host ruleset that drops by default and accepts one port of its own:
  # the add-on must open 9001 through the drop and close 9002 through the
  # accept.
  StrictConf = "#!/usr/sbin/nft -f\n\nflush ruleset\n\n" &
    "table inet filter {\n\tchain input {\n\t\ttype filter hook input " &
    "priority filter; policy drop;\n\t\tiif lo accept\n\t\ttcp dport 22 " &
    "accept\n\t\ttcp dport 9002 accept\n\t}\n}\n"

proc rule(name, port, action: string; chain = "inet filter input";
          protocol = "tcp"): SystemResource =
  SystemResource(kind: srkLinuxFirewallRule, address: "firewallRule:" & name,
    lfwName: name, lfwChain: chain, lfwProtocol: protocol,
    lfwDirection: "inbound", lfwLocalPort: port, lfwAction: action)

proc loaded(): UnitProvision =
  UnitProvision(loadState: "loaded", unitFileState: "enabled",
                activeState: "active")
proc notFound(): UnitProvision = UnitProvision(loadState: "not-found")
proc disabled(): UnitProvision =
  UnitProvision(loadState: "loaded", unitFileState: "disabled",
                activeState: "inactive")

proc fixtureHost(root: string; nft = notFound(); ufw = notFound();
                 firewalld = notFound()): FirewallHost =
  FirewallHost(root: root, nftablesUnit: nft, ufwUnit: ufw,
               firewalldUnit: firewalld)

proc put(root, path, content: string; mode = 0o644) =
  createDir(parentDir(root & path))
  writeFile(root & path, content)
  setFilePermissions(root & path, {fpUserRead, fpUserWrite, fpGroupRead,
                                   fpOthersRead} +
    (if (mode and 0o111) != 0: {fpUserExec, fpGroupExec, fpOthersExec}
     else: {}))

proc specs(rs: openArray[SystemResource]): seq[FirewallRuleSpec] =
  for r in rs:
    var s: FirewallRuleSpec
    doAssert firewallRuleError(r, s) == "", firewallRuleError(r, s)
    result.add(s)

proc userns(): bool =
  ## A private user and network namespace (``unshare -rn``) with ``nft``:
  ## the real parser and kernel, touching nothing of the build host's.
  findExe("nft").len > 0 and findExe("unshare").len > 0 and
    execCmdEx("unshare -rn true").exitCode == 0

let nsRunner: FirewallRunner = proc(argv: seq[string]):
    tuple[exitCode: int; output: string] {.closure, gcsafe.} =
  var q: seq[string]
  for a in argv: q.add(quoteShell(a))
  let r = execCmdEx("unshare -rn " & q.join(" "))
  (r.exitCode, r.output)

let sameName: UnitNamesResolver = proc(u: string): seq[string] {.gcsafe.} = @[u]

proc dpkgFixture(root: string; conffiles: openArray[tuple[pkg, path: string]];
                 ucf: openArray[tuple[pkg, path: string]] = []):
    CollisionDriver =
  let info = root / "var/lib/dpkg/info"
  createDir(info)
  writeFile(root / "var/lib/dpkg/status", "")
  for (pkg, path) in conffiles:
    writeFile(info / pkg & ".list", path & "\n")
    writeFile(info / pkg & ".conffiles", path & "\n")
  if ucf.len > 0:
    createDir(root / "var/lib/ucf")
    var reg = ""
    for (pkg, path) in ucf: reg.add(pkg & "\t" & path & "\n")
    writeFile(root / "var/lib/ucf/registry", reg)
  newDpkgDriver(root, proc(u: string): UnitProvision {.gcsafe.} =
    UnitProvision(loadState: "not-found"))

suite "the host's firewall manager is detected, never guessed":
  test "nftables.service enabled or active is the nftables manager":
    check detectFirewallManager(fixtureHost("", nft = loaded())).manager ==
      fmNftables
    var active = disabled()
    active.activeState = "active"
    check detectFirewallManager(fixtureHost("", nft = active)).manager ==
      fmNftables

  test "ufw is the manager only when ufw.conf says ENABLED=yes":
    let root = createTempDir("fw-detect-", "")
    defer: removeDir(root)
    put(root, UfwConfPath, "# comment\nENABLED=no\nLOGLEVEL=low\n")
    # Ubuntu enables ufw.service whether or not ufw is on.
    let off = detectFirewallManager(fixtureHost(root, ufw = loaded()))
    check off.manager == fmNone and "no firewall manager" in off.refusal
    put(root, UfwConfPath, "ENABLED=yes\n")
    check detectFirewallManager(fixtureHost(root, ufw = loaded())).manager ==
      fmUfw

  test "firewalld.service enabled or active is the firewalld manager":
    check detectFirewallManager(fixtureHost("", firewalld = loaded())).manager ==
      fmFirewalld

  test "no manager is refused, naming what to enable":
    let r = detectFirewallManager(fixtureHost("", nft = disabled()))
    check r.manager == fmNone
    check "systemctl enable --now nftables" in r.refusal
    check "never starts one of its own" in r.refusal

  test "two managers are refused, naming both":
    let root = createTempDir("fw-detect-", "")
    defer: removeDir(root)
    put(root, UfwConfPath, "ENABLED=yes\n")
    let r = detectFirewallManager(fixtureHost(root, nft = loaded(),
                                              ufw = loaded()))
    check r.manager == fmNone
    check "more than one firewall manager" in r.refusal
    check NftUnit in r.refusal and "ufw" in r.refusal

  test "a masked or missing unit is not in use":
    var masked = loaded()
    masked.loadState = "masked"
    check detectFirewallManager(fixtureHost("", nft = masked)).manager == fmNone

suite "rules are checked and rendered deterministically":
  test "allow and deny rules render in name order whatever the profile's order":
    let a = specs([rule("deny-9002", "9002", "drop"),
                   rule("allow-9001", "9001", "accept"),
                   rule("allow-web", "80,443,8000-8080", "accept")])
    var b = a
    b.reverse()
    check renderNftFragment(a) == renderNftFragment(b)
    let lines = renderNftFragment(a).splitLines()
    # Each insert goes to the top: written in reverse, they end in name order.
    check lines[2] == "insert rule inet filter input tcp dport 9002 drop " &
      "comment \"repro-fw-deny-9002\""
    check lines[3] == "insert rule inet filter input tcp dport { 80, 443, " &
      "8000-8080 } accept comment \"repro-fw-allow-web\""
    check lines[4] == "insert rule inet filter input tcp dport 9001 accept " &
      "comment \"repro-fw-allow-9001\""

  test "a rule the class cannot render is refused with why":
    var s: FirewallRuleSpec
    for (r, why) in [(rule("x", "0", "accept"), "outside 1-65535"),
                     (rule("x", "70000", "accept"), "outside 1-65535"),
                     (rule("x", "9-1", "accept"), "not ascending"),
                     (rule("x", "1,,2", "accept"), "empty item"),
                     (rule("x", "22a", "accept"), "not a port"),
                     (rule("x", "", "accept"), "needs a localPort"),
                     (rule("x", "22", "accept", protocol = "icmp"), "has no port"),
                     (rule("x", "", "accept", chain = "ip6 filter input",
                           protocol = "icmp"), "matches nothing"),
                     (rule("x", "22", "accept", chain = "bridge filter input"),
                      "family"),
                     (rule("x\"; flush ruleset", "22", "accept"), "name"),
                     (rule("x", "22", "accept", chain = "inet filter input;"),
                      "triple")]:
      let got = firewallRuleError(r, s)
      check why in got
      if why notin got: echo "  ", r.lfwName, " ", r.lfwLocalPort, ": ", got
    check addOnNameError(rule("ok", "22", "accept")) == ""
    check "outside 1-65535" in addOnNameError(rule("bad", "0", "accept"))

  test "the host's /etc/nftables.conf comes back byte-identically":
    for base in [DebianStockConf, "flush ruleset", "", StrictConf & "\n\n"]:
      let rendered = renderNftConf(base)
      check rendered.endsWith("include \"" & NftFragmentPath &
        "\"\n# END repro add-on firewall class\n")
      let (back, why) = stripNftBlock(rendered)
      check why == "" and back == base
    let (_, edited) = stripNftBlock(DebianStockConf & NftBlock.replace(
      "include", "#include"))
    check "edited" in edited
    let (_, twice) = stripNftBlock(DebianStockConf & NftBlock & NftBlock)
    check "twice" in twice

  test "a configuration that already includes /etc/nftables.d/ is refused":
    check "load twice" in refuseForeignInclude(DebianStockConf &
      "include \"/etc/nftables.d/*.nft\"\n")
    check refuseForeignInclude(DebianStockConf) == ""

  test "ufw: the block follows ### RULES ###, per family, and comes back out":
    let base = "*filter\n:ufw-user-input - [0:0]\n### RULES ###\n\n" &
      "### tuple ### allow tcp 22 0.0.0.0/0 any 0.0.0.0/0 in\n" &
      "-A ufw-user-input -p tcp --dport 22 -j ACCEPT\n\n### END RULES ###\n" &
      "COMMIT\n"
    let rs = specs([rule("allow-web", "80,8000-8080", "accept"),
                    rule("deny-9002", "9002", "drop"),
                    rule("ping", "", "accept", protocol = "icmp"),
                    rule("ping6", "", "accept", protocol = "icmpv6")])
    let v4 = renderUfwRules(base, rs, v6 = false)
    let v6 = renderUfwRules(base, rs, v6 = true)
    check "-A ufw-user-input -p tcp -m multiport --dports 80,8000:8080 -m " &
      "comment --comment repro-fw-allow-web -j ACCEPT\n" in v4
    check "-A ufw-user-input -p tcp --dport 9002 -m comment --comment " &
      "repro-fw-deny-9002 -j DROP\n" in v4
    check "-p icmp " in v4 and "-p ipv6-icmp" notin v4
    check "-p ipv6-icmp " in v6 and "-p icmp " notin v6
    # Before the operator's own ufw rules.
    check v4.find("repro-fw-deny-9002") < v4.find("### tuple ###")
    check stripUfwBlock(v4) == (base, "")
    check stripUfwBlock(v6) == (base, "")
    check "### RULES ###" in stripUfwBlock("*filter\nCOMMIT\n").why

  test "firewalld: rich rules before </zone>, and they come back out":
    let base = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<zone>\n" &
      "  <short>Public</short>\n  <service name=\"ssh\"/>\n</zone>\n"
    let z = renderZone(base, specs([rule("deny-9002", "9002", "drop"),
                                    rule("allow-9001", "9001", "accept")]))
    check "<rule><port port=\"9001\" protocol=\"tcp\"/><accept/></rule>" in z
    check "<rule><port port=\"9002\" protocol=\"tcp\"/><drop/></rule>" in z
    check z.endsWith("</zone>\n")
    check stripZoneBlock(z) == (base, "")
    check firewalldDefaultZone("# x\nDefaultZone=home\n") == "home"
    check firewalldDefaultZone("") == "public"

suite "the manager's own parser judges the ruleset (real nft, private namespace)":
  test "nft -c accepts Debian's stock file with the add-on's include":
    if not userns():
      skip("needs nft and an unprivileged user and network namespace (unshare -rn)")
    else:
      let root = createTempDir("fw-nft-", "")
      defer: removeDir(root)
      put(root, NftConfPath, DebianStockConf, 0o755)
      let c = composeFirewall([rule("allow-9001", "9001", "accept"),
                               rule("deny-9002", "9002", "drop")],
                              fixtureHost(root, nft = loaded()), nil)
      check c.manager == fmNftables
      check validateFirewall(c, root / "scratch", nsRunner,
                             nft = findExe("nft")) == ""

  test "negative control: nft -c refuses a rule in a chain the ruleset lacks":
    if not userns():
      skip("needs nft and an unprivileged user and network namespace (unshare -rn)")
    else:
      let root = createTempDir("fw-nft-", "")
      defer: removeDir(root)
      put(root, NftConfPath, DebianStockConf, 0o755)
      let c = composeFirewall([rule("allow-9001", "9001", "accept",
                                    chain = "inet filter nosuch")],
                              fixtureHost(root, nft = loaded()), nil)
      let why = validateFirewall(c, root / "scratch", nsRunner,
                                 nft = findExe("nft"))
      check "nft -c -f refused the rendered ruleset" in why

  test "loaded, deny precedes the host's accept and allow its drop; a reload keeps them":
    if not userns():
      skip("needs nft and an unprivileged user and network namespace (unshare -rn)")
    else:
      let root = createTempDir("fw-nft-", "")
      defer: removeDir(root)
      put(root, NftConfPath, StrictConf, 0o755)
      let c = composeFirewall([rule("allow-9001", "9001", "accept"),
                               rule("deny-9002", "9002", "drop")],
                              fixtureHost(root, nft = loaded()), nil)
      # Lay the carriers out as the switch writes them, under the root.
      var conf = ""
      for x in c.carriers:
        if x.kind == srkFsSystemFile:
          put(root, x.sfPath, x.sfContent)
          if x.sfPath == NftConfPath: conf = x.sfContent
      let confPath = root & NftConfPath
      # The host's configuration, as nftables.service loads it, twice: a
      # start and then a `systemctl reload` (ExecReload= nft -f the file).
      # Without the add-on's include in it (the mutation's own table) the
      # add-on's table is loaded beside it and the reload's flush deletes it.
      let script = "set -e\n" &
        (if conf.len > 0:
           "sed -i 's#include \"" & NftFragmentPath & "\"#include \"" &
             root & NftFragmentPath & "\"#' " & quoteShell(confPath) & "\n" &
           "nft -f " & quoteShell(confPath) & "\n"
         else:
           "nft -f " & quoteShell(confPath) & "\nnft -f " &
             quoteShell(root & NftFragmentPath) & "\n") &
        "nft -f " & quoteShell(confPath) & "\n" &
        "nft -a list ruleset\n"
      writeFile(root / "load.sh", script)
      let r = execCmdEx("unshare -rn sh " & quoteShell(root / "load.sh"))
      check r.exitCode == 0
      let listing = r.output
      let deny = listing.find("repro-fw-deny-9002")
      let allow = listing.find("repro-fw-allow-9001")
      check deny >= 0 and allow >= 0
      check listing.count("repro-fw-deny-9002") == 1
      check listing.count("repro-fw-allow-9001") == 1
      # Inside the host's own input chain, before its rules.
      let hostAccept = listing.find("tcp dport 9002 accept")
      check hostAccept > 0 and deny < hostAccept and allow < hostAccept
      check "table inet repro" notin listing
      if r.exitCode != 0 or deny < 0: echo listing

suite "the carriers are ledgered files":
  test "on dpkg the conffile is diverted, copy-form, its mode kept":
    let root = createTempDir("fw-carriers-", "")
    defer: removeDir(root)
    put(root, NftConfPath, DebianStockConf, 0o755)
    let d = dpkgFixture(root / "dpkg", [("nftables", NftConfPath)])
    let c = composeFirewall([rule("allow-9001", "9001", "accept")],
                            fixtureHost(root, nft = loaded()), d)
    var byAddress: seq[string]
    for x in c.carriers: byAddress.add($x.kind & " " & x.address)
    check byAddress == @["fs.systemFile firewall:" & NftFragmentPath,
      "linux.dpkgDiversion firewall:divert:" & NftConfPath,
      "fs.systemFile firewall:" & NftConfPath]
    let conf = c.carriers[2]
    check conf.sfCollision == "divert" and conf.sfForm == "copy"
    check conf.sfMode == "0755"
    # Named as the profile's dependency check resolves it: kind and path.
    check conf.dependsOn == @[(kind: "fs.systemFile", name: NftFragmentPath)]
    check resourceName(c.carriers[0]) == NftFragmentPath and resourceKindTag(c.carriers[0]) == "fs.systemFile"
    check conf.sfContent == renderNftConf(DebianStockConf)
    check c.carriers[0].sfForm == "copy"
    for x in c.carriers: check isFirewallCarrier(x.address)

  test "a ucf file is not diverted: the decision table refuses it":
    let root = createTempDir("fw-carriers-", "")
    defer: removeDir(root)
    put(root, UfwConfPath, "ENABLED=yes\n")
    let rules = "*filter\n### RULES ###\n### END RULES ###\nCOMMIT\n"
    put(root, UfwUserRules, rules)
    put(root, UfwUserRules6, rules)
    let d = dpkgFixture(root / "dpkg", [], [("ufw", UfwUserRules)])
    let c = composeFirewall([rule("allow-9001", "9001", "accept")],
                            fixtureHost(root, ufw = loaded()), d)
    check c.manager == fmUfw
    for x in c.carriers: check x.sfCollision == ""

  test "an unowned differing file is refused without --reconcile-drift, preserved with it":
    let root = createTempDir("fw-ledger-", "")
    defer: removeDir(root)
    let path = root / "nftables.conf"
    writeFile(path, StrictConf)
    let d = dpkgFixture(root / "dpkg", [])
    let desired = renderNftConf(StrictConf)
    var inp = DecisionInputs(address: "firewall:" & NftConfPath, kind: tkFile,
      desiredContent: desired, desiredSha256: sha256Hex(desired))
    expect AddonDriftError:
      discard decide(d, inp, path)
    inp.reconcileDrift = true
    let rec = decide(d, inp, path).decision
    check rec.verdict == cvReconcile
    check rec.preWriteBytes == StrictConf    # what uninstall puts back
    inp.reconcileDrift = false
    inp.adopt = true
    check decide(d, inp, path).decision.verdict == cvAdopt
    check readFile(path) == StrictConf       # deciding wrote nothing

  test "a package's conffile is refused without the divert, diverted with it":
    let root = createTempDir("fw-ledger-", "")
    defer: removeDir(root)
    let path = root / "nftables.conf"
    writeFile(path, DebianStockConf)
    let d = dpkgFixture(root / "dpkg", [("nftables", path)])
    let desired = renderNftConf(DebianStockConf)
    var inp = DecisionInputs(address: "firewall:" & NftConfPath, kind: tkFile,
      desiredContent: desired, desiredSha256: sha256Hex(desired))
    expect CatchableError:
      discard decide(d, inp, path)
    inp.collision = "divert"
    inp.divertedByProfile = true
    check decide(d, inp, path).decision.verdict == cvDivert

  test "a stored generation's carriers are found again from its ledger":
    let entries = @[
      (class: "etcFile", path: NftFragmentPath,
       resource: "firewall:" & NftFragmentPath),
      (class: "dir", path: "/etc/nftables.d",
       resource: "firewall:" & NftFragmentPath),
      (class: "diversion", path: NftConfPath,
       resource: "firewall:divert:" & NftConfPath),
      (class: "etcFile", path: NftConfPath,
       resource: "firewall:" & NftConfPath),
      (class: "etcFile", path: "/etc/repro-fixture/x",
       resource: "systemFile:/etc/repro-fixture/x")]
    let c = firewallCarriersOf(entries)
    check c.len == 3
    check c[0].kind == srkFsSystemFile and c[0].sfPath == NftFragmentPath
    check c[1].kind == srkLinuxDpkgDiversion and c[1].ddPath == NftConfPath
    check c[2].address == "firewall:" & NftConfPath
    check managerOfCarrierPath(NftConfPath) == fmNftables
    check managerOfCarrierPath(UfwUserRules6) == fmUfw
    check managerOfCarrierPath(FirewalldEtcZones & "public.xml") == fmFirewalld

suite "operator applies admit the class; agent applies refuse it":
  test "an operator profile with a rule passes the scope check":
    check unmanagedKindReason(rule("allow-9001", "9001", "accept")) == ""
    checkScope(SystemProfile(resources: @[rule("allow-9001", "9001", "accept")]))

  test "a rule and a file of the class in one profile are refused":
    for path in [NftConfPath, NftFragmentPath, UfwUserRules,
                 FirewalldEtcZones & "public.xml"]:
      let prof = SystemProfile(
        addOn: AddOnSettings(managedEtcPrefixes: @[parentDir(path) & "/"]),
        resources: @[rule("allow-9001", "9001", "accept"),
          SystemResource(kind: srkFsSystemFile, address: "systemFile:" & path,
                         sfPath: path, sfContent: "x\n")])
      expect EAddOnOutOfScope:
        checkScope(prof)

  test "an agent apply refuses linux.firewallRule":
    let prof = SystemProfile(resources: @[rule("allow-9001", "9001", "accept")])
    check "is of the firewall class" in managementPathRefusal(prof, sameName)

  test "an agent apply refuses every file of the class":
    for path in [NftConfPath, NftFragmentPath, "/etc/iptables/rules.v4",
                 UfwUserRules, FirewalldEtcZones & "public.xml"]:
      let prof = SystemProfile(resources: @[SystemResource(
        kind: srkFsSystemFile, address: "systemFile:" & path, sfPath: path,
        sfContent: "x\n")])
      check "the management path" in managementPathRefusal(prof, sameName)

  test "an unattended apply is judged as an agent's, an operator's is not":
    check agentRefusalApplies(AddonApplyOptions(agentSequence: 7), "apply",
                              false)
    check not agentRefusalApplies(AddonApplyOptions(), "apply", false)
    check not agentRefusalApplies(AddonApplyOptions(agentSequence: 7,
      operatorPlan: "p", planId: "i"), "apply", false)

suite "step 6 reloads the manager only after the host's bytes are back":
  # A removed carrier whose bytes the ledger preserved (a reconciled ufw
  # user.rules, a firewalld zone the host had overridden) still holds the
  # add-on's block until restorePreserved puts the host's bytes back. The
  # manager must reload after that, or it loads the add-on's rules again
  # and they stay live until its next reload. (A pacman takeOver carrier is
  # put back by the same restore step, through takeover.nim; it needs a
  # pacman database and is not exercised here.)
  proc carrier(root, path, base, rendered: string): LedgerEntry =
    let p = root & path
    put(root, path, base)
    let preserved = root / "preserved" / extractFilename(path)
    createDir(parentDir(preserved))
    writeFile(preserved, base)
    result = LedgerEntry(class: lcEtcFile, path: p,
      replaced: etcEntryValue(p), preserved: preserved,
      collision: "reconcile", resource: "firewall:" & path)
    writeFile(p, rendered)          # what the add-on's generation wrote

  const ufwBase = "*filter\n### RULES ###\n### END RULES ###\nCOMMIT\n"
  const zoneBase = "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<zone>\n" &
    "  <service name=\"ssh\"/>\n</zone>\n"

  test "the reload sees the host's ufw and firewalld bytes, not the add-on's block":
    let rs = specs([rule("deny-9002", "9002", "drop")])
    let root = createTempDir("fw-order-", "")
    defer: removeDir(root)
    let entries = @[
      carrier(root, UfwUserRules, ufwBase, renderUfwRules(ufwBase, rs, false)),
      carrier(root, FirewalldEtcZones & "public.xml", zoneBase,
              renderZone(zoneBase, rs))]
    var seen: seq[string]
    let restore = proc() {.closure, gcsafe.} =
      for e in entries: doAssert restorePreserved(e)
    let reload = proc(m: FirewallManager) {.closure, gcsafe.} =
      for e in entries: seen.add($m & " " & readFile(e.path))
    restoreThenReloadFirewall(restore, [fmUfw, fmFirewalld], reload)
    check seen.len == 4
    for x in seen:
      check "repro-fw-deny-9002" notin x
      check "BEGIN repro add-on firewall class" notin x
    check readFile(entries[0].path) == ufwBase
    check readFile(entries[1].path) == zoneBase

  test "negative control: before the restore, the carrier holds the add-on's block":
    let rs = specs([rule("deny-9002", "9002", "drop")])
    let root = createTempDir("fw-order-", "")
    defer: removeDir(root)
    let e = carrier(root, UfwUserRules, ufwBase,
                    renderUfwRules(ufwBase, rs, false))
    check "repro-fw-deny-9002" in readFile(e.path)
    check restorePreserved(e)
    check readFile(e.path) == ufwBase
