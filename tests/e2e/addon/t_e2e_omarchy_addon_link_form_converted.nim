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
##    plain Arch base. Bootstrap, then generation 1 (an ``fs.systemFile``):
##    the file is a link into the store.
## 2. **The base becomes Omarchy.** ``/etc/os-release`` is put back.
##    Generation 2, the same file with the same content and the account
##    named: the plan lists ``link-to-copy`` for the file; the apply
##    succeeds; the file is a regular file, root-owned 0644, with the same
##    bytes; the ledger records it as a copy; and ``verify`` reports no drift.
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
  Linked = "gen1 on the base presented as plain Arch: the fs.systemFile is a link into the store"
  PlanLists = "gen2 on Omarchy: the plan lists link-to-copy for the file"
  Converted = "gen2 on Omarchy: the apply turns the link into a root-owned 0644 copy with the same bytes"
  LedgerCopy = "gen2: the ledger records the file as a copy, and verify reports no drift"
  Changed = "gen3: a changed content is written to the copy"
  Uninstalled = "uninstall completes"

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
    let a1 = g.applyProfile(repro, "g1", addOnStanza() & fixtureFile("fixture = 1\n"))
    step(Linked, a1.exitCode == 0 and
           g.exec("test -L " & FixtureFile).exitCode == 0,
         "exit " & $a1.exitCode & "\n" & a1.stdout & a1.stderr & "\n" &
           g.run("ls -la " & FixturePrefix))
    if a1.exitCode != 0: return fails
    # 2. The base becomes Omarchy again.
    discard g.run("rm -f /etc/os-release && cp -a /root/os-release.saved /etc/os-release")
    let prof2 = addOnStanza(account) & fixtureFile("fixture = 1\n")
    let p2 = g.planProfile(repro, "g2", prof2)
    step(PlanLists, p2.exitCode == 0 and
           ("link-to-copy\t" & FixtureFile) in p2.stdout,
         "exit " & $p2.exitCode & "\n" & p2.stdout & p2.stderr)
    let a2 = g.applyProfile(repro, "g2", prof2)
    let st = g.run("stat -c '%F %a %u:%g' " & FixtureFile & " 2>&1").strip()
    step(Converted, a2.exitCode == 0 and st == "regular file 644 0:0" and
           g.run("cat " & FixtureFile) == "fixture = 1\n",
         "exit " & $a2.exitCode & ", " & st & "\n" & a2.stdout & a2.stderr)
    let l2 = g.ledgerOf()
    var copyRecorded = false
    for e in parseLedger(l2).entries:
      if e.path == FixtureFile and e.class in FileClasses and e.form == "copy":
        copyRecorded = true
    let v = g.exec(repro & " system addon verify")
    step(LedgerCopy, copyRecorded and v.exitCode == 0,
         l2 & "\n--- verify exit " & $v.exitCode & "\n" & v.stdout & v.stderr)
    # 3. A change goes to the copy.
    let a3 = g.applyProfile(repro, "g3", addOnStanza(account) &
                            fixtureFile("fixture = 3\n"))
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
