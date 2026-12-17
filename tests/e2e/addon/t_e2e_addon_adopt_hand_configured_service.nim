## Gate ``e2e_addon_adopt_hand_configured_service`` (milestone A13; ReproOS
## Add-On Mode §11.2, §13 decision 40).
##
## The fixture is two services hand-configured as rpi2's would be
## (decision 40), built in the guest the way an operator builds them:
##
## - ``alertmanager``: ``prometheus-alertmanager`` installed from apt (the
##   package's own unit disabled), a hand-written unit in
##   ``/etc/systemd/system``, its environment file in ``/etc/default``, its
##   configuration in ``/etc/alertmanager`` and its data in
##   ``/var/lib/alertmanager`` -- with real state in it: a silence created
##   through the API, snapshotted by a restart;
## - ``vaultwarden``: a binary copied to ``/usr/local/bin`` by hand, an
##   account made with ``useradd``, a tmpfiles fragment for its data
##   directory (named ``repro-vaultwarden.conf``, as the add-on's tmpfiles
##   class names its own), an environment file holding the admin token,
##   and its unit;
## - a local drop-in over the package's own ``prometheus-alertmanager``
##   unit, ``50-repro-nice.conf``.
##
## Then, on a bootstrapped add-on host:
##
## 1. **Describe.** ``repro system addon import --unit`` for each. The host
##    fingerprint is identical before and after (the import wrote nothing),
##    and each skeleton flags what it must: the distribution binary and its
##    package, the hand-installed binary, the admin token as a secret (the
##    environment file holding it is not declared, and the token is in no
##    skeleton), the package unit, the accounts and the state directories.
## 2. **Plan and adopt.** The two skeletons, as one profile, plan as
##    adoptions only (no create, update or reconcile), and the apply
##    commits a generation whose ledger records every pre-existing object
##    with the digest it had and ``collision = adopt`` -- the units, the
##    configuration files, the tmpfiles fragment (whose adoption runs
##    ``systemd-tmpfiles --create``) and the drop-in. The fingerprint is
##    unchanged but for the static tree link the commit moves, neither
##    service was restarted (its ``InvocationID`` is the same), and neither
##    state directory changed.
## 3. **Converge.** The hardened definitions: each service from a store
##    closure (alertmanager's apt closure from the archive; vaultwarden's
##    binary as a fixture ``.deb``, one-member closure), confinement, the
##    admin token as a credential instead of an environment line, the
##    account as a sysusers entry, the data directories in tmpfiles rules
##    and ``stateDirectories``. Both units then run from ``/repro/store``
##    and pass their health checks, and each data directory is
##    byte-identical (``repro system addon state digest``, every entry's
##    content, mode and owner) to what it was before the converge.
## 4. **Rollback.** ``repro system rollback`` to the adopted generation
##    puts the operator's own unit bytes back (the ledger kept them) and
##    the environment file the converge reconciled (its preserved bytes,
##    restored before the operator's unit starts), the services are
##    healthy again, and the data directories are still the same. The
##    vaultwarden process the rollback itself started (both services are
##    stopped before it; its start falls inside the rollback's window, with
##    no restart since) holds the operator's ``ADMIN_TOKEN=`` in its
##    environment as soon as the rollback returns, and the same process
##    accepts that token on ``/admin``.
##
## Falsifying mutations:
## - ``REPRO_ADDON_MUTATION=restore-after-start`` (the switch puts the
##   operator's environment file back only after it started the units, the
##   order before the A13 review). In the link form (the add-on's ``/etc``
##   objects as links into the static tree, as this gate's bases had them
##   before §13 decision 206) the file is missing when the rollback starts
##   the operator's vaultwarden, the start fails and the rollback with it:
##   "the rollback itself started the operator's vaultwarden" is red. In
##   the copy form (decision 206: Debian, Ubuntu, Raspberry Pi OS, so every
##   base this gate runs on now) the file is present but still holds
##   the converged generation's bytes, which carry no ``ADMIN_TOKEN=``:
##   vaultwarden starts on them and answers ``/alive``, and the late
##   restore then writes the operator's bytes, so the file and the health
##   checks read as the product's do afterwards. "the vaultwarden the
##   rollback started loaded the restored environment file" reads the
##   started process's own environment and is red (issue
##   ``2026-12-17-the-adopt-gate-cannot-tell-a-restore-after-start-on-a-copy-form-base``);
## - ``REPRO_ADDON_MUTATION=import-writes-skeleton`` (the import keeps a copy
##   of its skeleton under ``/etc``): step 1's fingerprint differs; red.
## - ``REPRO_ADDON_MUTATION=narrowed-live-set`` (the switch holds, reloads
##   and judges the carried-state live set only when it writes a unit file;
##   spec §11.1, A13 review rounds 7 and 8): case 2e's credentials-only
##   switch (a rollback between two generations of one profile text that
##   differ only in the probe's credential) restarts its probe on the root
##   definition the operator left loaded, and its uid marker reads 0; red.
##   Case 2d stays green under it (its dependency restart's unit driver
##   reloads systemd).
## - ``REPRO_A13_MUTATION=converge-touches-state`` (gate-level: the converged
##   tmpfiles rule for alertmanager's directory names mode 0700 instead of
##   the directory's 0750): the converge changes the directory, step 3's
##   digest differs; red. This is the vacuity guard of the state check.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1`` and ``REPRO_A12_PACKAGES`` (the
## reprobuild-packages checkout the vaultwarden binary was built in).
## Bases: ``REPRO_ADDON_BASES`` (amd64: the fixture ``.deb`` is amd64).
## apt reaches only the time-shifted snapshot mirror, at
## ``MirrorStamp``.
##
## *Mocking.* None: stock images, the real archive (through its snapshot
## service), real units and the real add-on.

import std/[json, os, sets, strutils, times, unittest]

import repro_test_support/reasoned_skip
import repro_infra
import repro_addon/[fingerprint, ledger]
import repro_dsl_stdlib/packages/apt_closure

import ./addon_testbed
import ./deb_fixture_support
import ./reference_services
import ./snapshot_mirror
import ./upgrade_support
import ./adopt_gate_source

const
  Gate = "e2e_addon_adopt_hand_configured_service"
  MirrorStamp* = "20261028T000000Z"
    ## After every amd64 base image's date: the archive as the images'
    ## packages left it, plus prometheus-alertmanager.

  AmUnit* = """[Unit]
Description=Alertmanager (configured by hand)
After=network-online.target

[Service]
User=prometheus
Group=prometheus
EnvironmentFile=/etc/default/alertmanager
ExecStart=/usr/bin/prometheus-alertmanager --config.file=/etc/alertmanager/alertmanager.yml --storage.path=/var/lib/alertmanager $ARGS
Restart=on-failure

[Install]
WantedBy=multi-user.target
"""
  AmDefault* = "# Set by hand.\nARGS=\"--web.listen-address=127.0.0.1:9093 --cluster.listen-address=\"\n"
  AmConfig* = "route:\n  receiver: \"null\"\nreceivers:\n  - name: \"null\"\n"
  AmState* = "/var/lib/alertmanager"
  VwUnit* = """[Unit]
Description=Vaultwarden (installed by hand)
After=network-online.target

[Service]
User=vaultwarden
Group=vaultwarden
EnvironmentFile=/etc/vaultwarden/vaultwarden.env
ExecStart=/usr/local/bin/vaultwarden
WorkingDirectory=/var/lib/vaultwarden
Restart=on-failure

[Install]
WantedBy=multi-user.target
"""
  VwEnvBase* = "DATA_FOLDER=/var/lib/vaultwarden\nROCKET_ADDRESS=127.0.0.1\n" &
    "ROCKET_PORT=8000\nWEB_VAULT_ENABLED=false\n"
  VwTmpfiles* = "d /var/lib/vaultwarden 0700 vaultwarden vaultwarden -\n"
  AmDropInDir* = "/etc/systemd/system/prometheus-alertmanager.service.d"
  AmDropIn* = "[Service]\nNice=5\n"
  VwState* = "/var/lib/vaultwarden"

type MutationStop = object of CatchableError
  ## Raised by a gate's step under a mutation once a step is red.

proc gateMutation*(): string = getEnv("REPRO_A13_MUTATION")

proc buildAlertmanager*(g: Guest; step: StepFn) =
  ## alertmanager, configured by hand from apt's package.
  let inst = g.exec("DEBIAN_FRONTEND=noninteractive apt-get install -y " &
    "--no-install-recommends prometheus-alertmanager 2>&1", timeoutSec = 1800)
  step("operator: apt installs prometheus-alertmanager", inst.exitCode == 0,
       inst.stdout.splitLines()[^min(5, inst.stdout.splitLines().len) .. ^1].join("\n"))
  discard g.run("systemctl disable --now prometheus-alertmanager.service")
  # A local drop-in over the package's own unit, named as the add-on
  # names its drop-ins (adopted as a `systemd.systemDropIn`).
  writeFile(g.runDir / "am.dropin", AmDropIn)
  discard g.run("mkdir -p " & AmDropInDir)
  g.copyTo(g.runDir / "am.dropin", AmDropInDir & "/50-repro-nice.conf")
  discard g.run("chmod 0644 " & AmDropInDir & "/50-repro-nice.conf && " &
    "systemctl daemon-reload")
  writeFile(g.runDir / "am.service", AmUnit)
  writeFile(g.runDir / "am.default", AmDefault)
  writeFile(g.runDir / "am.yml", AmConfig)
  discard g.run("mkdir -p /etc/alertmanager " & AmState & " && chown " &
    "prometheus:prometheus " & AmState & " && chmod 0750 " & AmState)
  g.copyTo(g.runDir / "am.service", "/etc/systemd/system/alertmanager.service")
  g.copyTo(g.runDir / "am.default", "/etc/default/alertmanager")
  g.copyTo(g.runDir / "am.yml", "/etc/alertmanager/alertmanager.yml")
  discard g.run("chmod 0644 /etc/systemd/system/alertmanager.service " &
    "/etc/default/alertmanager /etc/alertmanager/alertmanager.yml && " &
    "systemctl daemon-reload && systemctl enable --now alertmanager.service")
  let up = g.exec("for i in $(seq 1 60); do curl -sf -o /dev/null " &
    "http://127.0.0.1:9093/-/healthy && exit 0; sleep 1; done; exit 1")
  step("operator: alertmanager is up", up.exitCode == 0,
       g.exec("journalctl -u alertmanager --no-pager -n 30").stdout)
  # Real state: a silence, snapshotted to the data directory by a restart.
  let sil = g.exec("curl -sf -XPOST -H 'Content-Type: application/json' " &
    "http://127.0.0.1:9093/api/v2/silences -d '{\"matchers\":[{\"name\":" &
    "\"alertname\",\"value\":\"A13Adoption\",\"isRegex\":false}]," &
    "\"startsAt\":\"2026-01-01T00:00:00Z\",\"endsAt\":\"2036-01-01T00:00:00Z\"," &
    "\"createdBy\":\"operator\",\"comment\":\"kept across adoption\"}'")
  discard g.run("systemctl restart alertmanager.service; sleep 2")
  let files = g.exec("ls " & AmState).stdout
  step("operator: alertmanager holds state (a silence, snapshotted)",
       sil.exitCode == 0 and "silences" in files, sil.stdout & "\n" & files)

proc buildVaultwarden*(g: Guest; adminToken: string; step: StepFn) =
  ## vaultwarden, installed by hand from a downloaded binary.
  g.copyTo(vaultwardenBinary(), "/usr/local/bin/vaultwarden")
  writeFile(g.runDir / "vw.service", VwUnit)
  writeFile(g.runDir / "vw.env", VwEnvBase & "ADMIN_TOKEN=" & adminToken & "\n")
  writeFile(g.runDir / "vw.tmpfiles", VwTmpfiles)
  discard g.run("chmod 0755 /usr/local/bin/vaultwarden && useradd --system " &
    "--home-dir " & VwState & " --no-create-home --shell /usr/sbin/nologin " &
    "vaultwarden && mkdir -p /etc/vaultwarden")
  g.copyTo(g.runDir / "vw.service", "/etc/systemd/system/vaultwarden.service")
  g.copyTo(g.runDir / "vw.env", "/etc/vaultwarden/vaultwarden.env")
  g.copyTo(g.runDir / "vw.tmpfiles", "/etc/tmpfiles.d/repro-vaultwarden.conf")
  discard g.run("chmod 0644 /etc/systemd/system/vaultwarden.service " &
    "/etc/tmpfiles.d/repro-vaultwarden.conf && chmod 0600 " &
    "/etc/vaultwarden/vaultwarden.env && systemd-tmpfiles --create " &
    "/etc/tmpfiles.d/repro-vaultwarden.conf && systemctl daemon-reload && " &
    "systemctl enable --now vaultwarden.service")
  let up = g.exec("for i in $(seq 1 60); do curl -sf -o /dev/null " &
    "http://127.0.0.1:8000/alive && exit 0; sleep 1; done; exit 1")
  let files = g.exec("ls " & VwState).stdout
  step("operator: vaultwarden is up and holds state", up.exitCode == 0 and
       "db.sqlite3" in files,
       files & "\n" & g.exec("journalctl -u vaultwarden --no-pager -n 30").stdout)

proc mergeSkeletons*(texts: openArray[string]): string =
  ## One profile from several skeletons: their resources in order, the
  ## union of their managed prefixes.
  var merged: SystemProfile
  var prefixes: seq[string]
  for t in texts:
    let p = parseSystemProfile(t)
    merged.resources.add(p.resources)
    for x in p.addOn.managedEtcPrefixes:
      if x notin prefixes: prefixes.add(x)
  if prefixes.len > 0:
    merged.addOn = AddOnSettings(declared: true, managedEtcPrefixes: prefixes)
  renderProfileText(merged)

proc planVerdicts*(planOutput: string): seq[(string, string)] =
  ## (verdict, address) of each collision report line.
  var inReport = false
  for line in planOutput.splitLines():
    if line.startsWith("collision report"):
      inReport = true
      continue
    if inReport:
      if line.startsWith("  ") and not line.startsWith("    "):
        let f = line.strip().split('\t')
        if f.len >= 4: result.add((f[0], f[3]))
      elif not line.startsWith("    "):
        inReport = false

proc stateDigest*(g: Guest; repro, dir: string): string =
  g.run(repro & " system addon state digest " & dir).strip()

proc invocation(g: Guest; unit: string): string =
  g.run("systemctl show -P InvocationID " & unit).strip()

proc healthy(g: Guest; url: string): bool =
  g.exec("for i in $(seq 1 60); do curl -sf -o /dev/null " & url &
         " && exit 0; sleep 1; done; exit 1").exitCode == 0

proc q(s: string): string = quoteSystemValue(s)

proc convergedProfile*(amLock, vwLock: string; amTmpfilesMode: string): string =
  ## The hardened definitions (§11.2 step 4).
  let amUnit = """[Unit]
Description=Alertmanager (converged)
After=network-online.target

[Service]
User=prometheus
Group=prometheus
EnvironmentFile=/etc/default/alertmanager
ExecStart=/usr/bin/prometheus-alertmanager --config.file=/etc/alertmanager/alertmanager.yml --storage.path=/var/lib/alertmanager $ARGS
Restart=on-failure
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/alertmanager

[Install]
WantedBy=multi-user.target
"""
  let vwUnit = """[Unit]
Description=Vaultwarden (converged)
After=network-online.target

[Service]
User=vaultwarden
Group=vaultwarden
EnvironmentFile=/etc/vaultwarden/vaultwarden.env
Environment=ADMIN_TOKEN_FILE=%d/admin-token
ExecStart=/usr/bin/vaultwarden
WorkingDirectory=/var/lib/vaultwarden
Restart=on-failure
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
ReadWritePaths=/var/lib/vaultwarden

[Install]
WantedBy=multi-user.target
"""
  "addOn {\n  managedEtcPrefixes = [\"/etc/alertmanager/alertmanager.yml\", " &
    "\"/etc/default/alertmanager\", \"/etc/vaultwarden/vaultwarden.env\"]\n}\n\n" &
  "secrets.secretFile {\n  service = \"vaultwarden\"\n  name = \"admin-token\"\n}\n\n" &
  "systemd.systemDropIn {\n  unit = \"prometheus-alertmanager.service\"\n" &
    "  name = \"nice\"\n  content = " & q(AmDropIn) & "\n}\n\n" &
  "fs.systemFile {\n  path = \"/etc/default/alertmanager\"\n  content = " &
    q(AmDefault) & "\n}\n\n" &
  "fs.systemFile {\n  path = \"/etc/alertmanager/alertmanager.yml\"\n  content = " &
    q(AmConfig) & "\n}\n\n" &
  "linux.tmpfilesRule {\n  name = \"repro-alertmanager.conf\"\n  content = " &
    q("d " & AmState & " " & amTmpfilesMode & " prometheus prometheus -\n") &
    "\n}\n\n" &
  "systemd.systemUnit {\n  name = \"alertmanager.service\"\n  content = " &
    q(amUnit) & "\n  aptClosureLock = " & q(amLock) &
    "\n  healthCheck = \"http://127.0.0.1:9093/-/healthy\"\n" &
    "  floorExceptions = [\"UMask: alertmanager rewrites its snapshots; " &
    "they keep the modes the service gave them before the converge\"]\n" &
    "  stateDirectories = [\"carry:" & AmState & "\"]\n" &
    "  depends_on = [\"fs.systemFile:/etc/default/alertmanager\", " &
    "\"fs.systemFile:/etc/alertmanager/alertmanager.yml\", " &
    "\"linux.tmpfilesRule:repro-alertmanager.conf\"]\n}\n\n" &
  "linux.sysusersEntry {\n  name = \"vaultwarden\"\n  description = " &
    "\"Vaultwarden\"\n  home = \"" & VwState & "\"\n}\n\n" &
  "linux.tmpfilesRule {\n  name = \"repro-vaultwarden.conf\"\n  content = " &
    q(VwTmpfiles) & "\n}\n\n" &
  "fs.systemFile {\n  path = \"/etc/vaultwarden/vaultwarden.env\"\n  content = " &
    q(VwEnvBase) & "\n}\n\n" &
  "systemd.systemUnit {\n  name = \"vaultwarden.service\"\n  content = " &
    q(vwUnit) & "\n  aptClosureLock = " & q(vwLock) &
    "\n  credentials = [\"admin-token\"]" &
    "\n  healthCheck = \"http://127.0.0.1:8000/alive\"\n" &
    "  stateDirectories = [\"carry:" & VwState & "\"]\n" &
    "  depends_on = [\"fs.systemFile:/etc/vaultwarden/vaultwarden.env\", " &
    "\"linux.tmpfilesRule:repro-vaultwarden.conf\", " &
    "\"linux.sysusersEntry:vaultwarden\"]\n}\n"

proc vaultwardenDeb*(work: string): tuple[path: string; lock: AptClosureLock] =
  ## The hand-installed binary packaged as it would be for the store: a
  ## fixture ``.deb`` with ``/usr/bin/vaultwarden``, pinned by a one-member
  ## closure lock.
  result.path = work / "vaultwarden-a13_1.0-1_amd64.deb"
  writeDeb(result.path, @[dir("./"), dir("./usr/"), dir("./usr/bin/"),
    ("./usr/bin/vaultwarden", '0', 0o755, readFile(vaultwardenBinary()), "")])
  result.lock = fixtureLock("vaultwarden-a13", result.path)

proc runBase(m: SnapshotMirror; b: BaseImage; record: JsonNode): seq[string] =
  var g: Guest
  let steps = newJArray()
  var fails: seq[string]
  proc stepNoStop(name: string; ok: bool; detail: string) =
    steps.add(%*{"step": name, "ok": ok, "detail": detail})
    if not ok:
      fails.add(b.name & ": " & name & ": " & detail)
  proc step(name: string; ok: bool; detail: string) =
    stepNoStop(name, ok, detail)
    # Under a falsifying mutation the first red step is the verdict;
    # the rest of the run would only spend a VM slot.
    if not ok and (mutation().len > 0 or gateMutation().len > 0):
      raise newException(MutationStop, name)
  try:
    g = newMirroredGuest(b, m, diskGiB = 10)
    g.boot()
    g.prepareMirroredBase(m)
    let (repro, sha) = g.installArtefact()
    record["artefactSha256"] = %sha
    let adminToken = "a13-admin-" & $epochTime().int64
    g.buildAlertmanager(step)
    g.buildVaultwarden(adminToken, step)
    if fails.len > 0: return fails
    if not g.bootstrapAddon(repro, step): return fails

    # --- 1. Describe: nothing written.
    let f0 = g.takeFingerprint(repro)
    let skAm = g.exec(repro & " system addon import --unit alertmanager.service")
    let skVw = g.exec(repro & " system addon import --unit vaultwarden.service")
    let skPk = g.exec(repro & " system addon import --unit " &
                      "prometheus-alertmanager.service")
    let f1 = g.takeFingerprint(repro)
    step("import describes the three units", skAm.exitCode == 0 and
         skVw.exitCode == 0 and skPk.exitCode == 0,
         skAm.stderr & skVw.stderr & skPk.stderr)
    let same = identityReport(f0, f1)
    step("import wrote nothing (fingerprint identical)", same.ok, same.text)
    record["skeletons"] = %*{"alertmanager": skAm.stdout,
                             "vaultwarden": skVw.stdout,
                             "prometheus-alertmanager": skPk.stdout}
    step("the admin token is in no skeleton (its file is shown with a " &
         "placeholder)", adminToken notin skVw.stdout and
         "ADMIN_TOKEN=<secret" in skVw.stdout, "")
    for (sk, needles) in [
        (skAm.stdout, @["# FLAG: binary:", "/usr/bin/prometheus-alertmanager",
                        "package prometheus-alertmanager"]),
        (skAm.stdout, @["# FLAG: state: " & AmState]),
        (skAm.stdout, @["# FLAG: account: prometheus"]),
        (skVw.stdout, @["# FLAG: binary:", "/usr/local/bin/vaultwarden",
                        "no package"]),
        (skVw.stdout, @["# FLAG: secret:", "ADMIN_TOKEN"]),
        (skVw.stdout, @["# FLAG: state: " & VwState]),
        (skPk.stdout, @["# FLAG: unit: prometheus-alertmanager.service"])]:
      var all = true
      for n in needles:
        if n notin sk: all = false
      step("the skeleton flags " & needles.join(" "), all, "")
    if fails.len > 0: return fails

    # --- 2. Plan and adopt: adoptions only, zero writes, no restart.
    let skeleton = mergeSkeletons([skAm.stdout, skVw.stdout, skPk.stdout])
    let plan = g.planProfile(repro, "skeleton", skeleton)
    let verdicts = planVerdicts(plan.stdout)
    var declared = initHashSet[string]()
    for r in parseSystemProfile(skeleton).resources: declared.incl(r.address)
    var nonAdopt: seq[string]
    var adopted = initHashSet[string]()
    for (v, a) in verdicts:
      if a in declared:
        if v != "adopt": nonAdopt.add(v & " " & a)
        else: adopted.incl(a)
      elif v != "no-op":
        # The add-on's own objects (generation 0) are planned too; an
        # adoption must leave every one of them as it is.
        nonAdopt.add(v & " " & a)
    let wantAdopted = ["systemUnit:alertmanager.service",
      "systemFile:/etc/default/alertmanager",
      "systemFile:/etc/alertmanager/alertmanager.yml",
      "systemUnit:vaultwarden.service",
      "tmpfilesRule:repro-vaultwarden.conf",
      "systemDropIn:prometheus-alertmanager.service/nice"]
    var missing: seq[string]
    for a in wantAdopted:
      if a notin adopted: missing.add(a)
    step("the skeleton plans as adoptions only", plan.exitCode == 0 and
         nonAdopt.len == 0 and missing.len == 0,
         "not adopt: " & $nonAdopt & "\nmissing: " & $missing & "\n" &
         plan.stdout & plan.stderr)
    let shas = g.run("sha256sum /etc/systemd/system/alertmanager.service " &
      "/etc/default/alertmanager /etc/alertmanager/alertmanager.yml " &
      "/etc/systemd/system/vaultwarden.service " &
      "/etc/tmpfiles.d/repro-vaultwarden.conf " & AmDropInDir & "/50-repro-nice.conf")
    # Adopting the tmpfiles fragment runs `systemd-tmpfiles --create` on
    # it; the state it names must not change. (Taken with the services
    # stopped, as alertmanager snapshots on shutdown; started again before
    # their invocations are read.)
    discard g.run("systemctl stop alertmanager.service vaultwarden.service")
    let a0Am = g.stateDigest(repro, AmState)
    let a0Vw = g.stateDigest(repro, VwState)
    discard g.run("systemctl start alertmanager.service vaultwarden.service")
    let invAm = g.invocation("alertmanager.service")
    let invVw = g.invocation("vaultwarden.service")
    let ledgerBefore = g.ledgerOf()
    let ad = g.applyProfile(repro, "skeleton", skeleton)
    step("the adoption applies", ad.exitCode == 0, ad.stdout & ad.stderr)
    let f2 = g.takeFingerprint(repro)
    let zero = identityReport(f1, f2, ["etc:/etc/repro/static"])
    step("adoption wrote nothing (fingerprint identical but the static link)",
         zero.ok, zero.text)
    step("adoption restarted nothing", g.invocation("alertmanager.service") ==
         invAm and g.invocation("vaultwarden.service") == invVw,
         invAm & " " & invVw)
    discard g.run("systemctl stop alertmanager.service vaultwarden.service")
    step("adoption changed neither service's state directory",
         g.stateDigest(repro, AmState) == a0Am and
         g.stateDigest(repro, VwState) == a0Vw, "")
    discard g.run("systemctl start alertmanager.service vaultwarden.service")
    let led = parseLedger(g.ledgerOf())
    var unmatched: seq[string]
    for line in shas.splitLines():
      let f = line.splitWhitespace()
      if f.len != 2: continue
      var ok = false
      for e in led.entries:
        if e.path == f[1] and e.sha256 == f[0] and e.collision == "adopt":
          ok = true
      if not ok: unmatched.add(f[1])
    step("the ledger records each pre-existing object, adopted, at the " &
         "digest it had", unmatched.len == 0,
         $unmatched & "\n" & g.ledgerOf())
    record["ledgerBeforeAdoptionBytes"] = %ledgerBefore.len
    if fails.len > 0: return fails

    # --- 2b. An operator edits an adopted file (§13 decision 50, amended
    # 2026-11-06 by the owner; §13 decision 61, decided 2026-11-07 by the
    # owner; spec §4.3): the next switch refuses, naming both remedies;
    # `repro system adopt` refuses while the profile still declares the old
    # bytes, printing the resource to put in it; once the profile declares
    # the edit, the adopt records it and every later switch keeps it. No
    # switch ever writes the old bytes back over the edit. Falsifiers (the
    # add-on builds): owned-drift-not-adoptable, and adopt-without-profile
    # (decision 50's first amendment: the adopt takes the edit while the
    # profile still has the old bytes, and the next switch silently reverts
    # it).
    var amAddress = ""
    for e in led.entries:
      if e.path == "/etc/default/alertmanager": amAddress = e.resource
    step("the adopted /etc/default/alertmanager has an address", amAddress.len > 0,
         g.ledgerOf())
    discard g.run("printf '# edited by the operator\\n' >> /etc/default/alertmanager")
    let edited = g.run("sha256sum /etc/default/alertmanager | cut -d' ' -f1").strip()
    let editedBytes = g.run("cat /etc/default/alertmanager")
    let re0 = g.applyProfile(repro, "skeleton", skeleton)
    let reOut = re0.stdout & re0.stderr
    step("after the edit, the switch refuses with EDrift naming `repro " &
         "system adopt` and --reconcile-drift", re0.exitCode != 0 and
         "EDrift" in reOut and ("repro system adopt " & amAddress) in reOut and
         "--reconcile-drift" in reOut, reOut)
    # The resource as the profile must now declare it: the edited bytes.
    # The operator's update replaces that one stanza in the profile, every
    # other byte kept (the profile's `addOn` block included), with the
    # system profile editor's own span of it (``intent.stanzaSpans``).
    var expectedStanza = ""
    for r in parseSystemProfile(skeleton).resources:
      if r.address == amAddress:
        var x = r
        x.sfContent = editedBytes
        expectedStanza = renderStanza(x).join("\n")
    writeFile(g.runDir / "skeleton-edit.nim", skeleton)
    var doc = loadSystemIntent(g.runDir / "skeleton-edit.nim")
    var skeleton2 = ""
    for sp in stanzaSpans(doc):
      if sp.address == amAddress and expectedStanza.len > 0:
        doc.lines = doc.lines[0 ..< sp.startLine] &
          expectedStanza.split("\n") & doc.lines[sp.endLine + 1 .. ^1]
        skeleton2 = serialize(doc)
    step("the profile is updated with the printed resource", skeleton2.len > 0 and
         parseSystemProfile(skeleton2).resources.len ==
           parseSystemProfile(skeleton).resources.len, skeleton2)
    let refusedAdopt = g.adoptResource(repro, "skeleton", skeleton, amAddress)
    let raOut = refusedAdopt.stdout & refusedAdopt.stderr
    # Non-stopping: under adopt-without-profile this step is red, and the
    # verdict that matters is the next one, the silent revert decision 61
    # rules out. Stopping here would leave that step unreached, and a cell
    # judged on the refused adopt alone is no evidence of the revert.
    stepNoStop("`repro system adopt` refuses while the profile declares the old " &
         "bytes, printing the resource with the edit (decision 61)",
         refusedAdopt.exitCode != 0 and "decision 61" in raOut and
         expectedStanza.len > 0 and expectedStanza in raOut, raOut &
         "\n--- expected:\n" & expectedStanza)
    # The silent revert decision 61 rules out: whatever the adopt did, a
    # switch of the old profile now never puts the old bytes back.
    let oldSwitch = g.applyProfile(repro, "skeleton", skeleton)
    record["revertStepReached"] = %true
    step("a switch of the old profile does not revert the edit",
         g.run("tail -1 /etc/default/alertmanager").strip() ==
           "# edited by the operator",
         oldSwitch.stdout & oldSwitch.stderr)
    let readopt = g.adoptResource(repro, "skeleton2", skeleton2, amAddress)
    step("with the edit in the profile, `repro system adopt` keeps it",
         readopt.exitCode == 0 and
         g.run("tail -1 /etc/default/alertmanager").strip() ==
           "# edited by the operator", readopt.stdout & readopt.stderr)
    var newDigest = ""
    for e in parseLedger(g.ledgerOf()).entries:
      if e.path == "/etc/default/alertmanager": newDigest = e.sha256
    step("the ledger records the edited bytes' digest", newDigest == edited,
         newDigest & " " & edited)
    for i in 1 .. 2:
      let re1 = g.applyProfile(repro, "skeleton2", skeleton2)
      step("switch " & $i & " of the updated profile succeeds and keeps the edit",
           re1.exitCode == 0 and
           g.sha256InGuest("/etc/default/alertmanager") == edited,
           re1.stdout & re1.stderr)
    if fails.len > 0: return fails

    # --- 2c. The add-on switch's carried-state cross-check (spec §11.1;
    # A13 review round 6, finding 6). With carried state on the host (a
    # manifest; here one with no directories, so nothing is pending and the
    # check alone decides), a service the static analysis takes as confined
    # -- DynamicUser=yes, NoNewPrivileges=yes, without the floor -- is held
    # from step 6's reload and judged as systemd loaded it. A generator,
    # installed without a reload, makes it run as root only from that
    # reload on: the static reading cannot see it, the live check does. The
    # switch refuses and reverts with the unit held: it never starts.
    # The switch's own unit writes reload systemd before step 6, so the
    # generator has run by then: the units the check judges are the ones the
    # refusal let in, chosen before anything is written. Falsifiers: the
    # add-on builds addon-live-reach-skipped (no check) and
    # live-units-chosen-after-writes (the set chosen at step 6, after the
    # generator's drop-in made the unit read as reaching everything, which
    # left it out of the check -- what this gate first found on
    # ubuntu-24.04).
    let liveUnit = "a13r6-live.service"
    let liveProfile = skeleton2 & "\nsystemd.systemUnit {\n" &
      "  name = \"" & liveUnit & "\"\n" &
      "  content = \"[Unit]\nDescription=A13 live cross-check probe\n\n" &
      "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\n" &
      "RuntimeDirectory=a13r6-live\n" &
      "ExecStartPre=/bin/sh -c 'id -u > /run/a13r6-live/uid'\n" &
      "ExecStart=/bin/sleep infinity\n\n[Install]\n" &
      "WantedBy=multi-user.target\n\"\n" &
      "  floorExceptions = [\"serviceFloor: the A13 live cross-check probe\"]\n}\n"
    discard g.run("mkdir -p /var/lib/repro/system/carried && chmod 700 " &
      "/var/lib/repro/system/carried && printf '%s' '{\"schema\": " &
      "\"repro-state-set/1\", \"host\": \"a13r6\", \"createdAt\": " &
      "\"2026-11-07T00:00:00Z\", \"entries\": []}' > " &
      "/var/lib/repro/system/carried/state-set.json")
    discard g.run("mkdir -p /etc/systemd/system-generators && printf " &
      "'#!/bin/sh\\nmkdir -p \"$1/" & liveUnit & ".d\"\\nprintf " &
      "\"[Service]\\\\nUser=root\\\\n\" > \"$1/" & liveUnit &
      ".d/10-root.conf\"\\n' > /etc/systemd/system-generators/a13r6-gen " &
      "&& chmod 755 /etc/systemd/system-generators/a13r6-gen")
    let la = g.applyProfile(repro, "live", liveProfile)
    let laOut = la.stdout & la.stderr
    # Whether it started, from its journal (systemctl show cannot tell: an
    # unloaded unit reports its start timestamps as zero either way); and,
    # under a falsifier that lets it start, the evidence that it ran as root.
    let journal = g.run("journalctl -b --no-pager -o short-monotonic -u " &
      liveUnit & " 2>&1 || true")
    let uid = g.run("cat /run/a13r6-live/uid 2>/dev/null || true").strip()
    record["liveCrossCheck"] = %*{"exit": la.exitCode,
      "started": journalStarted(journal, liveUnit),
      # Its ExecStartPre's uid marker: written only when the command ran,
      # and as root only when it ran as root (A13 review round 7, finding 4:
      # a "Started" line is no evidence; this unit never exits).
      "ranAsRoot": uid == "0" and not journalFailedAfterStart(journal, liveUnit),
      "uid": uid, "journal": journal,
      "generatorDropIn": g.run("cat /run/systemd/generator/" & liveUnit &
        ".d/10-root.conf 2>&1 || true")}
    step("the add-on switch refuses a unit systemd loaded unconfined, and " &
         "it never starts (held through the revert)",
         la.exitCode != 0 and "ECarriedStatePending" in laOut and
         (liveUnit & " as systemd loaded it is not confined") in laOut and
         not journalStarted(journal, liveUnit),
         laOut & "\n" & journal)
    discard g.run("rm -f /etc/systemd/system-generators/a13r6-gen " &
      "/var/lib/repro/system/carried/state-set.json && " &
      "rmdir /var/lib/repro/system/carried 2>/dev/null; systemctl daemon-reload")
    let after = g.applyProfile(repro, "skeleton2", skeleton2)
    step("after the generator and the manifest are gone, the switch succeeds",
         after.exitCode == 0, after.stdout & after.stderr)
    if fails.len > 0: return fails

    # --- 2d. The cross-check runs in every switch (spec §11.1; A13 review
    # round 7, finding 1), not only one that writes a unit file. A confined
    # service runs from a generation; an operator then gives systemd a
    # definition that runs it as root (a drop-in and a daemon-reload) and
    # removes the file without reloading, so what systemd has loaded is root
    # while every file on the host reads confined. The next switch changes
    # only a file the service ``depends_on``: no unit file changes, and the
    # service is restarted (§7.3). The switch must hold the service, reload,
    # and judge it as systemd then loads it before restarting it -- so it
    # never runs as root. Not a falsifier cell: under the add-on build
    # narrowed-live-set (the set judged, held and reloaded for only in a
    # switch that writes a unit file) the restart still runs the on-disk
    # definition, because the planner dispatches a dependency restart's own
    # unit driver, which rewrites the unit file and reloads systemd at step
    # 3 (posix_system_driver.applySystemdSystemUnit; measured at 66235698d0
    # with every systemctl call of the switch logged). That reload is
    # incidental to how the driver writes. The VM falsifier of
    # narrowed-live-set is case 2e, a credentials-only switch, which no
    # driver reloads for; the decision itself is also tested in
    # t_addon_carried_state_fails_closed (liveCheckAtStep6). This case
    # stays as the outcome: the restart never runs the definition the
    # operator removed.
    let depUnit = "a13r7-dep.service"
    let depFile = "/etc/a13r7/dep.conf"
    proc depProfile(content: string): string =
      mergeSkeletons([skeleton2,
        "addOn {\n  managedEtcPrefixes = [\"" & depFile & "\"]\n}\n\n" &
        "fs.systemFile {\n  path = \"" & depFile & "\"\n  content = \"" &
          content & "\"\n}\n\n" &
        "systemd.systemUnit {\n  name = \"" & depUnit & "\"\n" &
        "  content = \"[Unit]\nDescription=A13 every-switch cross-check probe\n\n" &
        "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\n" &
        "StateDirectory=a13r7-dep\n" &
        "ExecStartPre=/bin/sh -c 'id -u >> /var/lib/a13r7-dep/uids'\n" &
        "ExecStart=/bin/sleep infinity\n\n[Install]\n" &
        "WantedBy=multi-user.target\n\"\n" &
        "  floorExceptions = [\"serviceFloor: the A13 every-switch cross-check probe\"]\n" &
        "  depends_on = [\"fs.systemFile:" & depFile & "\"]\n}\n"])
    discard g.run("mkdir -p /var/lib/repro/system/carried && chmod 700 " &
      "/var/lib/repro/system/carried && printf '%s' '{\"schema\": " &
      "\"repro-state-set/1\", \"host\": \"a13r7\", \"createdAt\": " &
      "\"2026-11-08T00:00:00Z\", \"entries\": []}' > " &
      "/var/lib/repro/system/carried/state-set.json")
    let d1 = g.applyProfile(repro, "dep1", depProfile("v1\n"))
    let uids1 = g.run("cat /var/lib/a13r7-dep/uids 2>/dev/null || true").strip()
    step("a confined service that depends_on a file is applied and runs " &
         "confined, carried state on the host",
         d1.exitCode == 0 and uids1.len > 0 and "0" notin uids1.splitLines(),
         d1.stdout & d1.stderr & "\nuids: " & uids1)
    let inv1 = g.invocation(depUnit)
    discard g.run("mkdir -p /etc/systemd/system/" & depUnit & ".d && printf " &
      "'[Service]\\nUser=root\\n' > /etc/systemd/system/" & depUnit &
      ".d/10-root.conf && systemctl daemon-reload && rm -rf " &
      "/etc/systemd/system/" & depUnit & ".d")
    let loadedUser = g.run("systemctl show -P User " & depUnit).strip()
    # Diagnosis (A13 round 7): what reloaded systemd, if anything, during
    # the switch, and what systemd had loaded before and after it.
    let needReload0 = g.run("systemctl show -P NeedDaemonReload " & depUnit).strip()
    let since2 = g.run("cut -d' ' -f1 /proc/uptime").strip()
    let d2 = g.applyProfile(repro, "dep2", depProfile("v2\n"))
    let d2Out = d2.stdout & d2.stderr
    let uids2 = g.run("cat /var/lib/a13r7-dep/uids 2>/dev/null || true").strip()
    let inv2 = g.invocation(depUnit)
    let until2 = g.run("cut -d' ' -f1 /proc/uptime").strip()
    let managerDuring = "switch window " & since2 & " .. " & until2 & " s\n" &
      g.run("journalctl -b --no-pager -o short-monotonic _PID=1 2>&1 | " &
        "grep -E -i 'reload|" & depUnit & "' | tail -60")
    record["everySwitch"] = %*{"exit": d2.exitCode, "loadedUserBefore": loadedUser,
      "uids": uids2, "invocationBefore": inv1, "invocationAfter": inv2,
      "restarted": inv1 != inv2, "ranAsRoot": "0" in uids2.splitLines(),
      "needDaemonReloadBefore": needReload0,
      "needDaemonReloadAfter": g.run("systemctl show -P NeedDaemonReload " &
        depUnit).strip(),
      "userAfter": g.run("systemctl show -P User " & depUnit).strip(),
      "managerDuring": managerDuring,
      "transitions": d2Out[max(0, d2Out.find("service transitions")) ..<
        min(d2Out.len, max(0, d2Out.find("service transitions")) + 400)]}
    step("the operator's reload left systemd's loaded definition running " &
         "the service as root (the case's premise)", loadedUser == "root",
         loadedUser)
    step("a switch that changes only a file the service depends_on judges " &
         "it as systemd loads it before restarting it: it never runs as root",
         "0" notin uids2.splitLines() and
         ((d2.exitCode == 0 and inv1 != inv2) or
          (d2.exitCode != 0 and "ECarriedStatePending" in d2Out)),
         d2Out & "\nuids: " & uids2 & "\ninvocation " & inv1 & " -> " & inv2)
    discard g.run("rm -f /var/lib/repro/system/carried/state-set.json && " &
      "rmdir /var/lib/repro/system/carried 2>/dev/null; systemctl daemon-reload")
    let after2 = g.applyProfile(repro, "skeleton2b", skeleton2)
    step("after the manifest is gone, the switch back to the skeleton succeeds",
         after2.exitCode == 0, after2.stdout & after2.stderr)
    if fails.len > 0: return fails

    # --- 2e. The every-switch cross-check where no driver reloads (spec
    # §11.1: "a credentials-only restart dispatches no driver, and no part
    # of the check may depend on it"; A13 review round 8). The shape of 2d,
    # but the switch changes only the service's credential: no unit file,
    # drop-in or depends_on resource changes, so the infra planner
    # dispatches no unit driver and nothing reloads systemd at step 3; the
    # add-on's own transition list restarts the unit for its credentials
    # (``plannedSecretChanges``, ``UnitFacts.credentialsChanged``). Only
    # step 6's own hold, reload and judgement (``liveCheckAtStep6``) stand
    # between the restart and the root definition the operator left loaded.
    # Falsifier: the add-on build narrowed-live-set (no reload and no
    # judgement in a switch that writes no unit file), under which the
    # restart runs the service as root.
    #
    # The switch is a rollback between two generations of one profile text
    # whose envelope copies hold different values. ``secret put`` cannot make
    # it: it seals the new value into the current generation's own copy too,
    # materialises it and restarts the running consumer itself
    # (``secrets_ops.secretPut``), so the next apply of the same profile
    # finds nothing changed (measured at fc1d005655, round 8: "service
    # transitions: none"). So the put happens before the operator's reload,
    # in a generation the rollback leaves, and the rollback to the first
    # generation brings back the first value.
    let credUnit = "a13r8-cred.service"
    let credSvc = "a13r8-cred"
    let credDir = "/var/lib/a13r8-cred"
    let credSecret = "/run/repro/secrets/" & credSvc & "/token"
    let credProfile = skeleton2 &
      "\nsecrets.secretFile {\n  service = \"" & credSvc & "\"\n" &
      "  name = \"token\"\n}\n\n" &
      "systemd.systemUnit {\n  name = \"" & credUnit & "\"\n  content = " &
      q("[Unit]\nDescription=A13 credentials-only every-switch probe\n\n" &
        "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\n" &
        "StateDirectory=a13r8-cred\n" &
        # The uid marker, as 2d's; and the credential the run was given
        # (``%d`` is its credentials directory), the positive control that
        # the restart is the credential's.
        "ExecStartPre=/bin/sh -c 'id -u >> " & credDir & "/uids; cat %d/token " &
        ">> " & credDir & "/tokens; echo >> " & credDir & "/tokens'\n" &
        "ExecStart=/bin/sleep infinity\n\n[Install]\n" &
        "WantedBy=multi-user.target\n") &
      "\n  credentials = [\"token\"]\n" &
      "  floorExceptions = [\"serviceFloor: the A13 credentials-only " &
      "every-switch probe\"]\n}\n"
    let token1 = "a13r8-first-" & $epochTime().int64
    let put1 = g.exec("printf '%s' '" & token1 & "' | " & repro &
      " system addon secret put --service " & credSvc & " --name token")
    step("the probe's credential is put as a secret", put1.exitCode == 0,
         put1.stdout & put1.stderr)
    discard g.run("mkdir -p /var/lib/repro/system/carried && chmod 700 " &
      "/var/lib/repro/system/carried && printf '%s' '{\"schema\": " &
      "\"repro-state-set/1\", \"host\": \"a13r8\", \"createdAt\": " &
      "\"2026-11-14T00:00:00Z\", \"entries\": []}' > " &
      "/var/lib/repro/system/carried/state-set.json")
    let c1 = g.applyProfile(repro, "cred1", credProfile)
    let credGen1 = extractFilename(g.run("readlink " &
      "/var/lib/repro/system/current").strip())
    let cUids1 = g.run("cat " & credDir & "/uids 2>/dev/null || true").strip()
    let cTokens1 = g.run("cat " & credDir & "/tokens 2>/dev/null || true").strip()
    step("a confined service that loads a credential is applied and runs " &
         "confined with it, carried state on the host",
         c1.exitCode == 0 and cUids1.len > 0 and "0" notin cUids1.splitLines() and
         cTokens1.splitLines()[^1] == token1,
         c1.stdout & c1.stderr & "\nuids: " & cUids1 & "\ntokens: " & cTokens1)
    # A second generation of the same profile text, then the new value put
    # into it (the put restarts the probe, still confined: nothing but the
    # files is loaded yet).
    let c1b = g.applyProfile(repro, "cred1b", credProfile)
    let credGen2 = extractFilename(g.run("readlink " &
      "/var/lib/repro/system/current").strip())
    step("the same profile applied again commits a second generation",
         c1b.exitCode == 0 and credGen2.len > 0 and credGen2 != credGen1,
         c1b.stdout & c1b.stderr & "\n" & credGen1 & " -> " & credGen2)
    let token2 = "a13r8-second-" & $epochTime().int64
    let put2 = g.exec("printf '%s' '" & token2 & "' | " & repro &
      " system addon secret put --service " & credSvc & " --name token")
    let cTokensPut = g.run("cat " & credDir & "/tokens 2>/dev/null || true").strip()
    step("the probe's credential is put again with a new value, and the " &
         "probe has it", put2.exitCode == 0 and token2 != token1 and
         cTokensPut.splitLines()[^1] == token2,
         put2.stdout & put2.stderr & "\ntokens: " & cTokensPut)
    let cInv1 = g.invocation(credUnit)
    discard g.run("mkdir -p /etc/systemd/system/" & credUnit & ".d && printf " &
      "'[Service]\\nUser=root\\n' > /etc/systemd/system/" & credUnit &
      ".d/10-root.conf && systemctl daemon-reload && rm -rf " &
      "/etc/systemd/system/" & credUnit & ".d")
    let cLoadedUser = g.run("systemctl show -P User " & credUnit).strip()
    let cNeedReload0 = g.run("systemctl show -P NeedDaemonReload " &
      credUnit).strip()
    step("the operator's reload left systemd's loaded definition running " &
         "the credentials probe as root (the case's premise)",
         cLoadedUser == "root", cLoadedUser)
    let secretBefore = g.run("sha256sum " & credSecret & " 2>&1 || true").strip()
    # The probe's unit files as the switch finds them: their bytes, inode
    # and modification time. A unit driver dispatched for the probe rewrites
    # its unit file (2d's case); a credentials-only switch leaves them.
    let unitFilesCmd = "cd /etc/systemd/system && for f in " & credUnit & " " &
      credUnit & ".d/*; do [ -e \"$f\" ] && stat -c '%n %i %Y %s' \"$f\" && " &
      "sha256sum \"$f\"; done; true"
    let unitFilesBefore = g.run(unitFilesCmd).strip()
    let cSince = g.run("cut -d' ' -f1 /proc/uptime").strip()
    let c2 = g.exec(repro & " system rollback " & credGen1, timeoutSec = 1200)
    let c2Out = c2.stdout & c2.stderr
    let cUntil = g.run("cut -d' ' -f1 /proc/uptime").strip()
    let cUids2 = g.run("cat " & credDir & "/uids 2>/dev/null || true").strip()
    let cTokens2 = g.run("cat " & credDir & "/tokens 2>/dev/null || true").strip()
    let cInv2 = g.invocation(credUnit)
    let secretAfter = g.run("sha256sum " & credSecret & " 2>&1 || true").strip()
    let unitFilesAfter = g.run(unitFilesCmd).strip()
    # A restart for the credential alone: the materialised credential
    # changed and no unit file of the probe was written. (A rollback prints
    # no transition list, so it is read from the host.)
    let credOnly = secretBefore != secretAfter and
      unitFilesBefore.len > 0 and unitFilesAfter == unitFilesBefore
    let cManager = "switch window " & cSince & " .. " & cUntil & " s\n" &
      g.run("journalctl -b --no-pager -o short-monotonic _PID=1 2>&1 | " &
        "grep -E -i 'reload|" & credSvc & "' | tail -60")
    record["credentialSwitch"] = %*{"exit": c2.exitCode,
      "generations": [credGen1, credGen2],
      "loadedUserBefore": cLoadedUser, "uids": cUids2,
      "invocationBefore": cInv1, "invocationAfter": cInv2,
      "restarted": cInv1 != cInv2, "ranAsRoot": "0" in cUids2.splitLines(),
      "credentialsOnly": credOnly,
      "unitFilesBefore": unitFilesBefore, "unitFilesAfter": unitFilesAfter,
      "credentialChanged": secretBefore != secretAfter,
      "secretBefore": secretBefore, "secretAfter": secretAfter,
      "tokenReached": cTokens2.splitLines()[^1] == token1,
      "needDaemonReloadBefore": cNeedReload0,
      "needDaemonReloadAfter": g.run("systemctl show -P NeedDaemonReload " &
        credUnit).strip(),
      "userAfter": g.run("systemctl show -P User " & credUnit).strip(),
      "managerDuring": cManager,
      "output": c2Out}
    step("a switch that changes only a service's credential judges it as " &
         "systemd loads it before restarting it: it never runs as root",
         "0" notin cUids2.splitLines() and
         ((c2.exitCode == 0 and cInv1 != cInv2) or
          (c2.exitCode != 0 and "ECarriedStatePending" in c2Out)),
         c2Out & "\nuids: " & cUids2 & "\ninvocation " & cInv1 & " -> " & cInv2 &
         "\n" & cManager)
    step("the credentials-only switch restarted the probe for its credential " &
         "alone, and the restarted probe has the value it brought back",
         credOnly and c2.exitCode == 0 and cInv1 != cInv2 and
         cTokens2.splitLines()[^1] == token1,
         c2Out & "\ntokens: " & cTokens2 & "\nsecret " & secretBefore & " -> " &
         secretAfter & "\nunit files:\n" & unitFilesBefore & "\n->\n" &
         unitFilesAfter)
    # --- 2e, secret put (§13 decision 190, the owner's "treat as a switch",
    # 2026-11-25): with carried state on the host a put holds the consumers
    # it restarts, reloads and judges them as systemd loaded them.
    # (b), first: a generator makes the probe root at every reload, the
    # put's own included, so the put must refuse without restarting the
    # probe. Falsifier: the add-on build secret-put-unjudged (nothing held,
    # reloaded or judged), under which this put restarts the probe; the cell
    # stops here, red at (b).
    # (a), after it: case 2e as it is -- the operator left systemd a root
    # definition of the running probe and removed the file. The put's own
    # reload loads the confined definition again, so it either refuses or
    # restarts the probe confined, never as uid 0. (The two puts are written
    # out rather than through a helper: ``adopt_gate_source`` lets runBase
    # define no routine but its step procs.)
    let pInvB = g.invocation(credUnit)
    discard g.run("mkdir -p /etc/systemd/system-generators && printf " &
      "'#!/bin/sh\\nmkdir -p \"$1/" & credUnit & ".d\"\\nprintf " &
      "\"[Service]\\\\nUser=root\\\\n\" > \"$1/" & credUnit &
      ".d/10-root.conf\"\\n' > /etc/systemd/system-generators/a13r15-put " &
      "&& chmod 755 /etc/systemd/system-generators/a13r15-put")
    let putB = g.exec("printf '%s' 'a13r15-b-" & $epochTime().int64 &
      "' | " & repro & " system addon secret put --service " & credSvc &
      " --name token")
    let putBOut = putB.stdout & putB.stderr
    let uidsB = g.run("cat " & credDir & "/uids 2>/dev/null || true").strip()
    let pInvB2 = g.invocation(credUnit)
    let userAfterB = g.run("systemctl show -P User " & credUnit).strip()
    let refusedB = putB.exitCode != 0 and "ECarriedStatePending" in putBOut
    let rootB = "0" in uidsB.splitLines()
    let okB = refusedB and not rootB and pInvB == pInvB2
    let spB = %*{"exit": putB.exitCode, "userAfter": userAfterB,
      "refused": refusedB, "restarted": pInvB != pInvB2, "uids": uidsB,
      "ranAsRoot": rootB, "output": putBOut, "ok": okB}
    record["secretPutJudged"] = %*{"b": spB, "ok": false}
    # The secret put is judged as a switch (§13 decision 190).
    step("decision 190 (b): with a generator making the probe root at the " &
         "put's own reload, the put refuses and the probe never runs as root",
         okB, putBOut & "\nuser after: " & userAfterB & "\nuids: " &
         uidsB & "\ninvocation " & pInvB & " -> " & pInvB2)
    # The generator goes, and the start hold the refused put kept.
    discard g.run("rm -f /etc/systemd/system-generators/a13r15-put " &
      "/run/systemd/system/" & credUnit & ".d/zz-repro-addon-floor-hold.conf; " &
      "rmdir /run/systemd/system/" & credUnit & ".d 2>/dev/null; " &
      "systemctl daemon-reload; systemctl start " & credUnit & "; true")
    let pInvA = g.invocation(credUnit)
    discard g.run("mkdir -p /etc/systemd/system/" & credUnit & ".d && printf " &
      "'[Service]\\nUser=root\\n' > /etc/systemd/system/" & credUnit &
      ".d/10-root.conf && systemctl daemon-reload && rm -rf " &
      "/etc/systemd/system/" & credUnit & ".d")
    let pLoadedA = g.run("systemctl show -P User " & credUnit).strip()
    let putA = g.exec("printf '%s' 'a13r15-a-" & $epochTime().int64 &
      "' | " & repro & " system addon secret put --service " & credSvc &
      " --name token")
    let putAOut = putA.stdout & putA.stderr
    let uidsA = g.run("cat " & credDir & "/uids 2>/dev/null || true").strip()
    let pInvA2 = g.invocation(credUnit)
    let userAfterA = g.run("systemctl show -P User " & credUnit).strip()
    let refusedA = putA.exitCode != 0 and "ECarriedStatePending" in putAOut
    let restartedA = putA.exitCode == 0 and pInvA != pInvA2
    let rootA = "0" in uidsA.splitLines()
    let okA = pLoadedA == "root" and not rootA and
      (refusedA or (restartedA and userAfterA != "root"))
    let spA = %*{"exit": putA.exitCode, "loadedUserBefore": pLoadedA,
      "refused": refusedA, "restarted": restartedA, "userAfter": userAfterA,
      "uids": uidsA, "ranAsRoot": rootA, "output": putAOut, "ok": okA}
    record["secretPutJudged"] = %*{"b": spB, "a": spA, "ok": okA and okB}
    step("decision 190 (a): after the operator's reload and removal, a " &
         "secret put refuses or restarts the probe after its own reload, " &
         "never as root", okA,
         putAOut & "\nloaded user before: " & pLoadedA & ", after: " &
         userAfterA & "\nuids: " & uidsA & "\ninvocation " & pInvA & " -> " &
         pInvA2)
    # A refused put keeps its start hold.
    discard g.run("rm -f /run/systemd/system/" & credUnit & ".d/" &
      "zz-repro-addon-floor-hold.conf; rmdir /run/systemd/system/" & credUnit &
      ".d 2>/dev/null; systemctl daemon-reload; true")
    discard g.run("rm -f /var/lib/repro/system/carried/state-set.json && " &
      "rmdir /var/lib/repro/system/carried 2>/dev/null; systemctl daemon-reload")
    let after3 = g.applyProfile(repro, "skeleton2c", skeleton2)
    step("after the credentials case, the switch back to the skeleton succeeds",
         after3.exitCode == 0, after3.stdout & after3.stderr)
    if fails.len > 0: return fails

    # --- 2f. A confined template on an add-on host with carried state (§13
    # decision 135): the switch's live check judges the template through its
    # observation instance and its instances -- systemd refuses to show a
    # template by name -- so a profile with one applies, and the instances
    # an enabled target pulls in start. Falsifier: the add-on build
    # template-live-by-name, under which the template is read by name and
    # the switch is refused. The template must read as confined to the
    # static analysis, or the live check never judges it: no specifier in
    # a path setting (``RuntimeDirectory=a13r9-%i`` read as reaching
    # everything, and the round-8 run of this case judged nothing; the
    # record's voidRuns). The step that reads the switch's ``carried-state
    # live check judged`` section is what shows it was judged.
    let tplUnit = "a13r9-tpl@.service"
    let tplProfile = mergeSkeletons([skeleton2,
      "systemd.systemUnit {\n  name = \"" & tplUnit & "\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-135 probe: a confined template\n\n" &
      "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\n" &
      "StateDirectory=a13r9-tpl\n" &
      "ExecStart=/bin/sh -c 'id -u > /var/lib/a13r9-tpl/%i.uid; exec /bin/sleep infinity'\n\"\n" &
      "  enabled = false\n" &
      "  floorExceptions = [\"serviceFloor: the A13 decision-135 template probe\"]\n}\n\n" &
      "systemd.systemUnit {\n  name = \"a13r9-tpl.target\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-135 probe: wants two instances\n" &
      "Wants=a13r9-tpl@a.service a13r9-tpl@b.service\n\n[Install]\n" &
      "WantedBy=multi-user.target\n\"\n}\n"])
    discard g.run("mkdir -p /var/lib/repro/system/carried && chmod 700 " &
      "/var/lib/repro/system/carried && printf '%s' '{\"schema\": " &
      "\"repro-state-set/1\", \"host\": \"a13r9\", \"createdAt\": " &
      "\"2026-11-14T00:00:00Z\", \"entries\": []}' > " &
      "/var/lib/repro/system/carried/state-set.json")
    let tp = g.applyProfile(repro, "tpl", tplProfile)
    let tpOut = tp.stdout & tp.stderr
    let uidA = g.run("cat /var/lib/a13r9-tpl/a.uid 2>/dev/null || true").strip()
    let uidB = g.run("cat /var/lib/a13r9-tpl/b.uid 2>/dev/null || true").strip()
    # The switch's report of what its live check read from systemd.
    var tplJudged: seq[string]
    var inJudged = false
    for l in tpOut.splitLines():
      if l.startsWith("carried-state live check judged:"):
        inJudged = true
      elif inJudged and l.startsWith("  "):
        tplJudged.add(l.strip())
      else:
        inJudged = false
    let tplObserve = "a13r9-tpl@repro-addon-observe.service"
    let tplJudgedOk = tplObserve in tplJudged and
      "a13r9-tpl@a.service" in tplJudged and "a13r9-tpl@b.service" in tplJudged
    record["decision135AddOn"] = %*{"exit": tp.exitCode, "uidA": uidA, "uidB": uidB,
      "ran": uidA.len > 0 and uidB.len > 0 and uidA != "0" and uidB != "0",
      "judged": tplJudged, "judgedTemplate": tplJudgedOk,
      "refusedTemplate": (tplUnit & ": its loaded unit cannot be read") in tpOut}
    step("decision 135, add-on host: the switch's live check judged the " &
         "template through its observation instance and its instances",
         tplJudgedOk, tplJudged.join(" ") & "\n" & tpOut)
    step("decision 135, add-on host: a profile with a confined template " &
         "applies with carried state on the host, and the instances an " &
         "enabled target pulls in start confined",
         tp.exitCode == 0 and uidA.len > 0 and uidB.len > 0 and
           uidA != "0" and uidB != "0",
         tpOut & "\nuids: " & uidA & " " & uidB)
    discard g.run("rm -f /var/lib/repro/system/carried/state-set.json && " &
      "rmdir /var/lib/repro/system/carried 2>/dev/null; systemctl daemon-reload")
    let after4 = g.applyProfile(repro, "skeleton2d", skeleton2)
    step("after the manifest is gone, the switch back to the skeleton " &
         "succeeds (decision 135 probe removed)",
         after4.exitCode == 0, after4.stdout & after4.stderr)
    if fails.len > 0: return fails

    # --- 2g. Triggers of held units on an add-on host (§13 decision 151).
    # A socket (Accept=no) and a path unit whose confined services the
    # switch's live check judges (carried state on the host) and therefore
    # holds. While a switch runs, connections keep arriving and the path
    # keeps existing (a loop in the guest). The switch stops and holds the
    # triggers with their services and starts them again once its check
    # passes: afterwards both are active and their services run. A refused
    # switch (a generator makes a third unit root at the switch's reload)
    # leaves neither trigger failed, and once the generator is gone the
    # next switch brings both up. Falsifier: the add-on build
    # triggers-left-running, under which each trigger fires at its held
    # service until systemd's trigger rate limit fails it for good.
    let trigWaiver = "  floorExceptions = [\"serviceFloor: the A13 decision-151 probe\"]\n"
    let trigProfile = skeleton2 &
      "\nsystemd.systemUnit {\n  name = \"a13r10.socket\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-151 probe: a socket\n\n" &
      "[Socket]\nListenStream=127.0.0.1:18720\n\n[Install]\nWantedBy=sockets.target\n\"\n}\n" &
      "systemd.systemUnit {\n  name = \"a13r10.service\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-151 probe: socket-activated\n\n" &
      "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\nStateDirectory=a13r10\n" &
      "ExecStart=/bin/sh -c 'id -u > /var/lib/a13r10/sock.ran; exec /bin/sleep infinity'\n\"\n" &
      "  enabled = false\n" & trigWaiver & "}\n" &
      "systemd.systemUnit {\n  name = \"a13r10.path\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-151 probe: a path unit\n\n" &
      "[Path]\nPathExists=/run/a13r10-job\nUnit=a13r10-p.service\n\n" &
      "[Install]\nWantedBy=paths.target\n\"\n}\n" &
      "systemd.systemUnit {\n  name = \"a13r10-p.service\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-151 probe: path-activated\n\n" &
      "[Service]\nType=oneshot\nRemainAfterExit=yes\nDynamicUser=yes\n" &
      "NoNewPrivileges=yes\nStateDirectory=a13r10p\n" &
      "ExecStart=/bin/sh -c 'id -u > /var/lib/a13r10p/path.ran'\n\"\n" &
      "  enabled = false\n" & trigWaiver & "}\n" &
      "systemd.systemUnit {\n  name = \"a13r10-bad.service\"\n" &
      "  content = \"[Unit]\nDescription=A13 decision-151 probe: generation @GEN@\n\n" &
      "[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\nStateDirectory=a13r10b\n" &
      "ExecStart=/bin/sleep infinity\n\n[Install]\nWantedBy=multi-user.target\n\"\n" &
      trigWaiver & "}\n"
    # The owner decision "leave dependants out" (A13 review round 10): a
    # service that Requires= the socket, in generations 3 and 4 only, each
    # with its own description, so the revert of generation 4 restarts it
    # at its step 7 -- which would start the socket it requires.
    let trigDep =
      "systemd.systemUnit {\n  name = \"a13r10-dep.service\"\n" &
      "  content = \"[Unit]\nDescription=A13 round-10 probe: requires the " &
      "socket, generation @DEPGEN@\nRequires=a13r10.socket\n" &
      "After=a13r10.socket\n\n[Service]\nDynamicUser=yes\nNoNewPrivileges=yes\n" &
      "ExecStart=/bin/sleep infinity\n\n[Install]\nWantedBy=multi-user.target\n\"\n" &
      trigWaiver & "}\n"
    # The agitator also samples, every half second until it stops, which
    # holds are in place and what each trigger has done (A13 review round 9:
    # what a switch's hold does to a trigger is recorded, not inferred).
    let trigAgitate = "rm -f /run/a13r10-stop /run/a13r10-sample.log; " &
      "date +%s > /run/a13r10-since; touch /run/a13r10-job; " &
      "nohup bash -c 'while [ ! -e /run/a13r10-stop ]; do date +%s.%N; " &
      "ls /run/systemd/system/a13r10.service.d /run/systemd/system/a13r10-p.service.d " &
      "/run/systemd/system/a13r10.socket.d /run/systemd/system/a13r10.path.d " &
      "2>/dev/null | tr \"\\n\" \" \"; echo; systemctl show -p ActiveState -p " &
      "Result -p NAccepted -p NRefused a13r10.socket a13r10.path a13r10.service " &
      "a13r10-p.service | tr \"\\n\" \" \"; echo; sleep 0.5; done' " &
      ">/run/a13r10-sample.log 2>&1 & " &
      "nohup bash -c 'while [ ! -e /run/a13r10-stop ]; do timeout 1 bash -c " &
      "\"exec 3<>/dev/tcp/127.0.0.1/18720\" 2>/dev/null; touch /run/a13r10-job; " &
      "sleep 0.3; done' >/dev/null 2>&1 &"
    let trigCalm = "touch /run/a13r10-stop; sleep 1; true"
    # Before each switch: the triggers' services stopped and the socket's
    # backlog flushed, so each trigger fires as soon as anything lets it
    # while the switch holds its service (a running service is served by
    # its trigger without firing, and decision 151 leaves it alone).
    let trigReset = "touch /run/a13r10-stop; sleep 1; systemctl stop " &
      "a13r10.socket a13r10.service a13r10.path a13r10-p.service; rm -f " &
      "/run/a13r10-job /var/lib/a13r10/sock.ran /var/lib/a13r10p/path.ran; " &
      "systemctl start a13r10.socket a13r10.path; true"
    # Each trigger's state, and whether its service ran (its uid marker,
    # waited for a little, after a connection made now).
    let trigCheck = "timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18720' " &
      "2>/dev/null; for i in $(seq 15); do [ -s /var/lib/a13r10/sock.ran ] && " &
      "[ -s /var/lib/a13r10p/path.ran ] && break; sleep 1; done; " &
      "systemctl show -p ActiveState -p Result a13r10.socket | tr '\\n' ' '; echo; " &
      "systemctl show -p ActiveState -p Result a13r10.path | tr '\\n' ' '; echo; " &
      "cat /var/lib/a13r10/sock.ran 2>/dev/null | tr -d '\\n'; echo; " &
      "cat /var/lib/a13r10p/path.ran 2>/dev/null | tr -d '\\n'; echo"
    discard g.run("mkdir -p /var/lib/repro/system/carried && chmod 700 " &
      "/var/lib/repro/system/carried && printf '%s' '{\"schema\": " &
      "\"repro-state-set/1\", \"host\": \"a13r10\", \"createdAt\": " &
      "\"2026-11-15T00:00:00Z\", \"entries\": []}' > " &
      "/var/lib/repro/system/carried/state-set.json")
    let t0 = g.applyProfile(repro, "trig0", trigProfile.replace("@GEN@", "0"))
    step("decision 151, add-on host: the trigger probes apply with carried " &
         "state on the host", t0.exitCode == 0, t0.stdout & t0.stderr)
    # A passing switch while the socket's service already runs and its
    # connections keep arriving (the common case): decision 151 leaves a
    # trigger whose unit runs alone -- with Accept=no the service holds the
    # listening socket, so the socket could not be started again -- and the
    # service stays reachable through it after the switch.
    discard g.exec("timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/18720' " &
      "2>/dev/null; for i in $(seq 15); do [ -s /var/lib/a13r10/sock.ran ] " &
      "&& break; sleep 1; done; true")
    let runBefore = g.exec("systemctl show -p ActiveState -p InvocationID " &
      "a13r10.service | tr '\\n' ' '").stdout.strip()
    discard g.exec(trigAgitate)
    let t1r = g.applyProfile(repro, "trig1r", trigProfile.replace("@GEN@", "1r"))
    discard g.exec(trigCalm)
    let runAfter = g.exec("systemctl show -p ActiveState -p InvocationID " &
      "a13r10.service | tr '\\n' ' '; systemctl show -p ActiveState -p " &
      "Result a13r10.socket | tr '\\n' ' '; timeout 2 bash -c 'exec " &
      "3<>/dev/tcp/127.0.0.1/18720' && echo reachable").stdout.strip()
    let t1rOk = t1r.exitCode == 0 and "ActiveState=active" in runBefore and
      runAfter.count("ActiveState=active") == 2 and "reachable" in runAfter
    record["decision151Running"] = %*{"exit": t1r.exitCode,
      "before": runBefore, "after": runAfter, "ok": t1rOk}
    step("decision 151, add-on switch (service running): a socket whose " &
         "service runs with connections arriving stays active through a " &
         "passing switch, and the service stays reachable",
         t1rOk, t1r.stdout & t1r.stderr & "\nbefore: " & runBefore &
         "\nafter: " & runAfter)
    # A passing switch (a unit file changes) while the triggers are agitated,
    # from their services stopped, so each would fire at its held service.
    discard g.exec(trigReset)
    discard g.exec(trigAgitate)
    let t1 = g.applyProfile(repro, "trig1", trigProfile.replace("@GEN@", "1"))
    discard g.exec(trigCalm)
    let t1State = g.exec(trigCheck).stdout.splitLines()
    let t1Ok = t1.exitCode == 0 and t1State.len >= 4 and
      "ActiveState=active" in t1State[0] and "ActiveState=active" in t1State[1] and
      t1State[2].strip().len > 0 and t1State[2].strip() != "0" and
      t1State[3].strip().len > 0 and t1State[3].strip() != "0"
    let t1Diag = g.exec("echo '--- samples'; cat /run/a13r10-sample.log 2>&1 | " &
      "tail -120; echo '--- triggers'; systemctl show -p ActiveState -p Result " &
      "-p NAccepted -p NRefused -p NConnections a13r10.socket a13r10.path; " &
      "echo '--- journal'; journalctl -b --no-pager -o short-monotonic --since " &
      "@$(cat /run/a13r10-since) -u a13r10.socket -u a13r10.service -u " &
      "a13r10.path -u a13r10-p.service 2>&1 | tail -150").stdout
    record["decision151Pass"] = %*{"exit": t1.exitCode, "state": t1State,
      "ok": t1Ok, "diagnostics": t1Diag}
    step("decision 151, add-on switch: a socket with connections arriving " &
         "and a path unit whose path exists, held through a passing switch, " &
         "are active after it and their services run",
         t1Ok, t1.stdout & t1.stderr & "\n" & t1State.join("\n"))
    # A refused switch, from the triggers' services stopped and the socket's
    # backlog flushed, so each trigger fires as soon as anything lets it.
    discard g.exec(trigReset)
    discard g.run("mkdir -p /etc/systemd/system-generators && printf " &
      "'#!/bin/sh\\nmkdir -p \"$1/a13r10-bad.service.d\"\\nprintf " &
      "\"[Service]\\\\nUser=root\\\\n\" > \"$1/a13r10-bad.service.d/10-root.conf\"" &
      "\\n' > /etc/systemd/system-generators/a13r10-gen " &
      "&& chmod 755 /etc/systemd/system-generators/a13r10-gen")
    discard g.exec(trigAgitate)
    let t2 = g.applyProfile(repro, "trig2", trigProfile.replace("@GEN@", "2"))
    discard g.exec(trigCalm)
    let t2Out = t2.stdout & t2.stderr
    let t2State = g.exec(trigCheck).stdout.splitLines()
    let t2NotFailed = t2State.len >= 2 and "failed" notin t2State[0] and
      "trigger-limit-hit" notin t2State[0] and "failed" notin t2State[1] and
      "trigger-limit-hit" notin t2State[1]
    record["decision151Refused"] = %*{"exit": t2.exitCode,
      "refusedForReason": "a13r10-bad.service as systemd loaded it is not confined" in t2Out,
      "state": t2State, "notFailed": t2NotFailed}
    step("decision 151, add-on switch refused: neither trigger is failed " &
         "after a refused switch during which they were agitated",
         t2.exitCode != 0 and
           "a13r10-bad.service as systemd loaded it is not confined" in t2Out and
           t2NotFailed,
         t2Out & "\n" & t2State.join("\n"))
    discard g.run("rm -f /etc/systemd/system-generators/a13r10-gen && rm -rf " &
      "/run/systemd/generator/a13r10-bad.service.d; systemctl daemon-reload")
    let t3 = g.applyProfile(repro, "trig3", trigProfile.replace("@GEN@", "3") &
                            trigDep.replace("@DEPGEN@", "3"))
    let t3State = g.exec(trigCheck).stdout.splitLines()
    let t3Ok = t3.exitCode == 0 and t3State.len >= 4 and
      "ActiveState=active" in t3State[0] and "ActiveState=active" in t3State[1] and
      t3State[2].strip().len > 0 and t3State[2].strip() != "0" and
      t3State[3].strip().len > 0 and t3State[3].strip() != "0"
    # §13 decision 160: a trigger that cannot start again fails the switch;
    # the revert cannot start it either, records it and commits, so the
    # host is pending; `recover` starts it once the cause is cleared. A
    # transient socket of the gate's own takes the port as soon as the
    # switch has stopped the probe's socket. Falsifier: the add-on build
    # trigger-restart-failure-ignored (the switch passes, the socket down).
    discard g.exec(trigReset)
    discard g.exec("touch /run/a13r10-job; rm -f /run/a13r10-blockstop; " &
      "nohup bash -c 'until [ -e /run/a13r10-blockstop ]; do " &
      "systemd-run --quiet --unit=a13r10-blocker " &
      "--socket-property=ListenStream=127.0.0.1:18720 /bin/sleep infinity " &
      ">/dev/null 2>&1 && systemctl is-active --quiet a13r10-blocker.socket " &
      "&& break; systemctl stop a13r10-blocker.socket a13r10-blocker.service " &
      ">/dev/null 2>&1; systemctl reset-failed a13r10-blocker.socket " &
      "a13r10-blocker.service >/dev/null 2>&1; sleep 0.1; done' >/dev/null 2>&1 &")
    let t4Since = g.exec("date +%s").stdout.strip()
    let t4 = g.applyProfile(repro, "trig4", trigProfile.replace("@GEN@", "4") &
                            trigDep.replace("@DEPGEN@", "4"))
    let t4Out = t4.stdout & t4.stderr
    discard g.exec("touch /run/a13r10-blockstop; sleep 1; true")
    let pendingFile = g.exec("cat /var/lib/repro/system/" &
      "triggers-to-restart 2>/dev/null").stdout.strip()
    let blocked = g.exec("systemctl is-active a13r10-blocker.socket").stdout.strip()
    # The revert committed with the trigger on record (§13 decision 160),
    # not failed on starting it again at its own step 7; and the unit that
    # requires it was left out of that step with it and recorded after it
    # (the owner decision "leave dependants out", A13 review round 10).
    # Falsifiers: the add-on builds trigger-restart-failure-ignored (the
    # switch passes), revert-starts-unstartable-trigger and
    # dependants-started (the revert's step 7 starts the trigger, or the
    # unit that requires it, and fails).
    let depRecorded = "a13r10-dep.service\tof=a13r10.socket" in pendingFile
    let t4Revert = t4.exitCode != 0 and blocked == "active" and
      "could not be rolled back" notin t4Out and
      "a13r10.socket" in pendingFile and depRecorded
    # Why a start of the socket failed while the blocker held its port, in
    # the socket's journal since the switch began: a failure the classifier
    # attributes to the socket is this one, nothing else (A13 review round 10).
    let socketBindFailed = "Address already in use" in g.exec("journalctl " &
      "-b --no-pager -u a13r10.socket --since @" & t4Since & " 2>&1").stdout
    record["decision160Revert"] = %*{"exit": t4.exitCode, "blocked": blocked,
      "revertFailed": "could not be rolled back" in t4Out,
      "pending": pendingFile, "dependantRecorded": depRecorded,
      "dependantInOutput": "a13r10-dep.service" in t4Out,
      "dependantJobFailed":
        "A dependency job for a13r10-dep.service failed" in t4Out,
      "socketBindFailed": socketBindFailed, "ok": t4Revert}
    step("decision 160: a trigger that cannot start again fails the switch, " &
         "and its revert commits with the trigger, and the unit that " &
         "requires it, on record", t4Revert, t4Out & "\npending: " &
         pendingFile & "\nblocker: " & blocked)
    # §13 decision 160 (A13 review round 10, finding 1): while the record is
    # pending, an add-on switch whose generation leaves the trigger and its
    # unit as they are is refused before it writes anything, and the record
    # stays. Falsifier: the add-on build switch-ignores-restart-record.
    let t4b = g.applyProfile(repro, "trig4b", trigProfile.replace("@GEN@", "4b") &
                             trigDep.replace("@DEPGEN@", "3"))
    let t4bOut = t4b.stdout & t4b.stderr
    let t4bAfter = g.exec("cat /var/lib/repro/system/triggers-to-restart " &
      "2>/dev/null; test -e /var/lib/repro/system/addon/pending && echo marker; " &
      "systemctl show -p Description a13r10-bad.service").stdout
    let t4bOk = t4b.exitCode != 0 and "the host is pending" in t4bOut and
      "a13r10.socket" in t4bAfter and "marker" notin t4bAfter and
      "generation 4b" notin t4bAfter
    record["decision160Guard"] = %*{"exit": t4b.exitCode, "out": t4bOut,
      "after": t4bAfter, "ok": t4bOk}
    step("decision 160: while a trigger is on record, an add-on switch that " &
         "leaves it and its unit as they are is refused before it writes " &
         "anything", t4bOk, t4bOut & "\nafter: " & t4bAfter)
    # The owner decision "the fixing switch starts them" (A13 review round
    # 11, H2): a switch whose generation changes the recorded trigger's
    # unit goes through the check, and then must start the trigger; the
    # blocker still holds its port, so the start fails, the switch fails
    # and reverts, and the record keeps the trigger. Falsifier: the add-on
    # build fixing-switch-skips-starts (the switch passes and its commit
    # clears the record, the socket down).
    let t4c = g.applyProfile(repro, "trig4c", trigProfile.replace("@GEN@", "3").
      replace("socket-activated\n", "socket-activated (4c)\n") &
      trigDep.replace("@DEPGEN@", "3"))
    let t4cOut = t4c.stdout & t4c.stderr
    let t4cAfter = g.exec("cat /var/lib/repro/system/triggers-to-restart " &
      "2>/dev/null; systemctl is-active a13r10.socket; test -e " &
      "/var/lib/repro/system/addon/pending && echo marker; true").stdout
    let t4cOk = t4c.exitCode != 0 and "so this switch must start it" in t4cOut and
      "a13r10.socket\t" in t4cAfter and "marker" notin t4cAfter
    record["fixingSwitch"] = %*{"exit": t4c.exitCode, "out": t4cOut,
      "after": t4cAfter, "ok": t4cOk}
    step("the fixing switch: a switch whose generation changes the recorded " &
         "trigger's unit must start the trigger, and fails, recorded, when " &
         "it does not start", t4cOk, t4cOut & "\nafter: " & t4cAfter)
    discard g.exec("systemctl stop a13r10-blocker.socket " &
      "a13r10-blocker.service; true")
    # The owner decision "dependants block like triggers" (A13 review round
    # 11, M1): with the port free the socket starts again, but the unit left
    # out with it cannot (a host drop-in fails its start), so it stays on
    # record and a switch that leaves it as it is is refused. Falsifier: the
    # add-on build dependants-do-not-block.
    discard g.run("mkdir -p /run/systemd/system/a13r10-dep.service.d && " &
      "printf '[Service]\\nExecStartPre=/bin/false\\n' > " &
      "/run/systemd/system/a13r10-dep.service.d/zz-a13-fail.conf && " &
      "systemctl daemon-reload")
    let t4m = g.applyProfile(repro, "trig4m", trigProfile.replace("@GEN@", "4m") &
                             trigDep.replace("@DEPGEN@", "3"))
    let t4mOut = t4m.stdout & t4m.stderr
    let t4mAfter = g.exec("cat /var/lib/repro/system/triggers-to-restart " &
      "2>/dev/null; systemctl is-active a13r10.socket; systemctl show -p " &
      "Description a13r10-bad.service").stdout
    let t4mOk = t4m.exitCode != 0 and "the host is pending" in t4mOut and
      "a13r10-dep.service" in t4mOut and "a13r10-dep.service\t" in t4mAfter and
      "generation 4m" notin t4mAfter
    record["dependantsBlock"] = %*{"exit": t4m.exitCode, "out": t4mOut,
      "after": t4mAfter, "ok": t4mOk}
    step("dependants block like triggers: a unit on record that still does " &
         "not start refuses a switch that leaves it as it is", t4mOk,
         t4mOut & "\nafter: " & t4mAfter)
    discard g.run("rm -rf /run/systemd/system/a13r10-dep.service.d && " &
      "systemctl daemon-reload")
    let rc = g.exec(repro & " system addon recover")
    let rcOut = rc.stdout & rc.stderr
    let t4After = g.exec("systemctl show -p ActiveState -p Result " &
      "a13r10.socket | tr '\\n' ' '; test -e /var/lib/repro/system/" &
      "triggers-to-restart && echo still-pending; true").stdout.strip()
    # Recover starts the trigger, then the unit left out with it.
    let depAfter = g.exec("systemctl is-active a13r10-dep.service").stdout.strip()
    let t4Ok = rc.exitCode == 0 and
      "unit a13r10-dep.service" in rcOut and depAfter == "active" and
      "ActiveState=active" in t4After and "still-pending" notin t4After
    record["decision160"] = %*{"recoverExit": rc.exitCode, "recover": rcOut,
      "after": t4After, "dependant": depAfter, "ok": t4Ok}
    step("decision 160: once the cause is cleared, recover starts the " &
         "recorded trigger and then the unit left out with it", t4Ok,
         "recover: " & rcOut & "\nafter: " & t4After & "\ndependant: " &
         depAfter)
    # And the host is not pending any more: the next switch applies.
    let t5 = g.applyProfile(repro, "trig5", trigProfile.replace("@GEN@", "5"))
    let t5Pending = g.exec("test -e /var/lib/repro/system/triggers-to-restart " &
      "&& echo still-pending; test -e /var/lib/repro/system/addon/pending " &
      "&& echo marker; true").stdout.strip()
    let t5Ok = t5.exitCode == 0 and t5Pending.len == 0
    record["decision160Done"] = %*{"exit": t5.exitCode, "pending": t5Pending,
      "ok": t5Ok}
    step("decision 160: after recover the host is not pending, and the next " &
         "switch applies", t5Ok, t5.stdout & t5.stderr & "\n" & t5Pending)
    # A13 review round 12, M4: a host that boots with a record of triggers
    # to restart. The re-assertion at boot queues each start (`systemctl
    # start --no-block`) -- a floored dependant is ordered after it, so a
    # blocking start could wait out its timeout -- and leaves the record for
    # the boot-confirm unit or the next recover to confirm. Staged: the
    # socket stopped and on record, as a revert leaves it; then a reboot.
    # Falsifier: the add-on build boot-record-starts-block (the re-assertion
    # starts and confirms it at boot and clears the record).
    discard g.run("systemctl stop a13r10.socket a13r10.service; printf " &
      "'a13r10.socket\\n' > /var/lib/repro/system/triggers-to-restart; " &
      "chmod 600 /var/lib/repro/system/triggers-to-restart; sync")
    g.rebootGuest()
    let bootReport = g.exec("cat /var/lib/repro/system/addon/reassert-report " &
      "2>&1; echo " &
      "'--- unit'; systemctl show -p ActiveState -p Result " &
      "-p ExecMainStartTimestampMonotonic -p ExecMainExitTimestampMonotonic " &
      "repro-addon-reassert.service").stdout
    let bootRecord = g.exec("cat /var/lib/repro/system/triggers-to-restart " &
      "2>/dev/null").stdout.strip()
    let bootSocket = g.exec("systemctl is-active a13r10.socket").stdout.strip()
    let bootQueued = "the start of a13r10.socket is queued" in bootReport
    let bootRc = g.exec(repro & " system addon recover")
    let bootAfter = g.exec("test -e /var/lib/repro/system/triggers-to-restart " &
      "&& echo still-pending; systemctl is-active a13r10.socket; true").stdout.strip()
    let bootOk = bootQueued and "a13r10.socket" in bootRecord and
      bootSocket == "active" and bootRc.exitCode == 0 and
      "still-pending" notin bootAfter and bootAfter.endsWith("active")
    record["bootQueuedRestart"] = %*{"report": bootReport,
      "queued": bootQueued, "recordAfterBoot": bootRecord,
      "socketAfterBoot": bootSocket, "recoverExit": bootRc.exitCode,
      "recover": bootRc.stdout & bootRc.stderr, "after": bootAfter,
      "ok": bootOk}
    step("M4: at boot the re-assertion queues the start of a recorded " &
         "trigger without waiting for it and leaves the record, which the " &
         "next recover confirms and clears", bootOk,
         bootReport & "\nrecord: " & bootRecord & "\nsocket: " & bootSocket &
         "\nrecover: " & bootRc.stdout & bootRc.stderr & "\nafter: " & bootAfter)
    record["decision151Recovered"] = %*{"exit": t3.exitCode, "state": t3State,
      "ok": t3Ok}
    step("decision 151, add-on switch after the refusal: once the generator " &
         "is gone the next switch brings both triggers back, active, and " &
         "their services run", t3Ok, t3.stdout & t3.stderr & "\n" &
         t3State.join("\n"))
    discard g.run("rm -f /var/lib/repro/system/carried/state-set.json && " &
      "rmdir /var/lib/repro/system/carried 2>/dev/null; systemctl daemon-reload")
    let after5 = g.applyProfile(repro, "skeleton2e", skeleton2)
    # The decision 151 trigger probes are removed with the manifest.
    step("after the manifest is gone, the switch back to the skeleton " &
         "succeeds (decision 151 probes removed)",
         after5.exitCode == 0, after5.stdout & after5.stderr)
    if fails.len > 0: return fails

    # --- 3. Converge: hardened, from the store, state untouched.
    let work = g.runDir / "a13"
    createDir(work)
    let amClosure = aptClosureFixture(m, b, @["prometheus-alertmanager"],
      (if b.osId == "ubuntu": @["main", "universe"] else: @["main"]))
    g.seedClosureCache(amClosure)
    let vw = vaultwardenDeb(work)
    g.seedClosureCache(ClosureFixture(lockText: renderAptClosureLock(vw.lock),
      debs: @[(vw.lock.debs[0].sha256, vw.path)]))
    let put = g.exec("printf '%s' '" & adminToken & "' | " & repro &
      " system addon secret put --service vaultwarden --name admin-token")
    step("the admin token is put as a secret", put.exitCode == 0,
         put.stdout & put.stderr)
    discard g.run("systemctl stop alertmanager.service vaultwarden.service")
    let d0Am = g.stateDigest(repro, AmState)
    let d0Vw = g.stateDigest(repro, VwState)
    let mode = if gateMutation() == "converge-touches-state": "0700" else: "0750"
    let conv = convergedProfile(amClosure.lockText,
                                renderAptClosureLock(vw.lock), mode)
    # The environment file held the admin token, so the skeleton did not
    # adopt it: it is still the operator's, and the converged profile
    # replaces it with its token-free form (its bytes are kept for
    # rollback and uninstall).
    let ca = g.applyProfile(repro, "converged", conv, " --reconcile-drift")
    step("the converged definitions apply", ca.exitCode == 0,
         ca.stdout & ca.stderr & "\n" &
         g.exec("journalctl -u alertmanager -u vaultwarden --no-pager -n 40").stdout)
    step("both services pass their health checks",
         g.healthy("http://127.0.0.1:9093/-/healthy") and
         g.healthy("http://127.0.0.1:8000/alive"), "")
    let amBind = g.closureBinding("alertmanager.service")
    let vwBind = g.closureBinding("vaultwarden.service")
    step("both units run from store closures", amBind.startsWith("/repro/store/") and
         vwBind.startsWith("/repro/store/"), amBind & " " & vwBind)
    step("vaultwarden reads the token as a credential, not from the file",
         "ADMIN_TOKEN" notin g.run("cat /etc/vaultwarden/vaultwarden.env") and
         g.exec("curl -sf -o /dev/null -X POST -d token=" & adminToken &
                " http://127.0.0.1:8000/admin").exitCode == 0, "")
    discard g.run("systemctl stop alertmanager.service vaultwarden.service")
    let d1Am = g.stateDigest(repro, AmState)
    let d1Vw = g.stateDigest(repro, VwState)
    step("alertmanager's state directory is byte-identical across the converge",
         d0Am == d1Am and d0Am.startsWith("sha256:"), d0Am & " / " & d1Am)
    step("vaultwarden's state directory is byte-identical across the converge",
         d0Vw == d1Vw and d0Vw.startsWith("sha256:"), d0Vw & " / " & d1Vw)
    record["stateDigests"] = %*{"alertmanager": [d0Am, d1Am],
                                "vaultwarden": [d0Vw, d1Vw]}

    # --- 4. Rollback to the adopted generation: the operator's bytes.
    # Both services are stopped (above), so a vaultwarden process that runs
    # when the rollback returns is one the rollback started. Its environment
    # is read at once, before anything else can start another: it must hold
    # the operator's ADMIN_TOKEN=, which only the restored environment file
    # carries (the converged one has none). On a copy-form base (§13
    # decision 206) the file is present either way, and the end state --
    # the file's bytes, /alive -- is the same whether the restore ran before
    # step 7 or after it; only the process the start launched tells them
    # apart (issue 2026-12-17-the-adopt-gate-cannot-tell-a-restore-after-
    # start-on-a-copy-form-base). The process must be the rollback's own:
    # started inside its window, never restarted by systemd (a restart
    # after a late restore would read the restored file), and its
    # invocation not the one before the rollback. (/proc/uptime counts what
    # CLOCK_MONOTONIC does on a guest that never suspends; a second of
    # slack covers the readings' rounding.) The facts from before the
    # rollback are kept on the guest and the verdict is the guest's own, so
    # the gate's frozen record (adopt_gate_source) gains only the names
    # ``vwProc`` and ``vwAdmin``.
    discard g.run("cut -d' ' -f1 /proc/uptime > /run/a14-rollback-since && " &
      "systemctl show -P InvocationID vaultwarden.service > /run/a14-rollback-inv")
    let rb = g.exec(repro & " system rollback", timeoutSec = 1200)
    let vwProc = g.exec("p=$(systemctl show -P MainPID vaultwarden.service); " &
      "echo \"pid=$p\"; if [ \"${p:-0}\" != 0 ] && tr '\\0' '\\n' < " &
      "/proc/$p/environ | grep -qxF 'ADMIN_TOKEN=" & adminToken & "'; then " &
      "echo token=loaded; else echo token=absent; fi; " &
      "u=$(cut -d' ' -f1 /proc/uptime); s=$(cat /run/a14-rollback-since); " &
      "i0=$(cat /run/a14-rollback-inv); " &
      "systemctl show -p ActiveState -p InvocationID -p NRestarts " &
      "-p ExecMainStartTimestampMonotonic vaultwarden.service; " &
      "echo \"window=$s..$u invocationBefore=$i0\"; " &
      "st=$(systemctl show -P ExecMainStartTimestampMonotonic vaultwarden.service); " &
      "inv=$(systemctl show -P InvocationID vaultwarden.service); " &
      "if [ \"${p:-0}\" != 0 ] && " &
      "[ \"$(systemctl show -P ActiveState vaultwarden.service)\" = active ] && " &
      "[ \"$(systemctl show -P NRestarts vaultwarden.service)\" = 0 ] && " &
      "[ -n \"$inv\" ] && [ \"$inv\" != \"$i0\" ] && awk -v t=\"${st:-0}\" " &
      "-v s=\"$s\" -v u=\"$u\" 'BEGIN{exit !(t > 0 && t / 1e6 >= s - 1 && " &
      "t / 1e6 <= u + 1)}'; then echo rollback-started=yes; " &
      "else echo rollback-started=no; fi; " &
      "rm -f /run/a14-rollback-since /run/a14-rollback-inv").stdout
    record["rollbackVaultwarden"] = %vwProc
    step("the rollback itself started the operator's vaultwarden (stopped " &
         "before it; started inside its window, no restart since)",
         rb.exitCode == 0 and "rollback-started=yes" in vwProc,
         rb.stdout & rb.stderr & "\n" & vwProc)
    step("the vaultwarden the rollback started loaded the restored " &
         "environment file (its process holds the operator's ADMIN_TOKEN=)",
         "rollback-started=yes" in vwProc and "token=loaded" in vwProc,
         vwProc & "\n" &
         g.exec("journalctl -u vaultwarden --no-pager -n 20").stdout)
    let back = g.run("sha256sum /etc/systemd/system/alertmanager.service " &
      "/etc/systemd/system/vaultwarden.service").splitLines()
    var origUnits = ""
    for line in shas.splitLines():
      if line.endsWith("/etc/systemd/system/alertmanager.service") or
          line.endsWith("/etc/systemd/system/vaultwarden.service"):
        origUnits.add(line & "\n")
    step("rollback restores the operator's unit bytes",
         rb.exitCode == 0 and back.join("\n").strip() == origUnits.strip(),
         rb.stdout & rb.stderr & "\n" & back.join("\n") & "\n" & origUnits)
    step("rollback puts the operator's environment file back (the bytes " &
         "the converge reconciled)", ("ADMIN_TOKEN=" & adminToken) in
         g.exec("cat /etc/vaultwarden/vaultwarden.env").stdout, "")
    step("after the rollback both services are healthy",
         g.healthy("http://127.0.0.1:9093/-/healthy") and
         g.healthy("http://127.0.0.1:8000/alive"), "")
    # The same process answers the operator's token on /admin: the panel
    # exists only when vaultwarden started with ADMIN_TOKEN= (a start on
    # the token-free converged file answers 404), and its PID is the one
    # read above, so no later start can stand in for it.
    let vwAdmin = g.exec("curl -sf -o /dev/null -X POST -d token=" &
      adminToken & " http://127.0.0.1:8000/admin && echo admin=ok; " &
      "echo \"pid=$(systemctl show -P MainPID vaultwarden.service)\"").stdout
    record["rollbackAdmin"] = %vwAdmin
    step("the vaultwarden the rollback started accepts the operator's " &
         "token on /admin, still the same process",
         "admin=ok" in vwAdmin and
           vwAdmin.strip().splitLines()[^1] == vwProc.splitLines()[0],
         vwAdmin & "\n" & vwProc)
    discard g.run("systemctl stop alertmanager.service vaultwarden.service")
    step("after the rollback the state directories are unchanged",
         g.stateDigest(repro, AmState) == d0Am and
         g.stateDigest(repro, VwState) == d0Vw, "")
  except MutationStop as e:
    steps.add(%*{"step": "stopped at the first red step under the mutation",
                 "ok": false, "detail": e.msg})
  except CatchableError as e:
    fails.add(b.name & ": " & e.msg)
    steps.add(%*{"step": "exception", "ok": false, "detail": e.msg})
  finally:
    record["steps"] = steps
    if g != nil:
      record["guest"] = %g.name
      record["log"] = %g.log
      g.destroy()
  fails

suite "gate source":
  test "under adopt-without-profile the gate reaches the silent-revert step":
    # A structural control on this gate's own source (A13 review round 7,
    # finding 4; the review of 2026-11-12), made by ``adopt_gate_source``
    # while this file compiles: the decision-61 refusal step must not stop
    # the run (under the mutation it is red), the silent-revert step must
    # come after it, and nothing from one to the other can end the run. The
    # cell's record also carries ``revertStepReached``, set when the gate
    # reaches that step, and the committed classifier
    # (``scripts/addon_a13_classify.py``) requires it.
    checkpoint $GateFindings
    check GateFindings.len == 0

  test "the structural check finds every way to stop (negative controls)":
    checkpoint $ControlFailures
    check ControlFailures.len == 0

suite Gate:
  test "a hand-configured service is adopted with no write and converged " &
       "with its state untouched":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 and REPRO_A12_PACKAGES")
    else:
      let m = startSnapshotMirror(MirrorStamp)
      defer: m.stop()
      var failures: seq[string]
      for b in selectedBases():
        let record = %*{"gate": Gate, "base": b.name, "arch": b.debArch,
          "backend": "qemu", "mutation": mutation(),
          "gateMutation": gateMutation(), "snapshot": MirrorStamp,
          "reprobuild": gitHead(), "gosti": gostiHead(),
          "started": $now().utc}
        let f = runBase(m, b, record)
        record["verdict"] = %(if f.len == 0: "green" else: "red")
        record["finished"] = %($now().utc)
        echo "record: ", writeRecord(Gate, record)
        failures.add(f)
      for f in failures: echo "FAIL ", f
      check failures.len == 0
