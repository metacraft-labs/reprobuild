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
##    while A's link is replaced by other bytes, as ``sed -i`` would. Then:
##    B, the drop-in and the sysctl are regular files, root-owned 0644, B
##    with its new bytes; A is left as found and reported as drift, and the
##    apply exits 1; the ledger records the three as copies and keeps A's
##    previous entry; ``verify`` reports A's drift only.
## 3. **The operator takes A back.** Generation 3, ``--reconcile-drift``,
##    A's content changed: A is written as a copy with the new bytes.
## 4. **Uninstall** completes.
##
## Falsifying mutations (``REPRO_ADDON_MUTATION``):
## ``omarchy-link-not-converted`` -- the conversion is skipped, so step 2's
## objects stay links (red there; later steps may be red too);
## ``conversion-skips-recheck`` -- the conversion writes over A's other
## bytes (red at the kept-A step).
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
  Converted = "gen2 on Omarchy: one apply turns B, the drop-in and the sysctl into root-owned 0644 copies, B with its changed bytes"
  KeptRace = "gen2: A, replaced by other bytes after the plan, is left as found and reported as drift (exit 1)"
  LedgerCopy = "gen2: the ledger records three copies and keeps A's previous entry; verify reports A's drift only"
  EditedA = "# A, rewritten by a migration's sed -i after the plan\n"
  Changed = "gen3: --reconcile-drift writes A's new content as a copy"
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
      mayBeRed: @[KeptRace, LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists])
  of "conversion-skips-recheck":
    Falsifier(required: @[KeptRace],
      mayBeRed: @[LedgerCopy, Changed, Uninstalled],
      mustRunGreen: @["preflight is compatible", "bootstrap", Linked, PlanLists,
                      Converted])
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
    # The switch held after its plan (seam `step-2`, before the flip and
    # the conversions); meanwhile A's link is replaced by other bytes, as
    # `sed -i` replaces a file it edits.
    let held = g.startSwitchPausedAt(repro, "g2", prof2, "step-2")
    discard g.run("rm -f " & FixtureFile & " && printf '%s' " &
      quoteShell(EditedA) & " > " & FixtureFile)
    let a2 = g.resumeSwitch()
    let said2 = held.stdout & held.stderr & a2.stdout & a2.stderr
    var sts: seq[string]
    var threeCopies = true
    for o in [FileB, DropInPath, SysctlPath]:
      let st = g.run("stat -c '%F %a %u:%g' " & o & " 2>&1").strip()
      sts.add(o & ": " & st)
      if st != "regular file 644 0:0": threeCopies = false
    step(Converted, threeCopies and
           g.run("cat " & FileB) == "b = 2\n" and
           g.run("cat " & DropInPath & " " & SysctlPath) == before,
         "exit " & $a2.exitCode & "\n" & sts.join("\n") & "\n" & said2)
    step(KeptRace, a2.exitCode == 1 and g.run("cat " & FixtureFile) == EditedA and
           (FixtureFile & ": no longer the add-on's link") in said2,
         "exit " & $a2.exitCode & "\n" & g.exec("ls -la " & FixtureFile &
           "; cat " & FixtureFile).stdout & "\n" & said2)
    let l2 = g.ledgerOf()
    var copies = 0
    var aKept = false
    for e in parseLedger(l2).entries:
      if e.path in [FileB, DropInPath, SysctlPath] and e.class in FileClasses and
          e.form == "copy":
        inc copies
      if e.path == FixtureFile and e.class in FileClasses and e.form == "link":
        aKept = true
    let v = g.exec(repro & " system addon verify")
    let vsaid = v.stdout & v.stderr
    step(LedgerCopy, copies == 3 and aKept and v.exitCode != 0 and
           FixtureFile in vsaid and FileB notin vsaid,
         l2 & "\n--- verify exit " & $v.exitCode & "\n" & vsaid)
    # 3. The operator takes A back: `--reconcile-drift` writes A's copy.
    let a3 = g.applyProfile(repro, "g3", addOnStanza(account) &
                            fixtureUnit(exe) & "\n" & fixtureFile("fixture = 3\n"),
                            " --reconcile-drift")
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
