## Gate ``e2e_addon_hard_reset_at_every_step`` (milestone A5), with the
## write-time refusal step of the A4 review (finding F7).
##
## Two generations, A and B, that differ in every class a switch acts on:
## a link-form file whose content changes, one only A has and one only B
## has, an exclusive unit whose file changes (stop-start) and that B also
## changes with a drop-in, a unit only A has and one only B has, a sysctl
## key with different values, and -- B only -- a sysusers account, a
## tmpfiles directory and a diversion of a package's conffile (on an
## Arch-family base, where ``divert`` is out of scope, a ``takeOver`` of a
## pacman package's backup file: ``gate_bases.conffileCollision``). From A, the
## switch to B is stopped at a point by the seam build's pause and the
## guest is hard-reset there with QEMU ``system_reset``, after a settle of
## a few seconds (``hardResetAfterSettle``: the journal has committed the
## switch's renames, the page cache has not written unsynced file data).
## Neither the seam nor the gate syncs. After the guest boots again:
##
## - its base fingerprint equals A's or B's exactly (both recorded after a
##   clean reboot), but for B's account when the host is A: an account
##   sysusers created is never deleted (spec §6.4), so it survives a
##   revert;
## - every service of that generation is active and the other's are not;
## - the re-assert unit reported ``ok``, no pending marker is left, and
##   the generation history is intact (`current`'s envelope names its
##   predecessor).
##
## The forward points are ``step-1`` … ``step-9``, ``mid-write`` (one of
## the drivers' writes on disk) and ``commit-envelope`` (inside the commit:
## the envelope durable, `current` not moved).
##
## The revert points: a generation C that is B with a health check that
## fails is rolled back by its own switch; that revert is reset at
## ``revert:step-3``, ``revert:mid-write`` and ``revert:step-8``. The host
## must end in A -- after B's account, directory and diversion had been
## made -- and the attempt is recorded ``rolled-back``.
##
## An unusable record: the plan of a switch paused at ``step-3`` (it may
## have written, and the ledger does not say what) is truncated before the
## reset; recovery must write nothing, report ``degraded`` and keep the
## marker; restoring the plan and running ``repro system addon recover``
## must then finish the recovery. The same at ``step-5``, after the
## drivers' writes: the marker is kept, ``degraded`` names the plan, and
## nothing is reverted -- ``current``, the static tree and the rolled-back
## records stay as the switch left them (decision 27). The same at ``step-2`` (nothing written
## yet but stops): the replay cannot run, so recovery reverts instead --
## the host is A, the unit reports ``ok``, no marker is left and the
## attempt is recorded ``rolled-back`` (§7.2: a replay that fails reverts
## whenever a revert is possible).
##
## A reset at ``step-6-restore`` (A13 review): the switch puts the bytes
## of objects a removed resource preserved back before step 7 starts any
## unit. A plus a file A reconciled over an operator's file is switched to
## plain A and reset after the restore; recovery leaves one generation
## whose ledger ``repro system addon verify`` finds on the host.
##
## A reset inside the receipt of the carried-state restore (A13 review
## round 3, item 11): a second restore of two carried directories is reset
## at ``receipt-before-rename`` and ``receipt-before-dir-fsync`` after the
## journal is committed (``commitJournalOnly``: one fsync of the gate's own
## file, what a host does on its own every few seconds). The receipt on the
## disk must be the old one or the new one, whole, and a restore after the
## boot must finish.
##
## Then the write-time refusal (A4 review F7): a foreign symlink planted on
## one of B's target paths before the first write makes the switch roll
## itself back to A, with A's services active.
##
## Every fixture unit is under the hardening floor (§13 decision 157's
## fourth requirement), and A and B each have a health-checked one, so a
## boot's replay or revert of either is confirmed by the boot-confirm unit.
## ``boot-confirm-revert-in-reassert`` at ``step-1`` (the revert to A
## confirmed inside the re-assertion): red.
##
## Controls (``REPRO_ADDON_MUTATION``, aimed with
## ``REPRO_ADDON_RESET_POINTS``):
##
## - ``reassert-skips-recovery`` (negative control): red;
## - ``nofollow-write-skips-fsync`` (the writer of the marker, the record
##   and the managed files without its fsyncs): red -- the gate sees what
##   a missing fsync loses. Deterministically: before every paused switch
##   the guest's writeback is held back (``holdWriteback``: no flusher,
##   ext4 ``commit=600,noauto_da_alloc``), so what nothing fsynced is not
##   on the disk at the reset, and a file renamed into place unsynced is
##   empty there. Without the mutation the same conditions must leave A
##   or B, which is what makes every point a test of the switch's own
##   fsyncs rather than of the kernel's timing;
## - ``receipt-no-fsync`` at ``receipt-before-dir-fsync``: red -- the
##   rename is committed without the data, and the receipt is empty;
## - ``current-remove-then-create`` at ``commit-current-removed``: red --
##   a commit that is not one rename loses `current`, and the recovered
##   history no longer names A.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1``; QEMU only (a reset needs a disk);
## runs the seam build (``scripts/run_addon_gate.sh`` sets
## ``REPRO_ADDON_TEST_SEAMS=1`` for this gate).
##
## *Mocking.* None: real images, real resets, the real switch. The pause
## points exist only in the seam build, whose digest differs from the
## published artefact's.

import std/[json, os, strutils, times, unittest]

import repro_test_support/reasoned_skip

import ./addon_testbed
import ./gate_bases

const
  BootVariance* = ["mounts:/tmp", "mounts:/dev", "mounts:/run",
                   "active-units:repro-addon-boot-confirm.service"]
    ## Differences between two boots of the same base that no switch makes:
    ## the base's tmpfs ``/tmp`` reports ``size=`` in its options at some
    ## boots and not at others (measured on Debian 13 across a QEMU
    ## ``system_reset``: the kernel prints ``size=`` only when the size
    ## differs from its default, half of RAM), and devtmpfs ``/dev`` is
    ## sized from the memory free at boot (``size=998208k`` against
    ## ``998204k``, measured the same way), and so is ``/run``'s tmpfs
    ## (``size=201484k`` against ``201488k`` on Ubuntu 24.04, measured
    ## across a revert in this gate). The add-on manages none of them.
    ## And the boot-confirm unit (§13 decision 157): it is active after a
    ## boot whose recovery it ran -- a switch with a health-checked floored
    ## unit, which every point of this gate has -- and skipped by its
    ## condition at a boot with nothing pending, like the references'.
  BAccount = "reprofixb"
  KeptAccount* = ["accounts:user:" & BAccount, "accounts:group:" & BAccount,
                  "etc:/etc/passwd", "etc:/etc/passwd-", "etc:/etc/group",
                  "etc:/etc/group-", "etc:/etc/shadow", "etc:/etc/shadow-",
                  "etc:/etc/gshadow", "etc:/etc/gshadow-"]
    ## B's account, kept after a revert to A (spec §6.4): its records, and
    ## the account databases (and their ``-`` backups) that hold it. Every
    ## other account is still compared, through the ``accounts`` records.
  Points* = ["step-1", "step-2", "step-3", "mid-write", "step-4", "step-5",
             "step-6", "step-7", "step-8", "commit-envelope", "step-9"]
  RevertPoints* = ["revert:step-3", "revert:mid-write", "revert:step-8"]
  MutationOnlyPoints* = ["commit-current-removed"]
  RestorePoint* = "step-6-restore"
    ## The switch's restore of preserved objects, before step 7 (A13
    ## review): reset with an object to restore, in its own section.
  ReceiptPoints* = ["receipt-before-rename", "receipt-before-dir-fsync"]
    ## Inside the carried-state restore's replacement of its receipt (A13
    ## review round 3, item 11): the new receipt written and fsync'd but
    ## not renamed; renamed over the old one, the directory not fsync'd.
  ReceiptUnit = "repro-receipt-fixture.service"
  ReceiptDirs = ["/var/lib/repro-receipt-a", "/var/lib/repro-receipt-b"]
  ReceiptCarry = "/root/receipt-carry"
  Reconciled = "/etc/repro-fixture/reconciled.conf"
  Diverted = "/etc/repro-fixture/fixture.conf"
  StateCurrent = "/var/lib/repro/system/current"

proc selectedPoints(all: openArray[string]): seq[string] =
  ## ``REPRO_ADDON_RESET_POINTS`` (comma-separated) narrows the points, for
  ## a control aimed at one step; default: all of them.
  let env = getEnv("REPRO_ADDON_RESET_POINTS")
  if env.len == 0: return @all
  for p in env.split(','):
    if p.strip() in all or p.strip() in MutationOnlyPoints:
      result.add(p.strip())

var fixtureBin = ""
  ## The add-on's own binary in the store, which every fixture unit runs:
  ## a program inside a store prefix, as the floor requires (spec §10.1).
  ## Set once the add-on is bootstrapped.

const FixtureAccount = "reprofixu"
  ## The account the fixture units run as (the floor refuses root).

proc unitText(gen, desc: string): string =
  ## A fixture unit under the hardening floor (§13 decision 157's fourth
  ## requirement, A9 review round 17, finding 5): no exception, so it is
  ## ordered after the boot re-assertion (decision 144) and a boot replay of
  ## a generation with a health check goes through the boot-confirm unit.
  "[Unit]\nDescription=" & desc & "\n[Service]\nType=oneshot\n" &
    "RemainAfterExit=yes\nUser=" & FixtureAccount & "\nEnvironment=GEN=" & gen &
    "\nExecStart=" & fixtureBin & " --version\n\n[Install]\nWantedBy=multi-user.target\n"

proc unit(name, content: string; extra = ""): string =
  "systemd.systemUnit {\n  name = \"" & name & "\"\n  content = \"" & content &
    "\"\n" & extra & "}\n\n"

proc file(path, content: string; extra = ""): string =
  "fs.systemFile {\n  path = \"" & path & "\"\n  content = \"" & content &
    "\"\n" & extra & "}\n\n"

proc sysctl(value: string): string =
  "linux.sysctl {\n  key = \"net.core.somaxconn\"\n  value = \"" & value &
    "\"\n}\n\n"

proc prefixes(timeout = 0): string =
  "addOn {\n  managedEtcPrefixes = [\"/etc/repro-fixture/\"]\n" &
    (if timeout > 0: "  confirmTimeout = " & $timeout & "\n" else: "") & "}\n\n"

proc profileA(): string =
  prefixes() &
    file("/etc/repro-fixture/common.conf", "generation A\n") &
    file("/etc/repro-fixture/only-a.conf", "only in A\n") &
    unit("repro-fixture-common.service", unitText("A", "common fixture"),
         "  exclusive = true\n") &
    # A health-checked floored unit in A too: every recovery that goes
    # back to A -- a revert at boot, the replay of a revert -- confirms it,
    # which the re-assertion cannot (the unit waits for it), so the gate
    # covers the boot-confirm unit's revert as well as its replay (§13
    # decision 157; A9 review round 17).
    unit("repro-fixture-a.service", unitText("A", "fixture of A"),
         "  healthCheck = \"active\"\n") &
    sysctl("1024")

var conffileCollisionOfBase = "divert"
  ## How B takes the package's conffile on the base under test
  ## (``gate_bases.conffileCollision``), set per base by ``runBase``.

proc profileB(check = "active"; timeout = 0): string =
  prefixes(timeout) &
    file("/etc/repro-fixture/common.conf", "generation B\n") &
    file("/etc/repro-fixture/only-b.conf", "only in B\n") &
    file(Diverted, "ours\n", "  collision = \"" & conffileCollisionOfBase & "\"\n") &
    unit("repro-fixture-common.service", unitText("B", "common fixture"),
         "  exclusive = true\n") &
    "systemd.systemDropIn {\n  unit = \"repro-fixture-common.service\"\n" &
      "  name = \"fixture\"\n  content = \"[Service]\nEnvironment=DROPIN=b\n\"\n}\n\n" &
    unit("repro-fixture-b.service", unitText("B", "fixture of B"),
         (if check.len > 0: "  healthCheck = \"" & check & "\"\n" else: "")) &
    sysctl("2048") &
    "linux.sysusersEntry {\n  name = \"" & BAccount & "\"\n  description = \"A5 fixture\"\n}\n\n" &
    "linux.tmpfilesRule {\n  name = \"repro-fixture-b.conf\"\n  content = \"d /var/lib/repro-fixture-b 0750 root root -\n\"\n}\n\n"

proc activeState(g: Guest; u: string): string =
  g.exec("systemctl is-active " & u).stdout.strip()

proc servicesOf(g: Guest; gen: string): tuple[ok: bool; detail: string] =
  ## Every service of ``gen`` active, the other generation's own one not,
  ## and the generation's configuration in effect.
  let common = activeState(g, "repro-fixture-common.service")
  let a = activeState(g, "repro-fixture-a.service")
  let b = activeState(g, "repro-fixture-b.service")
  let env = g.exec("systemctl show -p Environment --value " &
                   "repro-fixture-common.service").stdout.strip()
  let somax = g.exec("cat /proc/sys/net/core/somaxconn").stdout.strip()
  let detail = "common=" & common & " (" & env & ") a=" & a & " b=" & b &
    " somaxconn=" & somax
  if gen == "A":
    (common == "active" and a == "active" and b != "active" and
     env == "GEN=A" and somax == "1024", detail)
  else:
    (common == "active" and b == "active" and a != "active" and
     "GEN=B" in env and "DROPIN=b" in env and somax == "2048", detail)

proc rebootAndSettle(g: Guest): string =
  discard g.exec("systemctl reboot", timeoutSec = 30)
  discard g.waitPoweredOff(300)
  g.boot()
  result = g.waitReasserted()
  discard g.exec("systemctl is-system-running --wait >/dev/null 2>&1; true",
                 timeoutSec = 600)

proc runBase(b: BaseImage; record: JsonNode): seq[string] =
  var g: Guest
  let steps = newJArray()
  var fails: seq[string]
  proc step(name: string; ok: bool; detail: string) =
    steps.add(%*{"step": name, "ok": ok, "detail": detail})
    if not ok: fails.add(b.name & ": " & name & ": " & detail)
  try:
    g = newGateGuest(b)
    g.boot()
    g.prepareGateBase()
    # The package whose conffile B diverts (takes over, on Arch): part of
    # the base.
    conffileCollisionOfBase = conffileCollision(b)
    g.installConffilePackage("repro-fixture-conf", Diverted, "the package's\n")
    let (repro, sha) = g.installArtefact()
    record["artefactSha256"] = %sha
    if not g.bootstrapAddon(repro, step): return fails
    discard g.run("useradd -r -M -s /usr/sbin/nologin " & FixtureAccount)
    fixtureBin = g.run("ls -d /repro/store/prefixes/repro-addon/*/bin/repro " &
                       "| head -1").strip()
    # --- The two references, each after a clean reboot.
    var r = g.applyProfile(repro, "a", profileA())
    step("generation A applied", r.exitCode == 0, r.stdout & r.stderr)
    discard rebootAndSettle(g)
    let fpA = g.takeFingerprint(repro)
    let sa = servicesOf(g, "A")
    step("reference A: services", sa.ok, sa.detail)
    r = g.applyProfile(repro, "b", profileB())
    step("generation B applied", r.exitCode == 0, r.stdout & r.stderr)
    discard rebootAndSettle(g)
    let fpB = g.takeFingerprint(repro)
    let sb = servicesOf(g, "B")
    step("reference B: services", sb.ok, sb.detail)
    step("vacuity guard: A and B fingerprints differ",
         not identityReport(fpA, fpB, bootVariance(b, BootVariance)).ok, "")
    step("vacuity guard: B diverted the package's conffile and made its account",
         g.conffileTaken(Diverted) and
         g.exec("getent passwd " & BAccount).exitCode == 0 and
         g.exec("test -d /var/lib/repro-fixture-b").exitCode == 0, "")
    r = g.applyProfile(repro, "a", profileA())
    step("back to A", r.exitCode == 0, r.stdout & r.stderr & (if r.exitCode == 0: ""
      else: "\n--- units:\n" & g.exec("ls -la /etc/systemd/system/ " &
        "/etc/systemd/system/repro-fixture-common.service.d 2>&1; " &
        "journalctl -o short-precise --no-pager -n 120 2>&1 | grep -i " &
        "'fixture\\|repro' | tail -60").stdout))
    var inB = false
    let outcomes = newJObject()
    let aExceptions = bootVariance(b, BootVariance) & resetVariance(b) & @KeptAccount

    proc judge(label: string; journal, marker: string): string =
      ## After a reset and boot: which generation the host is in, with
      ## every check of the module header recorded.
      discard g.exec("systemctl is-system-running --wait >/dev/null 2>&1; true",
                     timeoutSec = 600)
      let fp = g.takeFingerprint(repro)
      let isA = identityReport(fpA, fp, aExceptions)
      let isB = identityReport(fpB, fp, bootVariance(b, BootVariance) & resetVariance(b))
      result = if isA.ok: "A" elif isB.ok: "B" else: "neither"
      step(label & ": after the reset the host is exactly A or B (" &
           result & ")", isA.ok or isB.ok,
           "vs A:\n" & isA.text & "\nvs B:\n" & isB.text &
           "\nmarker at reset:\n" & marker & "\nreassert:\n" & journal)
      if result != "neither":
        let sv = servicesOf(g, result)
        step(label & ": every service of " & result & " is active", sv.ok,
             sv.detail)
      step(label & ": the re-assert unit reported ok",
           "repro-addon reassert: ok" in journal, journal)
      step(label & ": no pending marker is left",
           g.exec("test ! -e " & SeamDir & "/pending").exitCode == 0, "")
      let status = g.exec(repro & " system addon status").stdout
      var prev = ""
      for line in status.splitLines():
        if line.startsWith("previous generation:"):
          prev = line["previous generation:".len .. ^1].strip()
      step(label & ": the history is intact (current names its predecessor)",
           prev.len > 0, status)

    proc toA(label: string) =
      if inB:
        let back = g.applyProfile(repro, "a", profileA())
        step(label & ": back to A first", back.exitCode == 0,
             back.stdout & back.stderr)
        inB = false

    # --- Forward resets.
    for point in selectedPoints(Points):
      if point.startsWith("revert:"): continue
      toA(point)
      g.holdWriteback()
      let paused = g.startSwitchPausedAt(repro, "b", profileB(), point)
      step(point & ": the switch to B paused there", paused.exitCode == 0,
           paused.stdout & paused.stderr)
      if paused.exitCode != 0: continue
      let marker = g.exec("cat " & SeamDir & "/pending 2>/dev/null").stdout
      g.hardResetAfterSettle()
      g.boot()
      let gen = judge(point, g.waitReasserted(), marker)
      outcomes[point] = %gen
      inB = gen == "B"

    # --- Resets during the revert of a failed switch: must end in A.
    let failing = profileB(check = "tcp:127.0.0.1:1", timeout = 5)
    for point in selectedPoints(RevertPoints):
      if not point.startsWith("revert:"): continue
      toA(point)
      let before = g.rolledBackRecords()
      g.holdWriteback()
      let paused = g.startSwitchPausedAt(repro, "c", failing, point)
      step(point & ": the revert of the failed switch paused there",
           paused.exitCode == 0, paused.stdout & paused.stderr)
      if paused.exitCode != 0: continue
      let marker = g.exec("cat " & SeamDir & "/pending 2>/dev/null").stdout
      g.hardResetAfterSettle()
      g.boot()
      let gen = judge(point, g.waitReasserted(), marker)
      outcomes[point] = %gen
      step(point & ": the recovery finished the revert (the host is A)",
           gen == "A", gen)
      step(point & ": the failed attempt is recorded rolled-back",
           g.rolledBackRecords() > before, $before & " -> " & $g.rolledBackRecords())
      inB = gen == "B"
    record["outcomes"] = outcomes

    if getEnv("REPRO_ADDON_RESET_POINTS").len == 0:
      # --- An unusable record: recovery writes nothing and reports degraded.
      toA("unusable-record")
      let paused = g.startSwitchPausedAt(repro, "b", profileB(), "step-3")
      step("unusable-record: the switch paused at step-3", paused.exitCode == 0,
           paused.stdout & paused.stderr)
      if paused.exitCode == 0:
        # Deliberately synced: this scenario is about the record, not about
        # durability, and the truncation must survive the reset.
        discard g.run("cp " & SeamDir & "/pending.d/plan /root/plan.bak && " &
                      ": > " & SeamDir & "/pending.d/plan && sync")
        g.hardReset()
        g.boot()
        let j = g.waitReasserted()
        step("unusable-record: the re-assert unit reported degraded naming the plan",
             "repro-addon reassert: degraded" in j and "plan" in j, j)
        step("unusable-record: the marker is kept",
             g.exec("test -e " & SeamDir & "/pending").exitCode == 0, "")
        discard g.run("cp /root/plan.bak " & SeamDir & "/pending.d/plan")
        let rec = g.exec(repro & " system addon recover", timeoutSec = 1200)
        step("unusable-record: with the record restored, recover finishes it",
             rec.exitCode == 0 and "reassert: ok" in rec.stdout,
             rec.stdout & rec.stderr)
        let gen = judge("unusable-record", rec.stdout, "")
        inB = gen == "B"

      # --- A record that cannot be used after the drivers' writes (step-5):
      # no revert can tell the switch's writes apart, so recovery keeps the
      # marker, reports degraded and writes nothing -- in particular it
      # starts no partial revert (decision 27). Twice: the plan file
      # unusable (truncated), and the plan readable but the switch
      # unplannable from it (the ledger it began from corrupted).
      proc keptAfterWrites(label, damage, repair, names: string) =
        toA(label)
        let beforeW = g.rolledBackRecords()
        let curW = g.exec("readlink " & StateCurrent).stdout.strip()
        let p5 = g.startSwitchPausedAt(repro, "b", profileB(), "step-5")
        step(label & ": the switch paused at step-5", p5.exitCode == 0,
             p5.stdout & p5.stderr)
        if p5.exitCode != 0: return
        let newTree = g.exec("sed -n 's/^static\\t//p' " & SeamDir &
                             "/pending").stdout.strip()
        discard g.run(damage & " && sync")
        g.hardReset()
        g.boot()
        let j = g.waitReasserted()
        step(label & ": the re-assert unit reported degraded naming " & names,
             "repro-addon reassert: degraded" in j and names in j, j)
        step(label & ": the marker is kept",
             g.exec("test -e " & SeamDir & "/pending").exitCode == 0, "")
        let staticNow = g.exec("readlink /etc/repro/static").stdout.strip()
        let curNow = g.exec("readlink " & StateCurrent).stdout.strip()
        step(label & ": no partial revert (current, the static tree and the " &
             "rolled-back records are as the switch left them)",
             curNow == curW and newTree.len > 0 and staticNow == newTree and
             g.rolledBackRecords() == beforeW,
             "current " & curW & " -> " & curNow & "; static " & staticNow &
             " (switch's tree " & newTree & "); rolled-back " & $beforeW &
             " -> " & $g.rolledBackRecords())
        discard g.run(repair)
        let rec = g.exec(repro & " system addon recover", timeoutSec = 1200)
        step(label & ": with the record repaired, recover finishes it",
             rec.exitCode == 0 and "reassert: ok" in rec.stdout,
             rec.stdout & rec.stderr)
        let gen = judge(label, rec.stdout, "")
        inB = gen == "B"

      keptAfterWrites("unusable-record-after-writes",
        "cp " & SeamDir & "/pending.d/plan /root/plan5.bak && : > " & SeamDir &
          "/pending.d/plan",
        "cp /root/plan5.bak " & SeamDir & "/pending.d/plan", "plan")
      keptAfterWrites("unplannable-record-after-writes",
        "cp " & SeamDir & "/pending.d/from-ledger /root/ledger5.bak && " &
          "echo corrupted > " & SeamDir & "/pending.d/from-ledger",
        "cp /root/ledger5.bak " & SeamDir & "/pending.d/from-ledger",
        "write-ahead record")

      # --- A generation without its own profile copies (one applied before
      # they were kept): a recovery that must revert goes back to the
      # profiles the write-ahead record saved instead of keeping the marker.
      toA("no-profile-copies")
      let beforeN = g.rolledBackRecords()
      let curN = g.exec("readlink " & StateCurrent).stdout.strip()
      discard g.run("rm -f " & StateCurrent & "/addon-own.profile " &
                    StateCurrent & "/addon-user.profile; sync")
      let p6 = g.startSwitchPausedAt(repro, "b", profileB(), "step-2")
      step("no-profile-copies: the switch paused at step-2 (A keeps no profile copies)",
           p6.exitCode == 0 and curN.len > 0, p6.stdout & p6.stderr)
      if p6.exitCode == 0:
        discard g.run(": > " & SeamDir & "/pending.d/plan && sync")
        g.hardReset()
        g.boot()
        let j = g.waitReasserted()
        step("no-profile-copies: the recovery reverted from the record's profiles and reported ok",
             "repro-addon reassert: ok" in j and "reverted to" in j and
             "write-ahead record saved" in j, j)
        step("no-profile-copies: no pending marker is left",
             g.exec("test ! -e " & SeamDir & "/pending").exitCode == 0, "")
        let gen = judge("no-profile-copies", j, "")
        step("no-profile-copies: the host is A", gen == "A", gen)
        step("no-profile-copies: the attempt is recorded rolled-back",
             g.rolledBackRecords() > beforeN,
             $beforeN & " -> " & $g.rolledBackRecords())
        inB = gen == "B"

      # --- An unusable record before any write: recovery reverts.
      toA("unusable-record-before-writes")
      let before2 = g.rolledBackRecords()
      let p3 = g.startSwitchPausedAt(repro, "b", profileB(), "step-2")
      step("unusable-record-before-writes: the switch paused at step-2",
           p3.exitCode == 0, p3.stdout & p3.stderr)
      if p3.exitCode == 0:
        discard g.run(": > " & SeamDir & "/pending.d/plan && sync")
        g.hardReset()
        g.boot()
        let j = g.waitReasserted()
        step("unusable-record-before-writes: the recovery reverted and reported ok",
             "repro-addon reassert: ok" in j and "reverted to" in j, j)
        step("unusable-record-before-writes: no pending marker is left",
             g.exec("test ! -e " & SeamDir & "/pending").exitCode == 0, "")
        let gen = judge("unusable-record-before-writes", j, "")
        step("unusable-record-before-writes: the host is A", gen == "A", gen)
        step("unusable-record-before-writes: the attempt is recorded rolled-back",
             g.rolledBackRecords() > before2,
             $before2 & " -> " & $g.rolledBackRecords())
        inB = gen == "B"

      # --- F7: a write refused at write time rolls the switch back.
      toA("refusal")
      let fpA0 = g.takeFingerprint(repro)
      let p2 = g.startSwitchPausedAt(repro, "b", profileB(), "pre-write")
      step("refusal: the switch to B paused before its first write",
           p2.exitCode == 0, p2.stdout & p2.stderr)
      if p2.exitCode == 0:
        discard g.run("ln -s /tmp/planted-by-the-gate /etc/repro-fixture/only-b.conf")
        let res = g.resumeSwitch()
        step("refusal: the apply failed and says it rolled back",
             res.exitCode != 0 and "rolled back" in res.stdout, res.stdout)
        let fp = g.takeFingerprint(repro)
        let same = identityReport(fpA0, fp, @["etc:/etc/repro-fixture/only-b.conf"] &
                                  bootVariance(b, newSeq[string]()))
        step("refusal: the host is A again (but for the planted link)",
             same.ok, same.text)
        let sv = servicesOf(g, "A")
        step("refusal: every service of A is active", sv.ok, sv.detail)
        step("refusal: no pending marker is left",
             g.exec("test ! -e " & SeamDir & "/pending").exitCode == 0, "")
        discard g.run("rm -f /etc/repro-fixture/only-b.conf")
    # --- A reset between the restore of preserved bytes and the start
    # (``step-6-restore``): A plus a file A reconciled over an operator's
    # file is switched to plain A, whose switch puts the operator's
    # bytes back before it starts anything. Recovery must leave one
    # generation, consistent with its ledger: the add-on's bytes with R
    # current, the operator's with A current.
    let envPoints = getEnv("REPRO_ADDON_RESET_POINTS")
    if envPoints.len == 0 or RestorePoint in envPoints.split(','):
      toA("restore-step")
      discard g.run("printf 'operator\\n' > " & Reconciled & " && sync")
      let withR = profileA() & file(Reconciled, "reconciled by A\n")
      let r1 = g.applyProfile(repro, "r", withR, " --reconcile-drift")
      step("restore-step: A with the reconciled file applied",
           r1.exitCode == 0, r1.stdout & r1.stderr)
      let genR = g.exec("readlink " & StateCurrent).stdout.strip()
      g.holdWriteback()
      let pr = g.startSwitchPausedAt(repro, "a", profileA(), RestorePoint)
      step("restore-step: the switch back to A paused after its restore",
           pr.exitCode == 0, pr.stdout & pr.stderr)
      if pr.exitCode == 0:
        let content = g.exec("cat " & Reconciled).stdout
        step("restore-step: at the pause the operator's bytes are back " &
             "and nothing of A was started anew", content == "operator\n",
             content)
        g.hardResetAfterSettle()
        g.boot()
        let j = g.waitReasserted()
        let cur = g.exec("readlink " & StateCurrent).stdout.strip()
        let now = g.exec("cat " & Reconciled).stdout
        let ver = g.exec(repro & " system addon verify")
        step("restore-step: recovered to one generation, consistent " &
             "with its ledger (verify ok, no pending marker)",
             "repro-addon reassert:" in j and
             g.exec("test ! -e " & SeamDir & "/pending").exitCode == 0 and
             ver.exitCode == 0 and
             ((cur == genR and now == "reconciled by A\n") or
              (cur != genR and now == "operator\n")),
             "current " & cur & " (R " & genR & "), file " & now &
             "\nverify:\n" & ver.stdout & ver.stderr & "\nreassert:\n" & j)
        let sv = servicesOf(g, "A")
        step("restore-step: every service of A is active", sv.ok, sv.detail)
      # Leave A without the reconciled file, as the sections below expect.
      let back = g.applyProfile(repro, "a", profileA())
      step("restore-step: plain A", back.exitCode == 0, back.stdout & back.stderr)
      discard g.run("rm -f " & Reconciled)

    # --- A reset inside the replacement of the carried-state restore's
    # receipt (A13 review round 3, item 11). Two carried directories are
    # backed up and restored (receipt R1); one of them is made again by a
    # second restore (receipt R2: a new identity for it), which is reset at
    # each receipt point after the journal is committed. Whatever the
    # point, the receipt on the disk must be R1 or R2, whole -- never empty
    # or torn -- and a restore after the boot must finish with nothing
    # pending. ``receipt-no-fsync`` (both fsyncs dropped) leaves an empty
    # receipt at ``receipt-before-dir-fsync``: the rename is committed, the
    # data never was.
    var receiptPoints: seq[string]
    for p in ReceiptPoints:
      if envPoints.len == 0 or p in envPoints.split(','): receiptPoints.add(p)
    if receiptPoints.len > 0:
      let receipt = ReceiptCarry & "/restored.json"
      let profile = "systemd.systemUnit {\n" &
        "  name = \"" & ReceiptUnit & "\"\n  content = \"[Service]\n" &
        "Type=oneshot\nUser=" & FixtureAccount & "\nExecStart=" & fixtureBin &
        " --version\n\"\n  stateDirectories = [\"carry:" &
        ReceiptDirs[0] & "\", \"carry:" & ReceiptDirs[1] & "\"]\n}\n"
      let pf = g.putProfile("receipt", profile)
      let setup = g.exec("printf '[Service]\\nExecStart=/bin/true\\n' > " &
        "/etc/systemd/system/" & ReceiptUnit & " && systemctl daemon-reload" &
        " && for d in " & ReceiptDirs.join(" ") & "; do mkdir -p $d/sub && " &
        "printf 'carried %s\\n' $d > $d/sub/data; done && rm -rf " &
        ReceiptCarry & " && " & repro & " system addon state backup " &
        "--profile " & pf & " --out " & ReceiptCarry & " && " & repro &
        " system addon state release --profile " & pf & " && rm -rf " &
        ReceiptDirs.join(" ") & " && " & repro & " system addon state " &
        "restore --from " & ReceiptCarry & " && sync")
      let r1 = g.exec("cat " & receipt).stdout
      step("receipt: two carried directories backed up and restored " &
           "(receipt R1 names both)", setup.exitCode == 0 and
           ReceiptDirs[0] in r1 and ReceiptDirs[1] in r1,
           setup.stdout & setup.stderr & "\nR1: " & r1)
      if setup.exitCode == 0:
        for point in receiptPoints:
          # The second directory made again: the next restore restores it
          # anew and so writes a receipt with its new identity.
          discard g.run("rm -rf " & ReceiptDirs[1] & " && cp " & receipt &
                        " /root/receipt-r1 && sync")
          let before = g.exec("cat " & receipt).stdout
          g.holdWriteback()
          let paused = g.startPausedAt(repro & " system addon state restore " &
            "--from " & ReceiptCarry, point)
          step("receipt " & point & ": the restore paused there",
               paused.exitCode == 0, paused.stdout & paused.stderr)
          if paused.exitCode != 0: continue
          # R2 as the restore wrote it, read from the running guest.
          let r2 = g.exec("cat " & receipt & (if point == ReceiptPoints[0]:
            ".tmp" else: "")).stdout
          g.commitJournalOnly()
          g.hardReset()
          g.boot()
          discard g.waitReasserted()
          let size = g.exec("stat -c %s " & receipt).stdout.strip()
          let now = g.exec("cat " & receipt).stdout
          let whole = now.len > 0 and (now == before or now == r2)
          var parses = false
          try:
            parses = parseJson(now).hasKey("restored")
          except CatchableError: discard
          step("receipt " & point & ": after the reset the receipt is the " &
               "old one or the new one, whole (never empty or torn)",
               whole and parses and r2.len > 0 and r2 != before,
               "on disk (" & size & " bytes): " & now & "\nold: " & before &
               "\nnew: " & r2)
          let again = g.exec(repro & " system addon state restore --from " &
                             ReceiptCarry)
          step("receipt " & point & ": a restore after the boot finishes " &
               "with nothing pending", again.exitCode == 0,
               again.stdout & again.stderr)
          outcomes["receipt:" & point] = %(if now == r2: "new"
            elif now == before: "old" else: "other")
      record["outcomes"] = outcomes
      discard g.run("rm -rf " & ReceiptDirs.join(" ") & " " & ReceiptCarry &
        " /etc/systemd/system/" & ReceiptUnit & " /etc/systemd/system/" &
        ReceiptUnit & ".d && systemctl daemon-reload")

    let un = g.exec(repro & " system addon uninstall")
    step("uninstall", un.exitCode == 0, un.stdout & un.stderr)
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

suite "e2e_addon_hard_reset_at_every_step":
  test "a hard reset at any step of the switch leaves exactly the old or the new generation":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just e2e_addon_hard_reset_at_every_step)")
    elif useIncus():
      skip("a hard reset is of a disk image; QEMU only")
    else:
      var failures: seq[string]
      for b in selectedGateBases():
        let record = %*{"gate": "e2e_addon_hard_reset_at_every_step",
          "base": b.name, "arch": b.debArch, "backend": "qemu",
          "mutation": mutation(), "testSeams": testSeams(),
          "points": getEnv("REPRO_ADDON_RESET_POINTS"),
          "reprobuild": gitHead(), "started": $now().utc}
        let f = runBase(b, record)
        record["verdict"] = %(if f.len == 0: "green" else: "red")
        record["finished"] = %($now().utc)
        echo "record: ", writeRecord("e2e_addon_hard_reset_at_every_step", record)
        failures.add(f)
      for f in failures: echo "FAIL ", f
      check failures.len == 0
