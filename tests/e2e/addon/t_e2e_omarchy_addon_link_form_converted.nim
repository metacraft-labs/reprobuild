## Gate ``e2e_omarchy_addon_link_form_converted`` (milestone AR6; spec
## ReproOS-Add-On-Mode §4.3.2, §7.2 steps 3-5, §13 decision 189).
##
## On an Omarchy base every object is a copy. A host whose current
## generation still holds the add-on's own links into the static tree -- one
## whose ``ID`` became ``omarchy`` after its generations were written, or one
## written before decision 189 -- has its links turned into copies by its
## next apply. This gate makes such a host on the Omarchy VM and applies to
## it:
##
## 1. **A host that was not Omarchy.** ``/etc/os-release`` is replaced by a
##    copy whose ``ID`` is ``arch`` (no ``ID_LIKE``), so the add-on sees a
##    plain Arch base. Bootstrap, then generation 1: a unit, two
##    ``fs.systemFile`` objects (A and B), a drop-in for the unit and a
##    sysctl fragment. The four link-form objects are links into the store.
## 2. **The base becomes Omarchy.** ``/etc/os-release`` is put back.
##    Generation 2, with the account named: A, the drop-in and the sysctl
##    unchanged, B's content changed -- one apply that converts and changes
##    an object. The plan lists ``link-to-copy`` for all four. The switch is
##    held after its plan (seam ``step-2``, so this gate runs the seam build)
##    while A's link is replaced by other bytes, as ``sed -i`` would. A is
##    an object the generation does not change, so no write of the drivers'
##    is refused for it: only the conversion's own refusal can withhold the
##    commit. A is refused at write time and left as found, and the switch
##    reverts to generation 1 (spec §13 decision 23): completely (no
##    pending marker), keeping A as found and reported as drift and nothing
##    else (§7.5), and B -- converted and written by the failed switch --
##    back at generation 1's bytes. The operator then applies generation 2
##    again with ``--reconcile-drift``: the four are regular files,
##    root-owned 0644, B with its new bytes; the ledger records them as
##    copies; ``verify`` reports no drift.
## 3. **A later change.** Generation 3 changes A's content: written to the
##    copy.
## 4. **Uninstall** completes.
##
## Falsifying mutations (``REPRO_ADDON_MUTATION``):
## ``omarchy-link-not-converted`` -- the conversion is skipped, so the
## converted step is red (earlier steps may be red too); each of the next
## three is red at the refused-A step:
## ``conversion-skips-recheck`` -- the conversion writes over A's other
## bytes, and the switch commits;
## ``conversion-refusal-commits`` -- the refusal does not withhold the
## commit, so generation 2 commits over A's edit;
## ``conversion-refusal-unrecorded`` -- the refusal is not recorded, so
## the revert refuses A's edit as drift and the switch is left pending.
##
## A reset inside the exchange (a recovery that finds the copy's staged
## name holding what the exchange took out) is covered by the unit suite
## (``recoverInterruptedConversions``), not by this gate.
##
## Bases: the Omarchy VM (``omarchy-amd64``).
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1``
## (``just e2e_omarchy_addon_link_form_converted``).
##
## *Mocking.* One substitution, justified: ``/etc/os-release`` is rewritten
## to name a plain Arch base for step 1. That is the one input the add-on
## reads to tell Omarchy from Arch (``omarchy.isOmarchyBase``), and changing
## it is exactly the "host whose ``ID`` became ``omarchy``" case the spec
## names. Everything else is the real Omarchy VM, its systemd and pacman,
## and the real static add-on binary.

import std/[json, os, strutils, unittest]

import repro_test_support/reasoned_skip
import repro_addon/ledger

import ./arch_gate_support

const
  Gate = "e2e_omarchy_addon_link_form_converted"
  FileB = FixturePrefix & "b.conf"
  DropInPath = "/etc/systemd/system/" & FixtureUnitName & ".d/50-repro-fixture.conf"
  SysctlPath = "/etc/sysctl.d/90-repro-net-core-somaxconn.conf"
  Linked = "gen1 on the base presented as plain Arch: the two files, the drop-in and the sysctl are links into the store"
  PlanLists = "gen2 on Omarchy: the plan lists link-to-copy for all four"
  RefusedRace = "gen2: A, unchanged by the generation and replaced by other bytes after the plan, is refused at write time and left as found; the switch reverts to generation 1, keeps A as drift and restores B's generation-1 bytes"
  Converted = "gen2 again with --reconcile-drift: the four links become root-owned 0644 copies, B with its changed bytes"
  LedgerCopy = "gen2: the ledger records the four as copies, and verify reports no drift"
  EditedA = "# A, rewritten by a migration's sed -i after the plan\n"
  Changed = "gen3: a changed content is written to the copy"
  Uninstalled = "uninstall completes"

proc profile(exe, account, b: string): string =
  addOnStanza(account) & fixtureUnit(exe) & "\n" & fixtureFile("fixture = 1\n") &
    "\nfs.systemFile {\n  path = \"" & FileB & "\"\n  content = \"" & b &
    "\"\n}\n\n" &
    "systemd.systemDropIn {\n  unit = \"" & FixtureUnitName & "\"\n" &
    "  name = \"fixture\"\n  content = \"[Service]\nEnvironment=DROPIN=1\n\"\n}\n\n" &
    "linux.sysctl {\n  key = \"net.core.somaxconn\"\n  value = \"2048\"\n}\n"

proc expectedFalsifier(mut: string; b: BaseImage): Falsifier =
  case mut
  of "omarchy-link-not-converted":
    Falsifier(required: @[Converted],
      mayBeRed: @[RefusedRace, LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists])
  of "conversion-skips-recheck":
    Falsifier(required: @[RefusedRace],
      mayBeRed: @[Converted, LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists])
  of "conversion-refusal-commits":
    Falsifier(required: @[RefusedRace],
      mayBeRed: @[Converted, LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists])
  of "conversion-refusal-unrecorded":
    Falsifier(required: @[RefusedRace],
      mayBeRed: @[Converted, LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists])
  else: raise unknownMutation(Gate, mut)

proc runBase(b: BaseImage; record: JsonNode): seq[string] =
  var g: Guest
  let steps = newJArray()
  var fails: seq[string]
  proc step(name: string; ok: bool; detail: string) =
    steps.add(%*{"step": name, "ok": ok, "detail": detail})
    if not ok: fails.add(b.name & ": " & name & ": " & detail)
  try:
    g = newArchGuest(b)
    g.boot()
    g.prepareArchGuest()
    let (repro, sha) = g.installArtefact()
    record["artefactSha256"] = %sha
    let account = accountFor(b)
    # 1. The base presented as plain Arch.
    discard g.run("cp -a /etc/os-release /root/os-release.saved && " &
      "sed -e 's/^ID=.*/ID=arch/' -e '/^ID_LIKE=/d' " &
      "\"$(readlink -f /etc/os-release)\" > /root/os-release.arch && " &
      "rm -f /etc/os-release && cp /root/os-release.arch /etc/os-release")
    record["osReleaseAsArch"] = %g.run("cat /etc/os-release")
    if not g.bootstrapArch(repro, step).ok: return fails
    let exe = g.gen0ReproExe()
    let objs = [FixtureFile, FileB, DropInPath, SysctlPath]
    let a1 = g.applyProfile(repro, "g1", profile(exe, "", "b = 1\n"))
    var allLinks = a1.exitCode == 0
    for o in objs:
      if g.exec("test -L " & o).exitCode != 0: allLinks = false
    step(Linked, allLinks,
         "exit " & $a1.exitCode & "\n" & a1.stdout & a1.stderr & "\n" &
           g.exec("ls -la " & objs.join(" ") & " 2>&1").stdout)
    if a1.exitCode != 0: return fails
    # 2. The base becomes Omarchy again.
    discard g.run("rm -f /etc/os-release && cp -a /root/os-release.saved /etc/os-release")
    let prof2 = profile(exe, account, "b = 2\n")
    let p2 = g.planProfile(repro, "g2", prof2)
    var listed = p2.exitCode == 0
    for o in objs:
      if ("link-to-copy\t" & o) notin p2.stdout: listed = false
    step(PlanLists, listed, "exit " & $p2.exitCode & "\n" & p2.stdout & p2.stderr)
    let before = g.run("cat " & DropInPath & " " & SysctlPath)
    let gen1 = g.currentGeneration()
    # The switch held after its plan (seam `step-2`, before the flip and
    # the conversions); meanwhile A -- whose content this generation does
    # NOT change, so no write of the drivers' is refused for it and only
    # the conversion's own refusal can withhold the commit -- has its link
    # replaced by other bytes, as `sed -i` would. B, whose content the
    # generation changes, is converted and written by the failed switch,
    # so the revert must put its generation-1 bytes back.
    let held = g.startSwitchPausedAt(repro, "g2", prof2, "step-2")
    discard g.run("rm -f " & FixtureFile & " && printf '%s' " &
      quoteShell(EditedA) & " > " & FixtureFile)
    let a2 = g.resumeSwitch()
    let said2 = held.stdout & held.stderr & a2.stdout & a2.stderr
    # The revert must have completed: reported as a roll-back to
    # generation 1 (re-applied under a generation id of its own), no
    # pending marker left, `current` naming that re-applied generation,
    # A kept as found -- its edit reported as drift, and nothing else
    # (spec §7.5: the failed switch refused A and did not write it) -- and
    # B, which the failed switch did write, back at generation 1's bytes.
    let reapplied = block:
      const Mark = "re-applied as generation "
      let i = said2.find(Mark)
      if i < 0: "" else: said2[i + Mark.len ..< min(said2.len, i + Mark.len + 32)]
    let pendingGone = g.exec("test ! -e /var/lib/repro/system/addon/pending").exitCode == 0
    let current2 = g.currentGeneration()
    let vr = g.exec(repro & " system addon verify")
    let vrsaid = vr.stdout & vr.stderr
    step(RefusedRace, a2.exitCode != 0 and
           ("refusing systemFile:" & FixtureFile & " at write time") in said2 and
           ("the switch was rolled back to " & gen1) in said2 and
           reapplied.len == 32 and current2 == reapplied and pendingGone and
           g.run("cat " & FixtureFile) == EditedA and
           g.run("cat " & FileB) == "b = 1\n" and
           vr.exitCode != 0 and FixtureFile in vrsaid and
           FileB notin vrsaid and DropInPath notin vrsaid and
           SysctlPath notin vrsaid,
         "exit " & $a2.exitCode & ", current " & current2 &
           " (generation 1 " & gen1 & ", re-applied as '" & reapplied &
           "'), pending marker " & (if pendingGone: "gone" else: "LEFT") & "\n" &
           g.exec("ls -la " & FixtureFile & " " & FileB & "; cat " &
             FixtureFile & " " & FileB).stdout & "\n" & said2 &
           "\n--- verify exit " & $vr.exitCode & "\n" & vrsaid)
    # The operator takes A back: generation 2 again, `--reconcile-drift`.
    let a2b = g.applyProfile(repro, "g2b", prof2, " --reconcile-drift")
    var sts: seq[string]
    var allCopies = a2b.exitCode == 0
    for o in objs:
      let st = g.run("stat -c '%F %a %u:%g' " & o & " 2>&1").strip()
      sts.add(o & ": " & st)
      if st != "regular file 644 0:0": allCopies = false
    step(Converted, allCopies and
           g.run("cat " & FixtureFile) == "fixture = 1\n" and
           g.run("cat " & FileB) == "b = 2\n" and
           g.run("cat " & DropInPath & " " & SysctlPath) == before,
         "exit " & $a2b.exitCode & "\n" & sts.join("\n") & "\n" & a2b.stdout & a2b.stderr)
    let l2 = g.ledgerOf()
    var copies = 0
    for e in parseLedger(l2).entries:
      if e.path in objs and e.class in FileClasses and e.form == "copy":
        inc copies
    let v = g.exec(repro & " system addon verify")
    step(LedgerCopy, copies == objs.len and v.exitCode == 0,
         l2 & "\n--- verify exit " & $v.exitCode & "\n" & v.stdout & v.stderr)
    # 3. A later change goes to the copy.
    let a3 = g.applyProfile(repro, "g3", addOnStanza(account) &
                            fixtureUnit(exe) & "\n" & fixtureFile("fixture = 3\n"))
    step(Changed, a3.exitCode == 0 and
           g.run("cat " & FixtureFile) == "fixture = 3\n" and
           g.exec("test -f " & FixtureFile & " -a ! -L " & FixtureFile).exitCode == 0,
         "exit " & $a3.exitCode & "\n" & a3.stdout & a3.stderr)
    # 4. Uninstall.
    let un = g.exec(repro & " system addon uninstall", timeoutSec = 1800)
    step(Uninstalled, un.exitCode == 0, un.stdout & un.stderr)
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

suite Gate:
  test "an Omarchy host's earlier link-form objects become copies":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just " & Gate & ")")
    else:
      var failures: seq[string]
      for b in selectedArchBases():
        if not isOmarchyBase(b):
          failures.add(b.name & ": " & Gate & " runs on the Omarchy VM")
          continue
        let record = archGateRecord(Gate)
        record["base"] = %b.name
        let f = runBase(b, record)
        record["verdict"] = %(if f.len == 0: "green" else: "red")
        let judged = judgeRun(Gate, record, f, expectedFalsifier, b)
        echo "record: ", writeRecord(Gate, record)
        failures.add(judged)
      for f in failures: echo "FAIL ", f
      check failures.len == 0
