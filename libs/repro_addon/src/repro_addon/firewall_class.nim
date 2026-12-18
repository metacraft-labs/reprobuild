## The opt-in ``firewall`` class (spec §4.1, §4.4, §7.2 step 6): the
## profile's ``linux.firewallRule`` resources, rendered into the firewall
## manager the host already runs.
##
## The owner's ruling of 2026-12-17 (option C of the decision recorded
## for this class): the add-on takes ownership of
## the distribution firewall manager's configuration files, as nix-darwin
## does with the files it manages, instead of loading a table of its own.
## A table of the add-on's own could only restrict (a drop in another
## table's base chain is final), and the distribution's own ruleset load
## deletes it (``flush ruleset`` at every start, reload and stop of
## ``nftables.service``). Rules rendered into the manager's own files are
## loaded by the manager itself -- at boot, at every reload and restart --
## so they cannot be silently wiped, and an ``accept`` sits in the chain
## that decides.
##
## **One manager, detected, never guessed.** ``detectFirewallManager``
## reads systemd and the managers' own switches:
##
## - ``nftables``: ``nftables.service`` enabled or active;
## - ``ufw``: ``/etc/ufw/ufw.conf`` says ``ENABLED=yes`` (``ufw.service`` is
##   enabled on every Ubuntu, active or not, so the unit alone says
##   nothing);
## - ``firewalld``: ``firewalld.service`` enabled or active.
##
## None, or more than one, refuses the apply before anything is observed
## or written (``EAddOnCollision``), naming what it found.
##
## **The carriers.** The class composes into ordinary ``fs.systemFile``
## copies (and, on dpkg, the ``linux.dpkgDiversion`` of a conffile), under
## addresses beginning ``firewall:``. Each goes through the ledger like any
## other file: collision decisions, preserved bytes, drift, removal,
## rollback and uninstall. Their bytes are the host's own file with one
## marked block of the add-on's added; the block is recognised exactly, so
## the base is recovered byte-identically (``stripBlock``):
##
## - nftables: ``/etc/nftables.d/repro.nft`` holds the rules (one ``insert
##   rule`` each, into the chain the rule names), and ``/etc/nftables.conf``
##   gains, at its end, the block that includes it. The distribution's
##   ``flush ruleset``, its tables and the add-on's rules load in one
##   transaction, at boot and at every ``systemctl reload`` and ``restart``
##   of ``nftables.service``. On dpkg the conffile is diverted
##   (``collision = divert``; the package's file is kept at
##   ``/etc/nftables.conf.distrib`` and moved back when the add-on lets
##   go); on pacman it is a backup file and taken over (``takeOver``).
## - ufw: ``/etc/ufw/user.rules`` and ``/etc/ufw/user6.rules``, the block
##   right after ``### RULES ###`` so it comes before the operator's own
##   ``ufw`` rules. ``before.rules`` is ucf's, and a ucf file is never
##   diverted (owner decision 2026-10-30; ``collision.refuseUcfDivert``).
## - firewalld: the default zone's ``/etc/firewalld/zones/<zone>.xml``,
##   created from ``/usr/lib/firewalld/zones/<zone>.xml`` when the host has
##   no override, the rules as rich rules before ``</zone>``.
##
## **Checked before it is written** (``validateFirewall``): the rendered
## ruleset is checked by the manager's own parser (``nft -c -f``,
## ``iptables-restore --test``), in the host's namespaces, before step 5
## writes anything, so a ruleset the manager would refuse never replaces
## the live one. Step 6 loads it through the manager (``reloadFirewall``:
## ``systemctl reload nftables.service``, ``ufw reload``,
## ``firewall-cmd --reload``), and only when the manager is running: the
## add-on starts no firewall the operator stopped, and it adds no loader
## unit (threat model G10).
##
## **Operator applies only.** An agent apply refuses ``linux.firewallRule``
## and every file of the class (spec §9.1, §13 decision 6;
## ``agent_checks.managementPathRefusal``). Nothing here changes that.
##
## Falsifying mutations (``mutations.nim``): ``firewall-own-table`` renders
## a standalone ``inet repro`` table loaded by ``nft`` and leaves
## ``/etc/nftables.conf`` alone (the design option C replaced: the first
## ``nftables.service`` reload deletes it); ``firewall-skips-validation``
## writes the ruleset without the manager's check; ``firewall-guesses-manager``
## takes the first manager it finds instead of refusing an ambiguous host;
## ``firewall-agent-admits`` lets an agent apply through the class.

import std/[algorithm, os, sets, strutils, tables]

import repro_infra
import repro_infra/addon_diagnostics
import repro_elevation/operations

import ./collision
import ./host_exec
import ./mutations

type
  FirewallManager* = enum
    fmNone = "none"
    fmNftables = "nftables"
    fmUfw = "ufw"
    fmFirewalld = "firewalld"

  FirewallHost* = object
    ## What detection and composition read from the host. ``root`` prefixes
    ## every file read (a fixture tree in tests; "" on a host); the carriers
    ## are always named by their host paths.
    root*: string
    nftablesUnit*: UnitProvision
    ufwUnit*: UnitProvision
    firewalldUnit*: UnitProvision

  FirewallRuleSpec* = object
    ## One ``linux.firewallRule``, checked and normalised.
    address*: string
    name*: string
    family*, table*, chain*: string
    hook*: string           ## ``input`` / ``output`` / ``forward``: the
                            ## chain's last word, which ufw and firewalld use
    protocol*: string       ## tcp / udp / icmp / icmpv6
    ports*: seq[tuple[lo, hi: int]]
    action*: string         ## accept / drop / reject

  FirewallComposition* = object
    manager*: FirewallManager
    carriers*: seq[SystemResource]
      ## In apply order: a diversion before the file it fills, the
      ## nftables fragment before the configuration that includes it.
    check*: seq[tuple[path, content: string]]
      ## What ``validateFirewall`` checks: each carrier the manager parses,
      ## by its host path, with the bytes it will hold.
    plan*: seq[string]
      ## Lines for the plan: the manager, and each rule where it goes.

const
  FirewallAddressPrefix* = "firewall:"
  NftConfPath* = "/etc/nftables.conf"
  NftFragmentPath* = "/etc/nftables.d/repro.nft"
  NftDiversionTarget* = NftConfPath & ".distrib"
  UfwConfPath* = "/etc/ufw/ufw.conf"
  UfwUserRules* = "/etc/ufw/user.rules"
  UfwUserRules6* = "/etc/ufw/user6.rules"
  FirewalldConfPath* = "/etc/firewalld/firewalld.conf"
  FirewalldEtcZones* = "/etc/firewalld/zones/"
  FirewalldLibZones* = ["/usr/lib/firewalld/zones/", "/lib/firewalld/zones/"]
  FirewallClassFiles* = [NftConfPath]
  FirewallClassPrefixes* = ["/etc/nftables.d/", "/etc/iptables/", "/etc/ufw/",
                            "/etc/firewalld/"]
    ## The class's files (spec §9.1): a profile with a ``linux.firewallRule``
    ## may not also declare an ``fs.systemFile`` or a diversion of one of
    ## them, which would give one path two writers.
  NftUnit* = "nftables.service"
  UfwUnit* = "ufw.service"
  FirewalldUnit* = "firewalld.service"
  UfwCandidates* = ["/usr/sbin/ufw", "/sbin/ufw"]
  FirewallCmdCandidates* = ["/usr/bin/firewall-cmd", "/bin/firewall-cmd"]
  IptablesRestoreCandidates* = ["/usr/sbin/iptables-restore",
                                "/sbin/iptables-restore"]
  Ip6tablesRestoreCandidates* = ["/usr/sbin/ip6tables-restore",
                                 "/sbin/ip6tables-restore"]
  NftBinCandidates* = ["/usr/sbin/nft", "/sbin/nft"]

  NftBlock* = "\n# BEGIN repro add-on firewall class (spec §4.1): " &
    "managed by the ReproOS add-on, do not edit\ninclude \"" &
    NftFragmentPath & "\"\n# END repro add-on firewall class\n"
    ## Appended to ``/etc/nftables.conf``: the add-on's rules load after the
    ## host's tables, in the same transaction as its ``flush ruleset``.
  NftBlockBegin = "# BEGIN repro add-on firewall class"
  UfwRulesAnchor* = "### RULES ###\n"
  UfwBlockBegin* = "### BEGIN repro add-on firewall class (spec §4.1): " &
    "managed by the ReproOS add-on, do not edit ###\n"
  UfwBlockEnd* = "### END repro add-on firewall class ###\n"
  ZoneBlockBegin* = "  <!-- BEGIN repro add-on firewall class (spec §4.1): " &
    "managed by the ReproOS add-on, do not edit -->\n"
  ZoneBlockEnd* = "  <!-- END repro add-on firewall class -->\n"
  ZoneClose = "</zone>"

proc isFirewallCarrier*(address: string): bool =
  address.startsWith(FirewallAddressPrefix)

proc isFirewallClassFile*(path: string): bool =
  ## A path of the class's files (spec §9.1).
  if path in FirewallClassFiles: return true
  for p in FirewallClassPrefixes:
    if path.startsWith(p) or path & "/" == p: return true
  false

# ---------------------------------------------------------------------------
# The rules.
# ---------------------------------------------------------------------------

proc parsePorts(text: string; ports: var seq[tuple[lo, hi: int]]): string =
  ## ``22``, ``22,2222``, ``8000-9000`` (spaces around a comma allowed);
  ## "" when valid, else why not. Stricter than the broker's charset check
  ## (``isSafeNftPort``): every number is a port, every range ascending.
  for raw in text.split(','):
    let tok = raw.strip()
    if tok.len == 0:
      return "an empty item in the port list '" & text & "'"
    let parts = tok.split('-')
    if parts.len > 2:
      return "'" & tok & "' is not a port or a range lo-hi"
    var nums: seq[int]
    for p in parts:
      if p.len == 0 or p.len > 5:
        return "'" & tok & "' is not a port or a range lo-hi"
      for ch in p:
        if ch notin {'0'..'9'}:
          return "'" & tok & "' is not a port or a range lo-hi"
      let n = parseInt(p)
      if n < 1 or n > 65535:
        return "port " & p & " is outside 1-65535"
      nums.add(n)
    let lo = nums[0]
    let hi = if nums.len == 2: nums[1] else: nums[0]
    if hi < lo:
      return "the range '" & tok & "' is not ascending"
    ports.add((lo, hi))
  ""

proc firewallRuleError*(r: SystemResource;
                        rule: var FirewallRuleSpec): string =
  ## "" and ``rule`` filled when ``r`` is a rule the class can render on
  ## every manager's terms it is judged by; otherwise why not. The parser
  ## has checked the charsets already; this repeats it for a profile built
  ## in memory and adds what the class itself needs.
  doAssert r.kind == srkLinuxFirewallRule
  rule = FirewallRuleSpec(address: r.address, name: r.lfwName.strip(),
                          protocol: r.lfwProtocol, action: r.lfwAction)
  if not isSafeNftRuleName(r.lfwName) or r.lfwName != rule.name:
    return "linux.firewallRule name '" & r.lfwName.escape() &
      "' is not one name of [A-Za-z0-9._-]"
  if r.lfwName.len > 48:
    return "linux.firewallRule name '" & r.lfwName & "' is longer than " &
      "48 characters (it is the rule's comment, `repro-fw-<name>`)"
  if not isSafeNftChain(r.lfwChain) or r.lfwChain != r.lfwChain.strip():
    return "linux.firewallRule chain '" & r.lfwChain.escape() &
      "' is not a `<family> <table> <chain>` triple of [A-Za-z0-9_-]"
  let c = r.lfwChain.split(' ')
  rule.family = c[0]
  rule.table = c[1]
  rule.chain = c[2]
  if rule.family notin ["inet", "ip", "ip6"]:
    return "linux.firewallRule chain '" & r.lfwChain & "': the family " &
      "is inet, ip or ip6 (the hooks a host firewall filters on)"
  rule.hook = rule.chain.toLowerAscii()
  if r.lfwProtocol notin LinuxFirewallProtocols:
    return "linux.firewallRule protocol '" & r.lfwProtocol & "' is not " &
      "one of " & LinuxFirewallProtocols.join(" / ")
  if r.lfwAction notin LinuxFirewallActions:
    return "linux.firewallRule action '" & r.lfwAction & "' is not one " &
      "of " & LinuxFirewallActions.join(" / ")
  if r.lfwDirection.len > 0 and r.lfwDirection notin LinuxFirewallDirections:
    return "linux.firewallRule direction '" & r.lfwDirection & "' is not " &
      "one of " & LinuxFirewallDirections.join(" / ")
  let port = r.lfwLocalPort.strip()
  if r.lfwProtocol in ["tcp", "udp"]:
    if port.len == 0 or port == "any":
      return "linux.firewallRule " & r.lfwName & ": protocol " &
        r.lfwProtocol & " needs a localPort (a port, a range or a list)"
    let why = parsePorts(port, rule.ports)
    if why.len > 0:
      return "linux.firewallRule " & r.lfwName & " localPort: " & why
  elif port.len > 0 and port != "any":
    return "linux.firewallRule " & r.lfwName & ": protocol " &
      r.lfwProtocol & " has no port; localPort '" & port & "' would be " &
      "ignored"
  if rule.protocol == "icmp" and rule.family == "ip6":
    return "linux.firewallRule " & r.lfwName & ": icmp in an ip6 chain " &
      "matches nothing"
  if rule.protocol == "icmpv6" and rule.family == "ip":
    return "linux.firewallRule " & r.lfwName & ": icmpv6 in an ip chain " &
      "matches nothing"
  ""

proc sortedRules(rules: openArray[FirewallRuleSpec]): seq[FirewallRuleSpec] =
  result = @rules
  result.sort(proc(a, b: FirewallRuleSpec): int = cmp(a.name, b.name))

proc ruleComment*(r: FirewallRuleSpec): string = "repro-fw-" & r.name

# ---------------------------------------------------------------------------
# Detection.
# ---------------------------------------------------------------------------

proc unitInUse(u: UnitProvision): bool =
  ## Enabled (it loads at boot) or active (it is loaded now).
  u.loadState == "loaded" and
    (u.activeState in ["active", "activating", "reloading"] or
     u.unitFileState in ["enabled", "enabled-runtime", "alias"])

proc readHostFile*(h: FirewallHost; path: string): string =
  ## ``path``'s bytes under ``h.root``, "" when it is absent.
  let p = h.root & path
  if fileExists(p): readFile(p) else: ""

proc hostFileExists*(h: FirewallHost; path: string): bool =
  fileExists(h.root & path)

proc ufwEnabled*(confText: string): bool =
  ## ``ENABLED=yes`` in ``/etc/ufw/ufw.conf`` (what ``ufw enable`` writes
  ## and ``ufw.service``'s ``ufw-init`` reads).
  for raw in confText.splitLines():
    let line = raw.strip()
    if line.startsWith("#"): continue
    if line.startsWith("ENABLED="):
      result = line[len("ENABLED=") .. ^1].strip(chars = {'"', '\'', ' '}).
        toLowerAscii() == "yes"

proc detectFirewallManager*(h: FirewallHost):
    tuple[manager: FirewallManager; refusal: string] =
  ## The one manager the host runs, or why it cannot be told. Deterministic:
  ## the same host always answers the same, and two managers are refused
  ## rather than one being picked.
  var found: seq[FirewallManager]
  var seen: seq[string]
  if unitInUse(h.nftablesUnit):
    found.add(fmNftables)
    seen.add(NftUnit & " (" & h.nftablesUnit.unitFileState & ", " &
             h.nftablesUnit.activeState & ")")
  if h.ufwUnit.loadState == "loaded" and
      ufwEnabled(readHostFile(h, UfwConfPath)):
    found.add(fmUfw)
    seen.add("ufw (ENABLED=yes in " & UfwConfPath & ")")
  if unitInUse(h.firewalldUnit):
    found.add(fmFirewalld)
    seen.add(FirewalldUnit & " (" & h.firewalldUnit.unitFileState & ", " &
             h.firewalldUnit.activeState & ")")
  if found.len == 1:
    return (found[0], "")
  if found.len == 0:
    return (fmNone, "no firewall manager is in use on this host: " &
      NftUnit & " is neither enabled nor active, ufw is not enabled (" &
      UfwConfPath & ") and " & FirewalldUnit & " is neither enabled nor " &
      "active. The firewall class renders its rules into the manager the " &
      "host runs and never starts one of its own (spec §4.1); enable one " &
      "first (`systemctl enable --now nftables`, `ufw enable` or " &
      "`systemctl enable --now firewalld`)")
  when mutated("firewall-guesses-manager"):
    # FALSIFYING MUTATION: an ambiguous host gets the first manager found.
    return (found[0], "")
  (fmNone, "more than one firewall manager is in use on this host: " &
    seen.join("; ") & ". The add-on renders its rules into exactly one and " &
    "does not guess which one decides; disable the others first")

proc observeFirewallHost*(): FirewallHost =
  ## The live host (``readUnitProvision`` fails closed when systemd does
  ## not answer).
  FirewallHost(root: "",
    nftablesUnit: readUnitProvision(NftUnit),
    ufwUnit: readUnitProvision(UfwUnit),
    firewalldUnit: readUnitProvision(FirewalldUnit))

# ---------------------------------------------------------------------------
# Blocks: the add-on's part of a host file, recognised exactly.
# ---------------------------------------------------------------------------

proc stripNftBlock*(current: string): tuple[base, why: string] =
  ## The host's ``/etc/nftables.conf`` without the add-on's block. A file
  ## that names the block anywhere but as the add-on wrote it was edited
  ## there, and is refused rather than guessed at.
  if current.endsWith(NftBlock):
    let base = current[0 ..< current.len - NftBlock.len]
    if NftBlockBegin in base:
      return ("", "the add-on's block appears twice")
    return (base, "")
  if NftBlockBegin in current:
    return ("", "the add-on's block was edited or moved")
  (current, "")

proc renderNftConf*(base: string): string = base & NftBlock

proc nftPorts(r: FirewallRuleSpec): string =
  var items: seq[string]
  for p in r.ports:
    items.add(if p.lo == p.hi: $p.lo else: $p.lo & "-" & $p.hi)
  if items.len == 1: items[0] else: "{ " & items.join(", ") & " }"

proc nftMatch(r: FirewallRuleSpec): string =
  case r.protocol
  of "tcp", "udp": r.protocol & " dport " & nftPorts(r)
  of "icmp": "meta l4proto icmp"
  else: "meta l4proto ipv6-icmp"

proc renderNftFragment*(rules: openArray[FirewallRuleSpec]): string =
  ## ``/etc/nftables.d/repro.nft``: one ``insert rule`` per rule into the
  ## chain it names, so each sits before the chain's own rules (an
  ## ``accept`` before the host's ``drop``, a ``drop`` before its
  ## ``accept``). An insert goes to the top, so a chain's rules are written
  ## in reverse name order and end up in name order.
  result = "# Rendered by the ReproOS add-on's firewall class (spec §4.1) " &
    "from the profile's\n# linux.firewallRule resources; included by " &
    NftConfPath & ". Do not edit.\n"
  var byChain = initOrderedTable[string, seq[FirewallRuleSpec]]()
  var keys: seq[string]
  for r in sortedRules(rules):
    let k = r.family & " " & r.table & " " & r.chain
    if k notin byChain:
      byChain[k] = @[]
      keys.add(k)
  for r in sortedRules(rules):
    byChain[r.family & " " & r.table & " " & r.chain].add(r)
  keys.sort()
  for k in keys:
    let rs = byChain[k]
    for i in countdown(rs.len - 1, 0):
      let r = rs[i]
      result.add("insert rule " & k & " " & nftMatch(r) & " " & r.action &
                 " comment \"" & ruleComment(r) & "\"\n")

proc renderOwnTable*(rules: openArray[FirewallRuleSpec]): string =
  ## The falsifying mutation's form (``firewall-own-table``): a table of
  ## the add-on's own, ``inet repro``, as the class was first designed.
  result = "table inet repro {\n"
  for hook in ["input", "output", "forward"]:
    result.add("  chain " & hook & " {\n    type filter hook " & hook &
               " priority filter - 10;\n")
    for r in sortedRules(rules):
      if r.hook == hook:
        result.add("    " & nftMatch(r) & " " & r.action & " comment \"" &
                   ruleComment(r) & "\"\n")
    result.add("  }\n")
  result.add("}\n")

proc refuseForeignInclude*(base: string): string =
  ## "" unless the host's configuration already includes from
  ## ``/etc/nftables.d/`` (a glob there would load the add-on's fragment a
  ## second time, before or after the tables it inserts into).
  for raw in base.splitLines():
    let line = raw.strip()
    if not line.startsWith("include"): continue
    if "nftables.d" in line:
      return NftConfPath & " already includes from /etc/nftables.d/ (`" &
        line & "`); the add-on's fragment " & NftFragmentPath & " would " &
        "load twice. Move that include out of the way first"
  ""

# --- ufw ---

proc iptPorts(r: FirewallRuleSpec): string =
  if r.ports.len == 1:
    let p = r.ports[0]
    "--dport " & (if p.lo == p.hi: $p.lo else: $p.lo & ":" & $p.hi)
  else:
    var items: seq[string]
    for p in r.ports:
      items.add(if p.lo == p.hi: $p.lo else: $p.lo & ":" & $p.hi)
    "-m multiport --dports " & items.join(",")

proc ufwLine(r: FirewallRuleSpec): string =
  let chain = "ufw-user-" & r.hook
  let target = case r.action
    of "accept": "ACCEPT"
    of "drop": "DROP"
    else: "REJECT"
  let proto = case r.protocol
    of "icmp": "-p icmp"
    of "icmpv6": "-p ipv6-icmp"
    else: "-p " & r.protocol & " " & iptPorts(r)
  "-A " & chain & " " & proto & " -m comment --comment " & ruleComment(r) &
    " -j " & target & "\n"

proc ufwBlock*(rules: openArray[FirewallRuleSpec]; v6: bool): string =
  ## The add-on's block of ``user.rules`` (``v6`` false) or
  ## ``user6.rules``: ``icmp`` only in the first, ``icmpv6`` only in the
  ## second, and an ``ip`` or ``ip6`` chain only in its own.
  result = UfwBlockBegin
  for r in sortedRules(rules):
    if r.protocol == "icmp" and v6: continue
    if r.protocol == "icmpv6" and not v6: continue
    if r.family == "ip" and v6: continue
    if r.family == "ip6" and not v6: continue
    result.add(ufwLine(r))
  result.add(UfwBlockEnd)

proc stripUfwBlock*(current: string): tuple[base, why: string] =
  ## ``user.rules`` without the add-on's block, which sits right after
  ## ``### RULES ###``.
  let a = current.find(UfwRulesAnchor)
  if a < 0:
    return ("", "it has no `### RULES ###` line, which ufw writes and the " &
      "add-on's block follows")
  let at = a + UfwRulesAnchor.len
  if current.continuesWith(UfwBlockBegin, at):
    let e = current.find(UfwBlockEnd, at)
    if e < 0: return ("", "the add-on's block has no end line")
    let base = current[0 ..< at] & current[e + UfwBlockEnd.len .. ^1]
    if "### BEGIN repro add-on firewall class" in base:
      return ("", "the add-on's block appears twice")
    return (base, "")
  if "### BEGIN repro add-on firewall class" in current:
    return ("", "the add-on's block was edited or moved")
  (current, "")

proc renderUfwRules*(base: string; rules: openArray[FirewallRuleSpec];
                     v6: bool): string =
  let a = base.find(UfwRulesAnchor)
  doAssert a >= 0
  let at = a + UfwRulesAnchor.len
  base[0 ..< at] & ufwBlock(rules, v6) & base[at .. ^1]

# --- firewalld ---

proc xmlPort(p: tuple[lo, hi: int]): string =
  if p.lo == p.hi: $p.lo else: $p.lo & "-" & $p.hi

proc zoneBlock*(rules: openArray[FirewallRuleSpec]): string =
  result = ZoneBlockBegin
  for r in sortedRules(rules):
    let fam = case r.family
      of "ip": " family=\"ipv4\""
      of "ip6": " family=\"ipv6\""
      else: ""
    for p in r.ports:
      result.add("  <!-- " & ruleComment(r) & " -->\n")
      result.add("  <rule" & fam & "><port port=\"" & xmlPort(p) &
                 "\" protocol=\"" & r.protocol & "\"/><" & r.action &
                 "/></rule>\n")
  result.add(ZoneBlockEnd)

proc stripZoneBlock*(current: string): tuple[base, why: string] =
  let b = current.find(ZoneBlockBegin)
  if b < 0:
    if "BEGIN repro add-on firewall class" in current:
      return ("", "the add-on's block was edited or moved")
    return (current, "")
  let e = current.find(ZoneBlockEnd, b)
  if e < 0: return ("", "the add-on's block has no end line")
  let base = current[0 ..< b] & current[e + ZoneBlockEnd.len .. ^1]
  if "BEGIN repro add-on firewall class" in base:
    return ("", "the add-on's block appears twice")
  (base, "")

proc renderZone*(base: string; rules: openArray[FirewallRuleSpec]): string =
  let c = base.rfind(ZoneClose)
  doAssert c >= 0
  base[0 ..< c] & zoneBlock(rules) & base[c .. ^1]

proc firewalldDefaultZone*(confText: string): string =
  ## ``DefaultZone=`` of ``firewalld.conf``; ``public`` (firewalld's own
  ## default) when it names none.
  result = "public"
  for raw in confText.splitLines():
    let line = raw.strip()
    if line.startsWith("DefaultZone="):
      let z = line[len("DefaultZone=") .. ^1].strip()
      if z.len > 0: result = z

proc isSafeZoneName(z: string): bool =
  if z.len == 0 or z.len > 17: return false
  for ch in z:
    if ch notin {'A'..'Z', 'a'..'z', '0'..'9', '_', '-'}: return false
  true

# ---------------------------------------------------------------------------
# Composition.
# ---------------------------------------------------------------------------

proc fileMode(h: FirewallHost; path: string): string =
  ## The host file's permission bits, at most 0755, as four octal digits.
  var info: FileInfo
  try: info = getFileInfo(h.root & path)
  except OSError: return "0644"
  var bits = 0
  for p in info.permissions:
    bits = bits or (case p
      of fpUserRead: 0o400
      of fpUserWrite: 0o200
      of fpUserExec: 0o100
      of fpGroupRead: 0o040
      of fpGroupWrite: 0o020
      of fpGroupExec: 0o010
      of fpOthersRead: 0o004
      of fpOthersWrite: 0o002
      of fpOthersExec: 0o001)
  toOct(bits and 0o755, 4)

proc carrierFile(path, content, mode: string; collision = "";
                 depends: seq[tuple[kind, name: string]] = @[]):
    SystemResource =
  SystemResource(kind: srkFsSystemFile, address: FirewallAddressPrefix & path,
    sfPath: path, sfContent: content, sfMode: mode, sfForm: "copy",
    sfCollision: collision, dependsOn: depends)

proc packageCollision(d: CollisionDriver; path: string): string =
  ## The opt-in the class takes for a package's file: a conffile is
  ## diverted on dpkg and a backup file taken over on pacman. Anything else
  ## (a ucf file, a plain package file) carries none, and the decision
  ## table refuses it with its own reason.
  if d == nil: return ""
  let o = d.packageOwner(path)
  if o.package.len == 0 or o.viaUcf: return ""
  if d.supportsDiversions and o.conffile: return "divert"
  if d.supportsTakeOver and o.backup: return "takeOver"
  ""

proc refuse(address, why: string) =
  raise newAddonCollisionError("refusing " & address & ": " & why)

proc composeFirewall*(resources: openArray[SystemResource];
                      host: FirewallHost; driver: CollisionDriver):
    FirewallComposition =
  ## The class's carriers for the profile's rules on this host. Raises
  ## ``EAddOnOutOfScope`` for a rule the class cannot render and
  ## ``EAddOnCollision`` when the host's manager cannot be told or its
  ## files are not as the class needs them; nothing is written either way.
  var rules: seq[FirewallRuleSpec]
  var names = initHashSet[string]()
  for r in resources:
    if r.kind != srkLinuxFirewallRule: continue
    var spec: FirewallRuleSpec
    let why = firewallRuleError(r, spec)
    if why.len > 0:
      raise newAddOnOutOfScope("linux.firewallRule", "", r.address, why)
    if spec.name in names:
      raise newAddOnOutOfScope("linux.firewallRule.name", "", r.address,
        "two rules are named " & spec.name & "; the name is the rule's " &
        "comment and must be unique")
    names.incl(spec.name)
    rules.add(spec)
  if rules.len == 0: return
  let first = rules[0].address
  let (manager, refusal) = detectFirewallManager(host)
  if refusal.len > 0: refuse(first, refusal)
  result.manager = manager
  result.plan.add("firewall: " & $manager & " manages this host's " &
    "firewall; the class renders " & $rules.len & " rule(s) into its " &
    "files (spec §4.1)")
  case manager
  of fmNftables:
    var base: string
    if hostFileExists(host, NftConfPath):
      let (b, why) = stripNftBlock(readHostFile(host, NftConfPath))
      if why.len > 0:
        refuse(first, NftConfPath & ": " & why & "; put the file back " &
          "(the package's copy is " & NftDiversionTarget & " when the " &
          "add-on diverted it) or apply with --reconcile-drift")
      base = b
    elif hostFileExists(host, NftDiversionTarget):
      # The add-on's diversion is in place and the file not yet written
      # (a replay of a switch interrupted between the two).
      base = readHostFile(host, NftDiversionTarget)
    else:
      refuse(first, NftUnit & " is in use but " & NftConfPath & ", the " &
        "ruleset it loads, does not exist")
    let inc = refuseForeignInclude(base)
    if inc.len > 0: refuse(first, inc)
    when mutated("firewall-own-table"):
      # FALSIFYING MUTATION: the class's first design -- a standalone
      # `inet repro` table in its own file, loaded by `nft` beside the
      # host's ruleset, which nftables.service does not load and its
      # `flush ruleset` deletes. /etc/nftables.conf is left alone.
      let frag = renderOwnTable(rules)
      result.carriers.add(carrierFile(NftFragmentPath, frag, "0644"))
      result.check.add((NftFragmentPath, frag))
    else:
      let frag = renderNftFragment(rules)
      let conf = renderNftConf(base)
      let coll = packageCollision(driver, NftConfPath)
      let mode = fileMode(host, (if hostFileExists(host, NftConfPath):
                                   NftConfPath else: NftDiversionTarget))
      result.carriers.add(carrierFile(NftFragmentPath, frag, "0644"))
      # A dependency names a resource by its kind and its identity (an
      # fs.systemFile's path), not by its address.
      var deps = @[(kind: $srkFsSystemFile, name: NftFragmentPath)]
      if coll == "divert":
        result.carriers.add(SystemResource(kind: srkLinuxDpkgDiversion,
          address: FirewallAddressPrefix & "divert:" & NftConfPath,
          ddPath: NftConfPath))
      result.carriers.add(carrierFile(NftConfPath, conf, mode, coll, deps))
      result.check.add((NftConfPath, conf))
      result.check.add((NftFragmentPath, frag))
    for r in sortedRules(rules):
      result.plan.add("firewall: " & r.name & ": " & r.action & " " &
        r.protocol & (if r.ports.len > 0: " " & nftPorts(r) else: "") &
        " at the top of `" & r.family & " " & r.table & " " & r.chain &
        "` (" & NftFragmentPath & ", included by " & NftConfPath & ")")
  of fmUfw:
    for r in rules:
      if r.hook notin ["input", "output", "forward"]:
        raise newAddOnOutOfScope("linux.firewallRule.chain", "", r.address,
          "on a ufw host the chain's last word names the hook (input, " &
          "output or forward, ufw's ufw-user-<hook> chain); got " & r.chain)
    for (path, v6) in [(UfwUserRules, false), (UfwUserRules6, true)]:
      if not hostFileExists(host, path):
        refuse(first, "ufw is enabled but " & path & " does not exist")
      let (b, why) = stripUfwBlock(readHostFile(host, path))
      if why.len > 0:
        refuse(first, path & ": " & why & "; put the file back or apply " &
          "with --reconcile-drift")
      let content = renderUfwRules(b, rules, v6)
      result.carriers.add(carrierFile(path, content, fileMode(host, path),
                                      packageCollision(driver, path)))
      result.check.add((path, content))
    for r in sortedRules(rules):
      result.plan.add("firewall: " & r.name & ": " & r.action & " " &
        r.protocol & " in ufw-user-" & r.hook & ", before the operator's " &
        "ufw rules (" & UfwUserRules & ", " & UfwUserRules6 & ")")
  of fmFirewalld:
    for r in rules:
      if r.hook != "input":
        raise newAddOnOutOfScope("linux.firewallRule.chain", "", r.address,
          "on a firewalld host a rule filters what enters the default " &
          "zone (the chain's last word is input); got " & r.chain)
      if r.protocol notin ["tcp", "udp"]:
        raise newAddOnOutOfScope("linux.firewallRule.protocol", "",
          r.address, "on a firewalld host the class renders port rules " &
          "(tcp, udp) only; got " & r.protocol)
    let zone = firewalldDefaultZone(readHostFile(host, FirewalldConfPath))
    if not isSafeZoneName(zone):
      refuse(first, FirewalldConfPath & " names the default zone '" &
        zone.escape() & "', not a zone name")
    let path = FirewalldEtcZones & zone & ".xml"
    var current = ""
    if hostFileExists(host, path):
      current = readHostFile(host, path)
    else:
      for d in FirewalldLibZones:
        if hostFileExists(host, d & zone & ".xml"):
          current = readHostFile(host, d & zone & ".xml")
          break
      if current.len == 0:
        refuse(first, "firewalld's default zone " & zone & " has no " &
          "definition in " & FirewalldEtcZones & " or " &
          FirewalldLibZones.join(" or "))
    let (b, why) = stripZoneBlock(current)
    if why.len > 0:
      refuse(first, path & ": " & why & "; put the file back or apply " &
        "with --reconcile-drift")
    if b.rfind(ZoneClose) < 0:
      refuse(first, path & " has no </zone> to put the rules before")
    let content = renderZone(b, rules)
    result.carriers.add(carrierFile(path, content, "0644",
                                    packageCollision(driver, path)))
    result.check.add((path, content))
    for r in sortedRules(rules):
      result.plan.add("firewall: " & r.name & ": " & r.action & " " &
        r.protocol & " " & nftPorts(r) & " as a rich rule of zone " & zone &
        " (" & path & ")")
  of fmNone:
    discard

proc managerOfCarrierPath*(path: string): FirewallManager =
  ## The manager a carrier belongs to, by its path (a removal, when the
  ## profile no longer has rules to compose).
  if path == NftConfPath or path == NftFragmentPath: fmNftables
  elif path == UfwUserRules or path == UfwUserRules6: fmUfw
  elif path.startsWith(FirewalldEtcZones): fmFirewalld
  else: fmNone

# ---------------------------------------------------------------------------
# Checking and loading.
# ---------------------------------------------------------------------------

type
  FirewallRunner* = proc(argv: seq[string]): tuple[exitCode: int;
                                                   output: string] {.closure, gcsafe.}
    ## Runs a manager's tool. On a host: as a transient unit of the host's
    ## systemd (``hostRunner``), so the apply unit's own network namespace
    ## never stands in for the host's.

proc hostRunner*(): FirewallRunner =
  result = proc(argv: seq[string]): tuple[exitCode: int; output: string] =
    let r = runInHostNamespaces(argv, timeoutSec = 120)
    (r.exitCode, r.output)

proc validateFirewall*(c: FirewallComposition; scratch: string;
                       run: FirewallRunner;
                       nft = resolveHostTool(NftBinCandidates);
                       iptRestore = resolveHostTool(IptablesRestoreCandidates);
                       ip6tRestore = resolveHostTool(Ip6tablesRestoreCandidates)):
    string =
  ## "" when the manager's own parser accepts what the composition would
  ## write, else its diagnostic. ``scratch`` is a directory only root
  ## writes; the candidate files go there (the configuration including the
  ## candidate fragment, not the live one). Nothing on the host changes:
  ## ``nft -c`` and ``iptables-restore --test`` only check.
  when mutated("firewall-skips-validation"):
    return ""
  if c.manager == fmNone or c.check.len == 0: return ""
  createDir(scratch)
  setFilePermissions(scratch, {fpUserRead, fpUserWrite, fpUserExec})
  case c.manager
  of fmNftables:
    if nft.len == 0: return "nft is not installed (" &
      NftBinCandidates.join(", ") & ")"
    var conf, frag = ""
    for (p, content) in c.check:
      if p == NftConfPath: conf = content
      elif p == NftFragmentPath: frag = content
    let fragPath = scratch / "repro.nft"
    writeFile(fragPath, frag)
    var target = fragPath
    if conf.len > 0:
      # The candidate configuration includes the candidate fragment.
      let confPath = scratch / "nftables.conf"
      writeFile(confPath, conf.replace("include \"" & NftFragmentPath & "\"",
                                       "include \"" & fragPath & "\""))
      target = confPath
    let r = run(@[nft, "-c", "-f", target])
    if r.exitCode != 0:
      return "nft -c -f refused the rendered ruleset (" & NftConfPath &
        " with " & NftFragmentPath & "): " & r.output.strip()
  of fmUfw:
    for (p, content) in c.check:
      let tool = if p == UfwUserRules6: ip6tRestore else: iptRestore
      if tool.len == 0:
        return "iptables-restore is not installed"
      let f = scratch / extractFilename(p)
      writeFile(f, content)
      let r = run(@["/bin/sh", "-c", "exec \"$1\" --test --noflush < \"$2\"",
                    "repro-addon", tool, f])
      if r.exitCode != 0:
        return extractFilename(tool) & " --test refused the rendered " & p &
          ": " & r.output.strip()
  of fmFirewalld:
    # firewalld has no parser for a candidate zone file outside its
    # configuration directory; the zone is checked as XML here and by
    # `firewall-cmd --check-config` before the reload (``reloadFirewall``).
    for (p, content) in c.check:
      if content.count("<rule") != content.count("</rule>"):
        return p & ": the rendered zone is not balanced"
  of fmNone: discard
  ""

proc reloadFirewall*(manager: FirewallManager; run: FirewallRunner;
                     unitActive: proc(unit: string): bool {.nimcall, gcsafe.}):
    tuple[loaded: bool; note: string] =
  ## Load the class's files through the host's manager (spec §7.2 step 6),
  ## only when it is running: a stopped manager loads them when it starts,
  ## and the add-on starts none. Raises with the manager's diagnostic when
  ## it refuses; the switch then reverts.
  proc must(argv: seq[string]; what: string) =
    let r = run(argv)
    if r.exitCode != 0:
      raise newException(ValueError, what & " exited " & $r.exitCode &
        ": " & r.output.strip())
  case manager
  of fmNftables:
    let nft = resolveHostTool(NftBinCandidates)
    if nft.len == 0: raise newException(ValueError, "nft is not installed")
    must(@[nft, "-c", "-f", NftConfPath], "nft -c -f " & NftConfPath)
    if not unitActive(NftUnit):
      return (false, NftUnit & " is not active; the rules load when it starts")
    when mutated("firewall-own-table"):
      # The mutation's standalone table is loaded beside the ruleset.
      must(@[nft, "-f", NftFragmentPath], "nft -f " & NftFragmentPath)
    else:
      must(@[resolveHostTool(SystemctlCandidates), "reload", NftUnit],
           "systemctl reload " & NftUnit)
    (true, "")
  of fmUfw:
    let ufw = resolveHostTool(UfwCandidates)
    if ufw.len == 0: raise newException(ValueError, "ufw is not installed")
    must(@[ufw, "reload"], "ufw reload")
    (true, "")
  of fmFirewalld:
    if not unitActive(FirewalldUnit):
      return (false, FirewalldUnit & " is not active; the rules load when " &
        "it starts")
    let cmd = resolveHostTool(FirewallCmdCandidates)
    if cmd.len == 0:
      raise newException(ValueError, "firewall-cmd is not installed")
    must(@[cmd, "--check-config"], "firewall-cmd --check-config")
    must(@[cmd, "--reload"], "firewall-cmd --reload")
    (true, "")
  of fmNone:
    (false, "")

proc restoreThenReloadFirewall*(restore: proc() {.closure, gcsafe.};
                                managers: openArray[FirewallManager];
                                reload: proc(m: FirewallManager) {.closure,
                                  gcsafe.}) =
  ## Step 6's end (spec §7.2): put back what removed resources preserved,
  ## then have each manager whose files changed load them. In that order:
  ## a carrier the add-on reconciled, adopted or took over (ufw's
  ## ``user.rules``, a firewalld zone the host had overridden, a pacman
  ## ``nftables.conf``) keeps the add-on's block until its preserved bytes
  ## are back, so a reload before the restore would load the add-on's
  ## rules again and leave them live until the manager's next reload.
  ## (A diverted dpkg conffile is put back by the infra destroy, earlier.)
  when mutated("firewall-reloads-before-restore"):
    # FALSIFYING MUTATION: the manager reloads first, over files that still
    # carry the add-on's block, and the host's bytes come back after.
    for m in managers: reload(m)
    restore()
  else:
    restore()
    for m in managers: reload(m)

proc firewallCarriersOf*(entries: openArray[tuple[class, path,
                                                  resource: string]]):
    seq[SystemResource] =
  ## The carriers a previous generation's ledger records (``class`` is the
  ## ledger class's text), as the resources that wrote them, so a removal
  ## and a rollback find what the class put on the host when the profile
  ## no longer composes it. Content is not needed for a removal.
  var seen = initHashSet[string]()
  for e in entries:
    if not isFirewallCarrier(e.resource) or e.resource in seen: continue
    case e.class
    of "etcFile":
      seen.incl(e.resource)
      result.add(SystemResource(kind: srkFsSystemFile, address: e.resource,
        sfPath: e.path, sfForm: "copy"))
    of "diversion":
      seen.incl(e.resource)
      result.add(SystemResource(kind: srkLinuxDpkgDiversion,
        address: e.resource, ddPath: e.path))
    else: discard
