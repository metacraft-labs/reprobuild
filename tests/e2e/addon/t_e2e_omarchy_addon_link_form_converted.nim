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
##    an object. The plan lists ``link-to-copy`` for all four; the apply
##    succeeds; each is a regular file, root-owned 0644, A, the drop-in and
##    the sysctl with their bytes and B with its new ones; the ledger
##    records the four as copies; and ``verify`` reports no drift.
## 3. **A later change is written to the copy.** Generation 3 changes the
##    file's content: the apply succeeds and the file holds the new bytes, a
##    regular file still.
## 4. **Uninstall** completes.
##
## Falsifying mutation (``REPRO_ADDON_MUTATION=omarchy-link-not-converted``):
## the conversion is skipped, so step 2's file stays a link (red there); the
## steps after it may be red too.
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

import std/[json, strutils, unittest]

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
  Converted = "gen2 on Omarchy: one apply turns the four links into root-owned 0644 copies, B with its changed bytes"
  LedgerCopy = "gen2: the ledger records the four as copies, and verify reports no drift"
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
      mayBeRed: @[LedgerCopy, Changed, Uninstalled],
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
    let a2 = g.applyProfile(repro, "g2", prof2)
    var sts: seq[string]
    var allCopies = a2.exitCode == 0
    for o in objs:
      let st = g.run("stat -c '%F %a %u:%g' " & o & " 2>&1").strip()
      sts.add(o & ": " & st)
      if st != "regular file 644 0:0": allCopies = false
    step(Converted, allCopies and
           g.run("cat " & FixtureFile) == "fixture = 1\n" and
           g.run("cat " & FileB) == "b = 2\n" and
           g.run("cat " & DropInPath & " " & SysctlPath) == before,
         "exit " & $a2.exitCode & "\n" & sts.join("\n") & "\n" & a2.stdout & a2.stderr)
    let l2 = g.ledgerOf()
    var copies = 0
    for e in parseLedger(l2).entries:
      if e.path in objs and e.class in FileClasses and e.form == "copy":
        inc copies
    let copyRecorded = copies == objs.len
    let v = g.exec(repro & " system addon verify")
    step(LedgerCopy, copyRecorded and v.exitCode == 0,
         l2 & "\n--- verify exit " & $v.exitCode & "\n" & v.stdout & v.stderr)
    # 3. A change goes to the copy.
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
