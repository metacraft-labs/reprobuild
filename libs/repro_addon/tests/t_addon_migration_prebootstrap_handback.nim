## A hand-back of a migrated host returns it to the state before bootstrap
## (ReproOS-Add-On-Mode.md §9 "Migration", §6.4; §13 decision 203: the
## migration adopted a legacy agent's writes as their first-touch state, so a
## hand-back restored them instead of the host the preflight accepted).
##
## * every object the migration adopted is checked against generation 0's
##   pre-bootstrap fingerprint: one it shows absent becomes first-touch
##   absent (and a unit loses its recorded base state), so a removal -- a
##   rollback to generation 0, an uninstall -- deletes it and stops the unit;
##   the install links and directories the legacy agent made for it are
##   added to the ledger;
## * an object present before bootstrap keeps its first-touch bytes, which a
##   removal restores, and a unit's base state becomes the fingerprint's;
## * generation 0's objects, pre-bootstrap inputs, and objects a later
##   switch adopted are not touched;
## * the migration switch refuses without the fingerprint, or with one that
##   was not taken before bootstrap, and carries it to the switch otherwise;
## * the one-time re-annotation of an rpi2-shape state directory rewrites
##   every retained generation's ledger and the copy, keeps the original,
##   writes nothing on a dry run, nothing on a second run, and refuses (with
##   nothing written) a corrupt or mismatched ledger, a missing or
##   post-bootstrap fingerprint, a host that was never migrated and a
##   different fingerprint than the one already recorded.
##
## The rpi2 shape (the first production host's): generation 0, the migration
## generation A (`migrated-from`), later generations, the 22 relocated units
## (`closure-relocate`, here searxng.service), the adopted dnsmasq
## configuration under a directory the legacy agent created.
##
## MOCK JUSTIFICATION. The host probe reads a temporary tree instead of `/`
## (the ledger's paths are under `/etc`, which a test cannot write); every
## file it reads is a real file there. The hand-back's file effects run the
## real `restorePreserved` on real files; the unit actions are the real
## `unitHandBackAction` decisions (starting and stopping units needs a VM).

import std/[os, posix, sets, strutils, tempfiles, times, unittest]

import repro_infra
import repro_addon/addon_apply
import repro_addon/agent_record
import repro_addon/agent_switch
import repro_addon/fingerprint
import repro_addon/handback_reannotate
import repro_addon/ledger
import repro_addon/prebootstrap_handback

let dir = createTempDir("t_addon_prebootstrap_handback_", "")
putEnv("REPRO_HOST_APPLY_LOCK", dir / "host-apply.lock")
let host = dir / "host"          # stands for `/` in the probe
let me = $getuid() & ":" & $getgid()

const
  DnsmasqConf = "/etc/dnsmasq-rpi2/dnsmasq.conf"
  Searxng = "/etc/systemd/system/searxng.service"
  SearxngLink = "/etc/systemd/system/multi-user.target.wants/searxng.service"
  Hosts = "/etc/hosts"
  Shells = "/etc/default/keyboard"
  Caches = "/etc/repro/caches.conf"
  SshCopy = "/etc/systemd/system/ssh.service"
  LaterAdopted = "/etc/later/adopted.conf"

proc sha(s: string): string = sha256Hex(s)

proc fileValue(content: string; owner = "0:0"): string =
  "f 0644 " & owner & " sha256:" & sha(content)

proc preBootstrap(): Fingerprint =
  ## rpi2's base before bootstrap: no dnsmasq-rpi2, no searxng, an
  ## /etc/hosts and a keyboard default, timesyncd enabled but not running.
  result = parseFingerprint(FingerprintHeader & "\n" &
    ExclusionsHeaderPrefix & currentExclusionsDigest() & "\n")
  result.add(fcEtc, "/etc", "d 0755 0:0")
  result.add(fcEtc, "/etc/default", "d 0755 0:0")
  result.add(fcEtc, Shells, fileValue("XKBLAYOUT=us\n"))
  result.add(fcEtc, Hosts, fileValue("127.0.0.1 localhost\n"))
  result.add(fcEtc, "/etc/systemd", "d 0755 0:0")
  result.add(fcEtc, "/etc/systemd/system", "d 0755 0:0")
  result.add(fcEtc, "/etc/systemd/system/multi-user.target.wants", "d 0755 0:0")
  result.add(fcUnitFiles, "systemd-timesyncd.service", "enabled")
  result.add(fcUnitFiles, "ssh.service", "enabled")
  result.add(fcActiveUnits, "ssh.service", "active")
  result.add(fcAccounts, "user:root", "0:0")
  result.add(fcAddonRoots, "/repro", "absent")
  result.normalise()

proc gen0(): Ledger =
  Ledger(generation: "gen0", entries: @[
    LedgerEntry(class: lcRoot, path: "/repro", mode: "0755", owner: "0:0",
                kindHint: "dir"),
    LedgerEntry(class: lcRoot, path: "/etc/repro", mode: "0755",
      owner: "0:0", kindHint: "dir", collision: "adopt",
      replaced: "d 0755 0:0"),
    LedgerEntry(class: lcEtcFile, path: Caches, sha256: sha("caches\n"),
      mode: "0644", owner: "0:0", resource: "repro-addon:caches",
      form: "copy")])

proc migrated(gen: string): Ledger =
  ## What the migration recorded: generation 0's entries, then the legacy
  ## agent's writes adopted "as they are".
  result = gen0()
  result.generation = gen
  result.entries.add(@[
    LedgerEntry(class: lcEtcFile, path: DnsmasqConf, sha256: sha("dnsmasq\n"),
      mode: "0644", owner: "0:0", resource: "file:dnsmasq", form: "copy",
      collision: "adopt", replaced: fileValue("dnsmasq\n"),
      preserved: "/var/lib/repro/system/addon/preserved/" & sha("dnsmasq\n")),
    LedgerEntry(class: lcUnit, path: Searxng, unit: "searxng.service",
      sha256: sha("[Unit]\n"), mode: "0644", owner: "0:0",
      resource: "unit:searxng", collision: "closure-relocate",
      replaced: fileValue("legacy searxng\n"), enabled: true,
      hasInstall: true, started: true, baseUnitState: "enabled",
      baseActiveState: "active", form: "copy"),
    LedgerEntry(class: lcEtcFile, path: Hosts, sha256: sha("legacy hosts\n"),
      mode: "0644", owner: "0:0", resource: "file:hosts", form: "copy",
      collision: "adopt", replaced: fileValue("legacy hosts\n")),
    LedgerEntry(class: lcEtcFile, path: Shells, sha256: sha("XKBLAYOUT=us\n"),
      mode: "0644", owner: "0:0", resource: "file:keyboard", form: "copy",
      collision: "adopt", replaced: fileValue("XKBLAYOUT=us\n")),
    LedgerEntry(class: lcUnitState, path: "systemd-timesyncd.service",
      unit: "systemd-timesyncd.service", resource: "state:timesyncd",
      unitState: "enabled", activeState: "active", baseUnitState: "enabled",
      baseActiveState: "active"),
    LedgerEntry(class: lcUnitState, path: "nut-monitor.service",
      unit: "nut-monitor.service", resource: "state:nut-monitor",
      unitState: "enabled", activeState: "active", baseUnitState: "enabled",
      baseActiveState: "active"),
    LedgerEntry(class: lcAccount, path: "user:nut", value: "nut:x:999",
      resource: "account:nut"),
    # A copy the legacy agent put in /etc/systemd/system over the package's
    # ssh.service, which was enabled and running before bootstrap; the
    # migration recorded it as it found it then (here: stopped).
    LedgerEntry(class: lcUnit, path: SshCopy, unit: "ssh.service",
      sha256: sha("[Unit]\nssh\n"), mode: "0644", owner: "0:0",
      resource: "unit:ssh", collision: "adopt",
      replaced: fileValue("legacy ssh\n"), baseUnitState: "disabled",
      baseActiveState: "inactive", form: "copy")])

proc later(gen: string): Ledger =
  ## A later generation: the migration's entries carried forward, and one
  ## object a later switch adopted (not the migration's).
  result = migrated(gen)
  result.entries.add(LedgerEntry(class: lcEtcFile, path: LaterAdopted,
    sha256: sha("later\n"), mode: "0644", owner: "0:0",
    resource: "file:later", form: "copy", collision: "adopt",
    replaced: fileValue("later\n")))

proc probe(): HostProbe =
  ## The host as it is now, under ``host``: the legacy agent's searxng unit
  ## with its enablement link, and the directory it created for dnsmasq.
  HostProbe(
    unitText: proc (path: string): string =
      if fileExists(host & path): readFile(host & path) else: "",
    installLinks: proc (unit, text: string): seq[string] =
      for l in installLinkPaths(unit, text): result.add(l.link),
    linkTarget: proc (path: string): string =
      if symlinkExists(host & path): expandSymlink(host & path) else: "",
    dirStat: proc (path: string): tuple[ok: bool; mode, owner: string] =
      if dirExists(host & path): (true, "0755", "0:0") else: (false, "", ""))

createDir(host & "/etc/dnsmasq-rpi2")
writeFile(host & DnsmasqConf, "dnsmasq\n")
createDir(host & "/etc/systemd/system/multi-user.target.wants")
writeFile(host & Searxng, "[Unit]\n[Install]\nWantedBy=multi-user.target\n")
createSymlink(Searxng, host & SearxngLink)

proc find(l: Ledger; class: LedgerClass; path: string): LedgerEntry =
  for e in l.entries:
    if e.class == class and e.path == path: return e
  raise newException(KeyError, "no " & $class & " " & path)

proc has(l: Ledger; class: LedgerClass; path: string): bool =
  for e in l.entries:
    if e.class == class and e.path == path: return true
  false

let candidates = migrationCandidates(migrated("genA"), gen0())

suite "the migration's adoptions, checked against the pre-bootstrap fingerprint":
  test "objects absent before bootstrap become first-touch absent":
    let a = annotatePreBootstrap(migrated("genA"), candidates, preBootstrap(),
                                 probe())
    let dns = a.ledger.find(lcEtcFile, DnsmasqConf)
    check dns.replaced == ""
    check dns.preserved.len > 0          # kept for the operator, not restored
    let sx = a.ledger.find(lcUnit, Searxng)
    check sx.replaced == ""
    check sx.baseUnitState == "" and sx.baseActiveState == ""
    # A unit-state requirement is not an object: left as recorded.
    let nut = a.ledger.find(lcUnitState, "nut-monitor.service")
    check nut == migrated("genA").find(lcUnitState, "nut-monitor.service")
    # The legacy agent's enablement link and directory are ledgered now.
    check a.ledger.has(lcInstallLink, SearxngLink)
    check a.ledger.find(lcInstallLink, SearxngLink).resource == "unit:searxng"
    check a.ledger.has(lcDir, "/etc/dnsmasq-rpi2")
    check not a.ledger.has(lcDir, "/etc/systemd/system/multi-user.target.wants")
    # The directory precedes what it holds (removal takes it last).
    var dirAt, fileAt = -1
    for i, e in a.ledger.entries:
      if e.class == lcDir and e.path == "/etc/dnsmasq-rpi2": dirAt = i
      if e.path == DnsmasqConf: fileAt = i
    check dirAt >= 0 and dirAt < fileAt
    check a.changed.len >= 5

  test "objects present before bootstrap keep their first touch; units take the base state":
    let a = annotatePreBootstrap(migrated("genA"), candidates, preBootstrap(),
                                 probe())
    check a.ledger.find(lcEtcFile, Shells).replaced == fileValue("XKBLAYOUT=us\n")
    check a.ledger.find(lcEtcFile, Hosts).replaced == fileValue("legacy hosts\n")
    check a.keptPresent.len == 1 and Hosts in a.keptPresent[0]
    check a.ledger.find(lcAccount, "user:nut").value == "nut:x:999"

  test "a copy over a package unit goes, and the package unit keeps its base state":
    let a = annotatePreBootstrap(migrated("genA"), candidates, preBootstrap(),
                                 probe())
    let ssh = a.ledger.find(lcUnit, SshCopy)
    check ssh.replaced == ""                       # the copy is deleted
    check ssh.baseUnitState == "enabled" and ssh.baseActiveState == "active"
    # A hand-back re-enables it and leaves it running (or restarts it from
    # the package's file); it never stops it.
    check unitHandBackAction(ssh.baseActiveState, "loaded", "active",
                             quiet = true) == ""
    check unitHandBackAction(ssh.baseActiveState, "loaded", "active",
                             quiet = false) == "restart"

  test "generation 0, the inputs and a later switch's adoptions are untouched":
    let l = later("genD")
    let a = annotatePreBootstrap(l, candidates, preBootstrap(), probe())
    for p in ["/repro", "/etc/repro"]:
      check a.ledger.find(lcRoot, p) == l.find(lcRoot, p)
    check a.ledger.find(lcEtcFile, Caches) == l.find(lcEtcFile, Caches)
    check a.ledger.find(lcEtcFile, LaterAdopted).replaced == fileValue("later\n")

  test "annotating twice changes nothing":
    let once = annotatePreBootstrap(migrated("genA"), candidates,
                                    preBootstrap(), probe())
    let twice = annotatePreBootstrap(once.ledger, candidates, preBootstrap(),
                                     probe())
    check render(twice.ledger) == render(once.ledger)
    check twice.changed.len == 0

suite "the migration's adopted kernel parameters":
  # The legacy agent set net.ipv4.ip_forward to 1 after bootstrap; before
  # bootstrap it was 0, and the fingerprint's sysctl component says so.
  proc sysctlFingerprint(): Fingerprint =
    result = preBootstrap()
    result.add(fcSysctl, "net.ipv4.ip_forward", "0")
    result.add(fcSysctl, "vm.swappiness", "60")
    # Field 3 is sized from memory: the fingerprint records it as "-".
    result.add(fcSysctl, "net.ipv4.tcp_rmem", "4096 131072 -")
    result.normalise()
  proc sysctlLedger(): Ledger =
    result = gen0()
    result.generation = "genA"
    for (key, applied, found) in [
        ("net/ipv4/ip_forward", "1", "1"),            # changed by the agent
        ("vm.swappiness", "10", "60"),                # as before bootstrap
        ("net.ipv4.tcp_rmem", "4096 87380 6291456",
         "4096 131072 6291456"),                      # unrecorded field only
        ("net.ipv4.tcp_wmem", "4096 16384 4194304",
         "4096 16384 4194304"),                       # not in the fingerprint
        ("net.core.somaxconn", "4096", "4096")]:      # not in the fingerprint
      result.entries.add(LedgerEntry(class: lcSysctl, path: key,
        value: applied, replaced: found, resource: "sysctl:" & key))
  proc changedTcpRmem(): Ledger =
    result = sysctlLedger()
    for e in result.entries.mitems:
      if e.path == "net.ipv4.tcp_rmem": e.replaced = "4096 87380 6291456"

  test "a parameter takes the fingerprint's value as its first touch":
    let l = sysctlLedger()
    let a = annotatePreBootstrap(l, migrationCandidates(l, gen0()),
                                 sysctlFingerprint(), probe())
    # The key in the profile's slash form is matched in the dotted one.
    check a.ledger.find(lcSysctl, "net/ipv4/ip_forward").replaced == "0"
    check a.ledger.find(lcSysctl, "net/ipv4/ip_forward").value == "1"
    check a.ledger.find(lcSysctl, "vm.swappiness").replaced == "60"
    # Only the fields the fingerprint records are compared, and they agree.
    check a.ledger.find(lcSysctl, "net.ipv4.tcp_rmem").replaced ==
      "4096 131072 6291456"
    # One the fingerprint does not record keeps the migration's value, and
    # is listed.
    check a.ledger.find(lcSysctl, "net.core.somaxconn").replaced == "4096"
    var listed = 0
    for k in a.keptPresent:
      if "net.core.somaxconn" in k or "net.ipv4.tcp_wmem" in k: inc listed
    check listed == 2
    var changed = 0
    for c in a.changed:
      if "sysctl" in c and "net/ipv4/ip_forward" in c: inc changed
    check changed == 1
    check a.changed.len == 1
    # Annotating twice changes nothing.
    let b = annotatePreBootstrap(a.ledger, migrationCandidates(l, gen0()),
                                 sysctlFingerprint(), probe())
    check render(b.ledger) == render(a.ledger)
    check b.changed.len == 0

  test "a recorded field the agent changed keeps the migration's value, listed":
    let l = changedTcpRmem()
    let a = annotatePreBootstrap(l, migrationCandidates(l, gen0()),
                                 sysctlFingerprint(), probe())
    check a.ledger.find(lcSysctl, "net.ipv4.tcp_rmem").replaced ==
      "4096 87380 6291456"
    var listed = false
    for k in a.keptPresent:
      if "net.ipv4.tcp_rmem" in k and "4096 131072 -" in k: listed = true
    check listed

suite "a hand-back after the annotation":
  test "removal deletes the legacy writes and restores what was there before":
    let a = annotatePreBootstrap(migrated("genA"), candidates, preBootstrap(),
                                 probe())
    let root = dir / "handback"
    createDir(root)
    # An absent-before object: removal deletes it; its preserved bytes stay.
    var dns = a.ledger.find(lcEtcFile, DnsmasqConf)
    dns.path = root / "dnsmasq.conf"
    writeFile(dns.path, "dnsmasq\n")
    dns.preserved = root / "preserved-dnsmasq"
    writeFile(dns.preserved, "dnsmasq\n")
    check restorePreserved(dns)
    check not fileExists(dns.path)
    check readFile(dns.preserved) == "dnsmasq\n"
    # Before the annotation the same removal put the legacy bytes back.
    var unannotated = migrated("genA").find(lcEtcFile, DnsmasqConf)
    unannotated.path = root / "dnsmasq-before.conf"
    unannotated.replaced = fileValue("dnsmasq\n", me)
    unannotated.preserved = dns.preserved
    writeFile(unannotated.path, "changed by the profile\n")
    check restorePreserved(unannotated)
    check readFile(unannotated.path) == "dnsmasq\n"
    # A present-before object: its first-touch bytes come back.
    var kb = a.ledger.find(lcEtcFile, Shells)
    kb.path = root / "keyboard"
    kb.replaced = fileValue("XKBLAYOUT=us\n", me)
    kb.preserved = root / "preserved-keyboard"
    writeFile(kb.preserved, "XKBLAYOUT=us\n")
    writeFile(kb.path, "XKBLAYOUT=bg\n")
    check restorePreserved(kb)
    check readFile(kb.path) == "XKBLAYOUT=us\n"

  test "a unit absent before bootstrap is stopped, not restarted":
    let a = annotatePreBootstrap(migrated("genA"), candidates, preBootstrap(),
                                 probe())
    let sx = a.ledger.find(lcUnit, Searxng)
    check unitHandBackAction(sx.baseActiveState, "loaded", "active",
                             quiet = true) == "stop"
    let before = migrated("genA").find(lcUnit, Searxng)
    check unitHandBackAction(before.baseActiveState, "loaded", "active",
                             quiet = true) == ""

  test "the fingerprint must be generation 0's pre-bootstrap one":
    check preBootstrapMismatch(preBootstrap(), gen0()) == ""
    var after = preBootstrap()
    after.add(fcEtc, Caches, fileValue("caches\n"))
    after.normalise()
    check Caches in preBootstrapMismatch(after, gen0())
    var rootsAfter = parseFingerprint(FingerprintHeader & "\n")
    rootsAfter.add(fcEtc, "/etc", "d 0755 0:0")
    rootsAfter.add(fcAddonRoots, "/repro", "dir 0755 0:0")
    rootsAfter.normalise()
    check "/repro" in preBootstrapMismatch(rootsAfter, gen0())
    check preBootstrapMismatch(Fingerprint(), gen0()).len > 0

# ---------------------------------------------------------------------------
# The migration switch carries the fingerprint (and refuses without it).
# ---------------------------------------------------------------------------

proc envelope(state, gen, previous: string; text = "") =
  writeGenerationEnvelope(pointerPath(state, gen), GenerationEnvelope(
    schemaVersion: 2, generationId: gen, activationTimestamp: getTime().toUnix(),
    hostIdentity: "rpi2", profileText: text, previousGenerationId: previous))

proc writeGen(state: string; l: Ledger; previous: string; migratedFrom = "") =
  envelope(state, l.generation, previous)
  writeLedger(generationLedgerPath(state, l.generation), l)
  if migratedFrom.len > 0:
    writeFile(agentRecordPath(state, l.generation), render(AgentRecord(
      deploymentId: "high-mem-server-9", sequence: 9,
      migratedFrom: migratedFrom)))

suite "the migration switch":
  proc legacyState(): string =
    result = dir / "legacy-" & $epochTime()
    createDir(result)
    envelope(result, "legacy0001", "", "profile text")
    createSymlink("generations/legacy0001", result / "current")
    # The legacy agent applied a generation, so it wrote its floor (spec
    # §9.1, G58): without one the migration refuses for the lost floor.
    createDir(result / "deploy-agent")
    writeFile(result / "deploy-agent" / "rpi2.seq", "9\n")

  test "a migration without the pre-bootstrap fingerprint refuses":
    let state = dir / "mig-none"
    createDir(state / "addon")
    writeGen(state, gen0(), "")
    writeLedger(ledgerCopyPath(state), gen0())
    var called = false
    let fn: AddonApplyFn = proc (o: AddonApplyOptions): AddonApplyResult =
      called = true
    var msg = ""
    try:
      discard migrateLegacyAgentState(state, legacyState(), "rpi2", "rpi2",
                                      apply = fn)
    except AddonApplyError as e:
      msg = e.msg
    check "needs generation 0's pre-bootstrap fingerprint" in msg
    check not called

  test "a fingerprint taken after bootstrap refuses":
    let state = dir / "mig-after"
    createDir(state / "addon")
    writeGen(state, gen0(), "")
    writeLedger(ledgerCopyPath(state), gen0())
    var after = preBootstrap()
    after.add(fcEtc, Caches, fileValue("caches\n"))
    after.normalise()
    writeFile(preBootstrapFingerprintPath(state), render(after))
    var called = false
    let fn: AddonApplyFn = proc (o: AddonApplyOptions): AddonApplyResult =
      called = true
    var msg = ""
    try:
      discard migrateLegacyAgentState(state, legacyState(), "rpi2", "rpi2",
                                      apply = fn)
    except AddonApplyError as e:
      msg = e.msg
    check "is not generation 0's pre-bootstrap fingerprint" in msg
    check not called

  test "with the fingerprint the switch is handed it":
    let state = dir / "mig-ok"
    createDir(state / "addon")
    writeGen(state, gen0(), "")
    writeLedger(ledgerCopyPath(state), gen0())
    writeFile(preBootstrapFingerprintPath(state), render(preBootstrap()))
    var seen = ""
    let fn: AddonApplyFn = proc (o: AddonApplyOptions): AddonApplyResult =
      seen = o.preBootstrapBase
    discard migrateLegacyAgentState(state, legacyState(), "rpi2", "rpi2",
                                    apply = fn)
    check seen == render(preBootstrap())
    var planned = ""
    let pfn: AddonApplyFn = proc (o: AddonApplyOptions): AddonApplyResult =
      planned = o.preBootstrapBase
    discard planLegacyMigration(state, legacyState(), "rpi2", "rpi2",
                                apply = pfn)
    check planned == seen

# ---------------------------------------------------------------------------
# The one-time re-annotation of an rpi2-shape state directory.
# ---------------------------------------------------------------------------

proc rpi2State(name: string): tuple[state, fp: string] =
  ## Generation 0, the migration generation A, B, and the current D.
  let state = dir / name
  createDir(state / "addon")
  writeGen(state, gen0(), "")
  writeGen(state, migrated("genA"), "gen0", migratedFrom = "3e5d5b2d")
  writeGen(state, migrated("genB"), "genA")
  let d = later("genD")
  writeGen(state, d, "genB")
  writeLedger(ledgerCopyPath(state), d)
  let fp = dir / (name & ".fingerprint")
  writeFile(fp, render(preBootstrap()))
  (state, fp)

proc snapshot(state: string): string =
  ## Every ledger and record under the state directory, for "nothing
  ## was written".
  for p in walkDirRec(state):
    result.add(p & "\n" & readFile(p) & "\n")

suite "the one-time re-annotation":
  test "a dry run writes nothing and reports what would change":
    let (state, fp) = rpi2State("re-dry")
    let before = snapshot(state)
    let r = runHandbackReannotate(state, fp, dryRun = true, probe = probe())
    check r.migrationGeneration == "genA" and r.gen0 == "gen0"
    check r.changed.len > 0 and r.written.len == 0
    check snapshot(state) == before

  test "it rewrites the ledger copy once and leaves the committed ledgers":
    let (state, fp) = rpi2State("re-apply")
    var committed: seq[string]
    for g in ["gen0", "genA", "genB", "genD"]:
      committed.add(readFile(generationLedgerPath(state, g)))
    let copyBefore = readFile(ledgerCopyPath(state))
    let r = runHandbackReannotate(state, fp, dryRun = false, probe = probe())
    check r.written == @[ledgerCopyPath(state)]
    for i, g in ["gen0", "genA", "genB", "genD"]:
      check readFile(generationLedgerPath(state, g)) == committed[i]
    let copy = readLedger(ledgerCopyPath(state))
    check copy.find(lcEtcFile, DnsmasqConf).replaced == ""
    check copy.find(lcUnit, Searxng).baseActiveState == ""
    check copy.has(lcInstallLink, SearxngLink)
    check copy.find(lcEtcFile, LaterAdopted).replaced == fileValue("later\n")
    let perms = getFilePermissions(ledgerCopyPath(state))
    check fpGroupRead notin perms and fpOthersRead notin perms
    check readFile(state / "addon" / OriginalLedgerName) == copyBefore
    check readFile(preBootstrapFingerprintPath(state)) == readFile(fp)
    # Idempotent: the second run finds nothing to change.
    let after = snapshot(state)
    let again = runHandbackReannotate(state, fp, dryRun = false, probe = probe())
    check again.written.len == 0 and again.changed.len == 0
    check snapshot(state) == after

  test "a corrupt ledger copy is refused with nothing written":
    let (state, fp) = rpi2State("re-corrupt")
    writeFile(ledgerCopyPath(state), "# repro-addon-ledger v4\nnot a ledger\n")
    let before = snapshot(state)
    expect HandbackError:
      discard runHandbackReannotate(state, fp, false, probe())
    check snapshot(state) == before

  test "a copy that is not the current generation's ledger is refused":
    let (state, fp) = rpi2State("re-mismatch")
    var l = readLedger(ledgerCopyPath(state))
    l.entries.setLen(l.entries.len - 1)
    writeLedger(ledgerCopyPath(state), l)
    let before = snapshot(state)
    expect HandbackError:
      discard runHandbackReannotate(state, fp, false, probe())
    check snapshot(state) == before

  test "a missing or post-bootstrap fingerprint is refused":
    let (state, fp) = rpi2State("re-fp")
    let before = snapshot(state)
    expect HandbackError:
      discard runHandbackReannotate(state, dir / "no-such.fingerprint", false,
                                    probe())
    var after = preBootstrap()
    after.add(fcEtc, Caches, fileValue("caches\n"))
    after.normalise()
    writeFile(fp, render(after))
    expect HandbackError:
      discard runHandbackReannotate(state, fp, false, probe())
    writeFile(fp, "not a fingerprint\n")
    expect HandbackError:
      discard runHandbackReannotate(state, fp, false, probe())
    check snapshot(state) == before

  test "a host that was never migrated is refused":
    let (state, fp) = rpi2State("re-unmigrated")
    removeFile(agentRecordPath(state, "genA"))
    let before = snapshot(state)
    expect HandbackError:
      discard runHandbackReannotate(state, fp, false, probe())
    check snapshot(state) == before

  test "a different fingerprint than the one recorded is refused":
    let (state, fp) = rpi2State("re-other")
    discard runHandbackReannotate(state, fp, false, probe())
    var other = preBootstrap()
    other.add(fcEtc, "/etc/other", fileValue("x\n"))
    other.normalise()
    let fp2 = dir / "other.fingerprint"
    writeFile(fp2, render(other))
    let before = snapshot(state)
    expect HandbackError:
      discard runHandbackReannotate(state, fp2, false, probe())
    check snapshot(state) == before

removeDir(dir)
