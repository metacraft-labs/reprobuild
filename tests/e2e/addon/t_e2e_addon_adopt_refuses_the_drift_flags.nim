## Gate ``e2e_addon_adopt_refuses_the_drift_flags`` (milestone A18,
## verification ``addon_adopt_refuses_the_drift_flags``; ReproOS Add-On
## Mode §11.2: adopt writes nothing to the object it claims; CLI page
## ``system/addon.md`` §"``repro system adopt``").
##
## On a bootstrapped add-on host, an unowned account (``useradd``, shell
## ``/bin/sh``), its unowned group (no members) and an unowned file
## (``/etc/repro-fixture/adopt.conf``, ``theirs``) all differ from the
## profile (shell ``/usr/sbin/nologin``, member ``root``, content ``ours``).
## Then:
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
## 3. An adopt holds what an earlier adopt claimed (§11.2 step 3: an adopt
##    changes only the resource it names, accounts included; the hold once
##    covered files only): the account is adopted first, then its group,
##    then the file. After each later adopt the accounts adopted before it
##    keep their ``/etc/passwd`` and ``/etc/group`` lines, its ledger diff
##    names no ``update`` of them, and the ledger still owns them.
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
## Falsifying mutation ``REPRO_ADDON_MUTATION=adopt-converges-held-accounts``
## (the adopt holds files but converges an owned account other than
## declared): the hold steps of 3 go red -- the group's adopt updates the
## account (its shell becomes ``/usr/sbin/nologin``), the file's adopt
## updates the group (``root`` joins it) -- and steps 1 and 2 stay green.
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
  GroupAddress = "group:" & FxUser
  FileAddress = "systemFile:" & FxFile
  Profile = """addOn {
  managedEtcPrefixes = ["/etc/repro-fixture/"]
}

passwd.user {
  name = """" & FxUser & """"
  shell = "/usr/sbin/nologin"
}

passwd.group {
  name = """" & FxUser & """"
  members = ["root"]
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

proc diffUpdates(adoptOut, address: string): bool =
  ## Whether an adopt's ledger diff (its standard output) has an ``update``
  ## line for ``address`` (``  update<TAB><target><TAB><address>``).
  for line in adoptOut.splitLines():
    let f = line.strip().split('\t')
    if f.len >= 3 and f[0] == "update" and f[2] == address: return true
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
    let groupBefore = g.run("getent group " & FxUser)
    step("the fixture group exists without members (useradd's own group)",
         groupBefore.strip().endsWith(":"), groupBefore)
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
    # is, each checked right after its own adopt. The account is adopted
    # first, then its group, then the file, so each later adopt is also the
    # hold's case (3): what an earlier adopt claimed is held at its state.
    proc holds(after: string; r: ExecOut; addresses: openArray[string]) =
      for a in addresses:
        let (cmd, before) =
          if a == UserAddress: ("getent passwd ", passwdBefore)
          else: ("getent group ", groupBefore)
        let now = g.run(cmd & FxUser)
        step("hold: after the adopt of " & after & ", " & a & " keeps its " &
             "line", now == before, before & " -> " & now)
        step("hold: the adopt of " & after & " names no update of " & a,
             not diffUpdates(r.stdout, a), r.stdout)
        step("hold: the ledger still owns " & a & " after the adopt of " &
             after, ownsResource(g.ledgerOf(), a), "")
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
    block:
      let r = g.adoptResource(repro, "adopt-plain", Profile, GroupAddress)
      step("positive control: adopt " & GroupAddress & " without a flag: " &
           "exit 0", r.exitCode == 0, "exit " & $r.exitCode & "\n" &
           r.stdout & r.stderr)
      let owned = ownsResource(g.ledgerOf(), GroupAddress)
      let groupNow = g.run("getent group " & FxUser)
      step("positive control: the group is adopted as it is",
           owned and groupNow == groupBefore,
           "owned " & $owned & ": " & groupNow)
      holds(GroupAddress, r, [UserAddress])
    block:
      let r = g.adoptResource(repro, "adopt-plain", Profile, FileAddress)
      step("positive control: adopt " & FileAddress & " without a flag: " &
           "exit 0", r.exitCode == 0, "exit " & $r.exitCode & "\n" &
           r.stdout & r.stderr)
      let c = collisionOf(g.ledgerOf(), FileAddress)
      step("positive control: the file is adopted as it is",
           c == "adopt" and g.run("cat " & FxFile) == "theirs\n", c)
      holds(FileAddress, r, [UserAddress, GroupAddress])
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
