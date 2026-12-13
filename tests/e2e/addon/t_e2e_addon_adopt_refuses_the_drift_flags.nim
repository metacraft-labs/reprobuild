## Gate ``e2e_addon_adopt_refuses_the_drift_flags`` (milestone A18,
## verification ``addon_adopt_refuses_the_drift_flags``; ReproOS Add-On
## Mode §11.2: adopt writes nothing to the object it claims; CLI page
## ``system/addon.md`` §"``repro system adopt``").
##
## On a bootstrapped add-on host, an unowned account (``useradd``, shell
## ``/bin/sh``) and an unowned file (``/etc/repro-fixture/adopt.conf``,
## ``theirs``) both differ from the profile (shell ``/usr/sbin/nologin``,
## content ``ours``). Then:
##
## 1. ``repro system adopt <address> --profile <file> --reconcile-drift``
##    and the same with ``--accept-drift``, for the account and for the
##    file, each exit 2 with a usage error naming the flag. After all four
##    the account's passwd line and the file's bytes are as they were,
##    ``current`` names the same generation and the ledger is unchanged.
## 2. Positive control: the same adopt without the flag claims each as it
##    is, each checked right after its own adopt: exit 0, the file
##    unchanged and recorded with ``collision = adopt``, and the account's
##    passwd line unchanged with the ledger owning it.
##
## Falsifying mutation ``REPRO_ADDON_MUTATION=adopt-accepts-drift-flags``
## (adopt declares the flags again and they reach the apply): red, 7 of 14
## steps on debian-13 at 6bb50ceefc. Each flagged adopt is no longer a usage
## error. The file's adopt with ``--reconcile-drift`` exits 0 and commits a
## generation, so "no generation was committed" and "the ledger is
## unchanged" are red. The account's flagged adopts exit 2 on the adopt-time
## collision check ("would be reconcile, not adopted as it is"), so its
## passwd line is not rewritten even under the mutation.
##
## Opt-in: ``REPRO_ADDON_VM_GATES=1``
## (``just e2e_addon_adopt_refuses_the_drift_flags``).
##
## *Mocking.* None: stock images, the real add-on and the host's own account
## database.

import std/[json, os, strutils, times, unittest]

import repro_test_support/reasoned_skip
import repro_addon/ledger

import ./addon_testbed

const
  FxUser = "repro-a18-adopt"
  FxFile = "/etc/repro-fixture/adopt.conf"
  UserAddress = "user:" & FxUser
  FileAddress = "systemFile:" & FxFile
  Profile = """addOn {
  managedEtcPrefixes = ["/etc/repro-fixture/"]
}

passwd.user {
  name = """" & FxUser & """"
  shell = "/usr/sbin/nologin"
}

fs.systemFile {
  path = """" & FxFile & """"
  content = "ours
"
}
"""

proc collisionOf(ledgerText, resource: string): string =
  ## The ledger's ``collision`` for ``resource``, or "" when it has none.
  for e in parseLedger(ledgerText).entries:
    if e.resource == resource: return e.collision
  ""

proc ownsResource(ledgerText, resource: string): bool =
  ## Whether the ledger has an entry for ``resource``. An adopted account
  ## carries no ``adopt`` collision mark (that names preserved file bytes,
  ## which an account has none of): owning it is what the adopt records.
  for e in parseLedger(ledgerText).entries:
    if e.resource == resource: return true
  false

proc runBase(b: BaseImage; record: JsonNode): seq[string] =
  var g: Guest
  let steps = newJArray()
  var fails: seq[string]
  proc step(name: string; ok: bool; detail: string) =
    steps.add(%*{"step": name, "ok": ok, "detail": detail})
    if not ok: fails.add(b.name & ": " & name & ": " & detail)
  try:
    g = newGuest(b)
    g.boot()
    g.prepareBase()
    let (repro, sha) = g.installArtefact()
    record["artefactSha256"] = %sha
    if not g.bootstrapAddon(repro, step):
      return fails
    discard g.run("useradd -M -s /bin/sh " & FxUser & " && mkdir -p " &
                  "/etc/repro-fixture && printf 'theirs\\n' > " & FxFile)
    let passwdBefore = g.run("getent passwd " & FxUser)
    let fileBefore = g.sha256InGuest(FxFile)
    let genBefore = g.run("readlink /var/lib/repro/system/current; true")
    let ledgerBefore = g.ledgerOf()
    for address in [UserAddress, FileAddress]:
      for flag in ["--reconcile-drift", "--accept-drift"]:
        let p = g.putProfile("adopt-flag", Profile)
        let r = g.exec(repro & " system adopt " & address & " --profile " &
                       p & " " & flag, timeoutSec = 1200)
        step("adopt " & address & " " & flag & ": exit 2, a usage error " &
             "naming the flag",
             r.exitCode == 2 and flag in r.stderr,
             "exit " & $r.exitCode & "\n" & r.stdout & r.stderr)
    let passwdAfter = g.run("getent passwd " & FxUser)
    step("the account's passwd line is unchanged", passwdAfter ==
         passwdBefore, passwdBefore & " -> " & passwdAfter)
    step("the file's bytes are unchanged", g.sha256InGuest(FxFile) ==
         fileBefore, fileBefore)
    step("no generation was committed",
         g.run("readlink /var/lib/repro/system/current; true") == genBefore,
         genBefore)
    step("the ledger is unchanged", g.ledgerOf() == ledgerBefore, "")
    # Positive control: the same adopts without the flag claim each as it
    # is. Each is checked right after its own adopt: a later adopt of
    # another address does not hold an adopted account at its state (issue
    # 2026-12-13-an-adopt-converges-an-account-an-earlier-adopt-claimed-
    # instead-of-holding-it), which is not what this gate measures.
    block:
      let r = g.adoptResource(repro, "adopt-plain", Profile, FileAddress)
      step("positive control: adopt " & FileAddress & " without a flag: " &
           "exit 0", r.exitCode == 0, "exit " & $r.exitCode & "\n" &
           r.stdout & r.stderr)
      let c = collisionOf(g.ledgerOf(), FileAddress)
      step("positive control: the file is adopted as it is",
           c == "adopt" and g.run("cat " & FxFile) == "theirs\n", c)
    block:
      let r = g.adoptResource(repro, "adopt-plain", Profile, UserAddress)
      step("positive control: adopt " & UserAddress & " without a flag: " &
           "exit 0", r.exitCode == 0, "exit " & $r.exitCode & "\n" &
           r.stdout & r.stderr)
      let owned = ownsResource(g.ledgerOf(), UserAddress)
      let passwdNow = g.run("getent passwd " & FxUser)
      step("positive control: the account is adopted as it is",
           owned and passwdNow == passwdBefore,
           "owned " & $owned & ": " & passwdNow)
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

suite "e2e_addon_adopt_refuses_the_drift_flags":
  test "adopt refuses --reconcile-drift and --accept-drift and writes nothing":
    if not gatesEnabled():
      skip("add-on VM gate: set REPRO_ADDON_VM_GATES=1 (just e2e_addon_adopt_refuses_the_drift_flags)")
    else:
      var failures: seq[string]
      for b in selectedBases():
        let record = %*{"gate": "e2e_addon_adopt_refuses_the_drift_flags",
          "base": b.name, "arch": b.debArch,
          "backend": (if useIncus(): "incus" else: "qemu"),
          "mutation": mutation(), "reprobuild": gitHead(),
          "started": $now().utc}
        let f = runBase(b, record)
        record["verdict"] = %(if f.len == 0: "green" else: "red")
        record["finished"] = %($now().utc)
        echo "record: ", writeRecord("e2e_addon_adopt_refuses_the_drift_flags", record)
        failures.add(f)
      for f in failures: echo "FAIL ", f
      check failures.len == 0
