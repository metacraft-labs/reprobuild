## Gate ``e2e_addon_firewall_class`` (milestone A18 deliverable 4; ReproOS
## Add-On Mode §4.1 ``firewall`` row, §4.4, §7.2 step 6, §9.1, §13 decision
## 6; the owner's ruling of 2026-12-17, option C: the class renders its
## rules into the host's own firewall manager).
##
## The host runs ``nftables.service`` with a strict ruleset of its own in
## ``/etc/nftables.conf``: input ``policy drop``, which accepts ssh, the
## gate's own traffic and port 9002 and 9003, not 9001. Inside the guest a
## network namespace reaches the host over a veth pair, so every probe is a
## real TCP connection crossing the host's input hook to a real listener.
## The profile allows 9001 (through the host's drop) and denies 9002
## (through the host's accept); 9003 has no rule (the control).
##
## 1. Vacuity: before anything, 9001 is closed, 9002 and 9003 open.
## 2. An agent apply of the profile is refused (``EAddOnManagementPath``);
##    ``/etc/nftables.conf`` and the packets are unchanged (§13 decision 6).
## 3. The operator's apply (``repro infra apply``): the conffile is
##    diverted (the host's file kept byte for byte at
##    ``/etc/nftables.conf.distrib``), ``/etc/nftables.conf`` is the host's
##    file plus the include of ``/etc/nftables.d/repro.nft``, the ledger
##    owns both, and the packets follow the rules: 9001 open, 9002 closed,
##    9003 open.
## 4. ``systemctl reload nftables``, five times, while the namespace probes
##    9001 and 9002 continuously: not one probe sees the add-on's rules
##    missing (9002 never opens, 9001 never closes), and after it the rules
##    are loaded exactly once. ``systemctl restart nftables``: after it, the
##    same; its stop runs ``nft flush ruleset``, so during the restart the
##    host has no firewall at all, its own rules included -- recorded, not
##    asserted.
## 5. ``repro system rollback`` to the generation before: the host's
##    ``/etc/nftables.conf`` is back byte-identically, the diversion and
##    ``/etc/nftables.d/`` are gone, no rule of the add-on's is loaded, and
##    the packets are the host's again.
## 6. The operator applies it again, then ``repro system addon uninstall``:
##    the same, byte-identical.
##
## Falsifying mutation ``REPRO_ADDON_MUTATION=firewall-own-table`` (the
## class's first design: a standalone ``inet repro`` table loaded with
## ``nft``, ``/etc/nftables.conf`` left alone): red -- the table's accept
## cannot open 9001 through the host's drop, and the first reload's
## ``flush ruleset`` deletes the table, 9002 opening again. Every read of
## the files is one that cannot throw, so the run reaches the packet and
## reload steps and they go red themselves.
## ``REPRO_ADDON_MUTATION=firewall-agent-admits``: step 2 goes red.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` (``just e2e_addon_firewall_class``).
##
## *Mocking.* None: stock images, the distribution's nftables package and
## service, the real add-on, real packets.

import std/[json, os, strutils, unittest]

import repro_test_support/reasoned_skip
import repro_addon/ledger

import ./addon_testbed
import ./agent_e2e_support

const
  Gate = "e2e_addon_firewall_class"
  ResetUnits = "systemctl reset-failed repro-agent-apply.service " &
    "repro-agent-fetch.service"
  HostAddr = "10.77.0.1"
  StrictConf = "#!/usr/sbin/nft -f\n\nflush ruleset\n\n" &
    "table inet filter {\n" &
    "\tchain input {\n" &
    "\t\ttype filter hook input priority filter; policy drop;\n" &
    "\t\tct state established,related accept\n" &
    "\t\tiif lo accept\n" &
    "\t\tmeta l4proto { icmp, ipv6-icmp } accept\n" &
    "\t\tudp dport { 67, 68, 546, 547 } accept\n" &
    "\t\ttcp dport 22 accept\n" &
    "\t\ttcp dport { 9002, 9003 } accept\n" &
    "\t}\n" &
    "\tchain forward {\n\t\ttype filter hook forward priority filter;\n\t}\n" &
    "\tchain output {\n\t\ttype filter hook output priority filter;\n\t}\n" &
    "}\n"
  Rules = "linux.firewallRule {\n  name = \"allow-9001\"\n" &
    "  chain = \"inet filter input\"\n  protocol = \"tcp\"\n" &
    "  localPort = \"9001\"\n  action = \"accept\"\n}\n\n" &
    "linux.firewallRule {\n  name = \"deny-9002\"\n" &
    "  chain = \"inet filter input\"\n  protocol = \"tcp\"\n" &
    "  localPort = \"9002\"\n  action = \"drop\"\n}\n"
  Profile = "addOn {\n  managedEtcPrefixes = []\n}\n\n" & Rules
  ProbeLog = "/root/fwc-probe.log"

proc currentGeneration(g: Guest): string =
  g.run("readlink /var/lib/repro/system/current").strip().split('/')[^1]

proc open(g: Guest; port: int): bool =
  ## One TCP connect from the namespace to the host's listener.
  g.exec("ip netns exec fwc timeout 3 bash -c 'exec 3<>/dev/tcp/" &
         HostAddr & "/" & $port & "'").exitCode == 0

proc ports(g: Guest): string =
  "9001 " & (if g.open(9001): "open" else: "closed") &
    ", 9002 " & (if g.open(9002): "open" else: "closed") &
    ", 9003 " & (if g.open(9003): "open" else: "closed")

proc prepareRuleset(g: Guest) =
  ## Before bootstrap, as an operator would have it: the distribution's
  ## nftables package (Debian 13's cloud image has none) and the host's own
  ## strict ruleset under its own nftables.service.
  discard g.run("DEBIAN_FRONTEND=noninteractive apt-get install -y -q " &
                "nftables >/dev/null", timeoutSec = 1800)
  writeFile(g.runDir / "strict-nftables.conf", StrictConf)
  g.copyTo(g.runDir / "strict-nftables.conf", "/root/strict-nftables.conf")
  discard g.run("install -m 0755 /root/strict-nftables.conf /etc/nftables.conf")
  discard g.run("systemctl enable nftables.service && " &
                "systemctl restart nftables.service")

proc prepareProbes(g: Guest) =
  ## The listeners, and the namespace the probes come from.
  discard g.run("ip netns add fwc && " &
    "ip link add fwh type veth peer name fwc0 netns fwc && " &
    "ip addr add " & HostAddr & "/24 dev fwh && ip link set fwh up && " &
    "ip netns exec fwc ip addr add 10.77.0.2/24 dev fwc0 && " &
    "ip netns exec fwc ip link set fwc0 up && " &
    "ip netns exec fwc ip link set lo up")
  for p in [9001, 9002, 9003]:
    discard g.run("systemd-run --unit=fwc-listen-" & $p & " python3 -m " &
                  "http.server --bind " & HostAddr & " " & $p)
  discard g.exec("sleep 2")

const SampleLog = "/root/fwc-sample.log"

proc probeDuring(g: Guest; action: string; seconds = 14):
    tuple[probes, samples: string] =
  ## While ``action`` runs: probe 9001 and 9002 from the namespace in a
  ## loop (one ``<port> open|closed <exit>`` line per probe), and sample the
  ## host's input chain (the number of the add-on's rules in it, one line
  ## per read). A probe waits 2 s: a dropped SYN never connects however
  ## long it waits, and on a loaded host a 0.5 s wait misread one accepted
  ## connect as closed (debian-12-amd64 at 8ffd25661f). The sampler reads
  ## the ruleset itself, so a gap shorter than a probe still shows.
  discard g.run("rm -f " & ProbeLog & " " & SampleLog &
    "; systemd-run --unit=fwc-probe " &
    "--collect /bin/bash -c 'end=$(( $(date +%s) + " & $seconds & " )); " &
    "while [ $(date +%s) -lt $end ]; do for p in 9001 9002; do " &
    "ip netns exec fwc timeout 2 bash -c \"exec 3<>/dev/tcp/" &
    HostAddr & "/$p\" 2>/dev/null; rc=$?; " &
    "if [ $rc -eq 0 ]; then echo \"$p open 0\"; " &
    "else echo \"$p closed $rc\"; fi; done; done > " & ProbeLog & "'" &
    "; systemd-run --unit=fwc-sample --collect /bin/bash -c 'end=$(( " &
    "$(date +%s) + " & $seconds & " )); while [ $(date +%s) -lt $end ]; " &
    "do out=$(nft list chain inet filter input 2>&1); rc=$?; " &
    "if [ $rc -ne 0 ]; then echo \"err $rc $(echo $out | " &
    "head -c 160)\"; else n=$(echo \"$out\" | grep -c repro-fw-); " &
    "if [ $n -eq 2 ]; then echo 2; else echo \"short $n $(echo $out | " &
    "head -c 400)\"; fi; fi; done > " & SampleLog & "'")
  discard g.exec("sleep 1")
  discard g.exec(action, timeoutSec = 300)
  discard g.exec("while systemctl is-active -q fwc-probe.service || " &
                 "systemctl is-active -q fwc-sample.service; do " &
                 "sleep 1; done", timeoutSec = 120)
  (g.run("cat " & ProbeLog), g.run("cat " & SampleLog))

proc sampleSummary(samples: string):
    tuple[reads, full, short, missing, failed: int; detail: string] =
  ## The sampler's reads, by what each says about the add-on's rules:
  ## ``full`` (both in the host's chain), ``short`` (the chain listed
  ## without them: a gap), ``missing`` (``nft`` found no chain -- the whole
  ## ruleset flushed, also a gap), ``failed`` (any other ``nft`` error, a
  ## read that says nothing). An earlier sampler that dropped nft's errors
  ## counted a failed read as a gap (debian-13-amd64 at 01a0557f80: 2 of
  ## 2833 reads, while every packet probe held).
  var others: seq[string]
  for line in samples.splitLines():
    let l = line.strip()
    if l.len == 0: continue
    inc result.reads
    if l == "2": inc result.full
    elif l.startsWith("short"): inc result.short
    elif l.startsWith("err") and "No such file or directory" in l:
      inc result.missing
    else:
      inc result.failed
    if l != "2" and l notin others and others.len < 5: others.add(l)
  result.detail = $result.full & " of " & $result.reads & " reads held " &
    "both rules; " & $result.short & " short, " & $result.missing &
    " found no chain, " & $result.failed & " failed reads" &
    (if others.len > 0: ": " & others.join(" | ") else: "")

proc loadedRules(g: Guest): string =
  g.run("nft list ruleset | grep -o 'repro-fw-[a-z0-9-]*' | sort | " &
        "tr '\\n' ' '; true").strip()

proc firewallEntries(ledgerText: string): seq[LedgerEntry] =
  for e in parseLedger(ledgerText).entries:
    if e.resource.startsWith("firewall:"): result.add(e)

proc hostIsBack(g: Guest; repro, original, what: string; step: StepFn) =
  ## After a rollback or uninstall: the host's file, its packets and its
  ## ruleset are its own again.
  step(what & ": /etc/nftables.conf is the host's again, byte-identical",
       g.sha256InGuest("/etc/nftables.conf") == original,
       g.sha256InGuest("/etc/nftables.conf") & " vs " & original)
  step(what & ": the diversion and its .distrib copy are gone",
       "/etc/nftables.conf" notin g.run("dpkg-divert --list; true") and
       g.sha256InGuest("/etc/nftables.conf.distrib") == "absent",
       g.run("dpkg-divert --list; true"))
  step(what & ": /etc/nftables.d/ (the add-on created it) is gone",
       g.sha256InGuest("/etc/nftables.d") == "absent", "")
  let rules = g.loadedRules()
  step(what & ": no rule of the add-on's is loaded", rules.len == 0, rules)
  let p = g.ports()
  step(what & ": the packets are the host's (9001 closed, 9002 and 9003 " &
       "open)", p == "9001 closed, 9002 open, 9003 open", p)
  if what == "uninstall":
    step(what & ": the add-on's state, ledger included, is gone",
         g.exec("test -e /var/lib/repro").exitCode != 0, "")
  else:
    step(what & ": the ledger holds no firewall object",
         firewallEntries(g.ledgerOf()).len == 0, "")

proc body(g: Guest; repro: string; step: StepFn; record: JsonNode;
          producer: var Producer) =
  g.prepareProbes()
  let original = g.sha256InGuest("/etc/nftables.conf")
  record["originalConfSha256"] = %original
  step("vacuity: nftables.service is active with the host's ruleset",
       g.exec("systemctl is-active -q nftables.service").exitCode == 0 and
       "policy drop" in g.run("nft list chain inet filter input"), "")
  let before = g.ports()
  step("vacuity: before the add-on, 9001 is closed and 9002, 9003 open",
       before == "9001 closed, 9002 open, 9003 open", before)

  # 2. The agent refuses the class (spec §9.1, §13 decision 6).
  discard producer.publish(PublishSpec(sequence: 1, profileText: Profile))
  let t = g.tickUnits()
  discard g.exec(ResetUnits)
  record["agentTick"] = %($t)
  step("an agent apply of linux.firewallRule is refused (EAddOnManagementPath)",
       t.outcome == "aoApplyFailed" and "EAddOnManagementPath" in t.message,
       $t & t.applyLog)
  step("after the refusal /etc/nftables.conf is unchanged",
       g.sha256InGuest("/etc/nftables.conf") == original, "")
  let afterAgent = g.ports()
  step("after the refusal the packets are unchanged",
       afterAgent == before, afterAgent)

  # 3. The operator's apply.
  let gen0 = g.currentGeneration()
  var r = g.applyProfile(repro, "fw", Profile)
  record["apply"] = %(r.stdout & r.stderr)
  step("the operator's apply of the firewall class exits 0", r.exitCode == 0,
       r.stdout & r.stderr)
  step("the apply reports the manager it rendered into",
       "firewall: nftables manages this host's firewall" in r.stdout and
       "nftables's parser accepts the rendered ruleset" in r.stdout and
       "nftables loaded the generation's ruleset" in r.stdout, r.stdout)
  step("the host's file is kept byte for byte at /etc/nftables.conf.distrib",
       g.sha256InGuest("/etc/nftables.conf.distrib") == original, "")
  let conf = g.run("cat /etc/nftables.conf; true")
  let distrib = g.run("cat /etc/nftables.conf.distrib 2>/dev/null; true")
  step("/etc/nftables.conf is the host's ruleset plus the add-on's include",
       distrib.len > 0 and conf.startsWith(distrib) and
       "include \"/etc/nftables.d/repro.nft\"" in conf[distrib.len .. ^1], conf)
  let fw = firewallEntries(g.ledgerOf())
  var classes: seq[string]
  for e in fw: classes.add($e.class & " " & e.path & " " & e.collision)
  record["ledger"] = %classes
  step("the ledger owns the fragment, the diversion and the configuration",
       "etcFile /etc/nftables.d/repro.nft " in classes and
       "diversion /etc/nftables.conf " in classes and
       "etcFile /etc/nftables.conf divert" in classes, $classes)
  let applied = g.ports()
  step("the rules hold: 9001 open (through the host's drop), 9002 closed " &
       "(through its accept), 9003 open",
       applied == "9001 open, 9002 closed, 9003 open", applied)
  step("each rule is loaded once", g.loadedRules() ==
       "repro-fw-allow-9001 repro-fw-deny-9002", g.loadedRules())

  # 4. The distribution's own reloads and restarts.
  let (during, samples) = g.probeDuring("for i in 1 2 3 4 5; do " &
    "systemctl reload nftables.service; sleep 2; done")
  record["probesDuringReload"] = %during
  record["samplesDuringReload"] = %samples
  record["samplesDuringReloadSummary"] = %sampleSummary(samples).detail
  let ss = sampleSummary(samples)
  step("vacuity: the probe loop and the sampler ran through the reloads",
       during.count("9001 ") >= 5 and during.count("9002 ") >= 5 and
       ss.full >= 20, ss.detail & "\n" & during)
  step("during five reloads no read of the host's chain found the add-on's " &
       "rules missing (none short, none without the chain)",
       ss.short == 0 and ss.missing == 0, ss.detail)
  step("during five reloads 9002 never opened and 9001 never closed",
       "9002 open" notin during and "9001 closed" notin during, during)
  let afterReload = g.ports()
  step("after the reloads the rules hold", afterReload ==
       "9001 open, 9002 closed, 9003 open", afterReload)
  step("after the reloads each rule is loaded once", g.loadedRules() ==
       "repro-fw-allow-9001 repro-fw-deny-9002", g.loadedRules())
  let (duringRestart, restartSamples) = g.probeDuring(
    "systemctl restart nftables.service; sleep 2; " &
    "systemctl restart nftables.service")
  record["probesDuringRestart"] = %duringRestart
  record["samplesDuringRestart"] = %restartSamples
  record["samplesDuringRestartSummary"] = %sampleSummary(restartSamples).detail
  let afterRestart = g.ports()
  step("after a restart of nftables.service the rules hold",
       afterRestart == "9001 open, 9002 closed, 9003 open", afterRestart)
  step("after the restarts each rule is loaded once", g.loadedRules() ==
       "repro-fw-allow-9001 repro-fw-deny-9002", g.loadedRules())

  # 5. Rollback to the generation before.
  r = g.exec(repro & " system rollback " & gen0, timeoutSec = 1200)
  record["rollback"] = %(r.stdout & r.stderr)
  step("repro system rollback " & gen0 & " exits 0", r.exitCode == 0,
       r.stdout & r.stderr)
  g.hostIsBack(repro, original, "rollback", step)

  # 6. Again, then uninstall.
  r = g.applyProfile(repro, "fw2", Profile)
  step("the operator applies it again", r.exitCode == 0, r.stdout & r.stderr)
  let again = g.ports()
  step("the rules hold again", again == "9001 open, 9002 closed, 9003 open",
       again)
  r = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
  record["uninstall"] = %(r.stdout & r.stderr)
  step("repro system addon uninstall exits 0", r.exitCode == 0,
       r.stdout & r.stderr)
  g.hostIsBack(repro, original, "uninstall", step)
  step("uninstall: nftables.service is still the host's, active",
       g.exec("systemctl is-active -q nftables.service").exitCode == 0, "")

suite Gate:
  test "linux.firewallRule through the host's nftables, operator applies only":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      check gateMain(Gate, body, beforeBootstrap = prepareRuleset).len == 0
