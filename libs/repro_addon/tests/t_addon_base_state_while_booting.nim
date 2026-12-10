## A switch while the host is still booting (ReproOS Add-On Mode §7.1,
## §13 decision 201).
##
## While systemd's boot transaction still runs (``systemctl
## is-system-running`` answers ``initializing`` or ``starting``), a unit the
## boot has not started yet reads ``inactive`` with a queued start job, or
## ``activating``. A switch that recorded that as the base's state
## (``baseActiveState``) would make a later hand-back stop a service the
## base runs (``unitHandBackAction`` stops a unit recorded as not running
## that runs then). So:
##
## 1. such a switch is refused with ``EAddOnHostBooting`` when it would
##    record a loaded base unit's state for the first time, and the refusal
##    names ``--accept-booting``;
## 2. with ``--accept-booting`` it switches, recording a unit that is
##    starting or has a queued start job as running, and reports each one;
## 3. the hand-back of a unit recorded that way never stops it.
##
## Falsifying builds, each red here: ``booting-switch-not-refused`` (case 1:
## the plan goes through and records the queued unit as inactive),
## ``booting-queued-recorded-inactive`` (cases 2 and 3: the flag is taken
## but the queued unit is still recorded as inactive, so its hand-back
## stops it), ``booting-switch-count-starting-dropped`` (case 2 through the
## switch: the switch decides not to count a starting unit, so its plan
## records the queued unit as inactive), ``booting-switch-recovery-exempt-dropped``
## (a revert or replay during the boot is refused, as an operator's switch
## is) and ``booting-queued-alias-unmatched`` (a unit the profile names by
## an alias, whose start job ``list-jobs`` lists under its primary name, is
## recorded as inactive under the flag).
##
## *Mocking.* The switch runs plan-only (no root, nothing written) over a
## dpkg fixture tree with the collision driver's two systemd seams
## replaced: ``unitProvision`` (what ``systemctl show`` would report, for
## the base observation and the transition planner alike) and
## ``bootState`` (what ``is-system-running`` and ``list-jobs`` would). The
## plan reports the base state each unit's ledger entry takes
## (``baseRecords``, what ``entriesFor`` records from the same
## observation); the ledger write itself needs root and a live systemd, and
## the hand-back is tested through ``unitHandBackAction``. A real boot
## cannot be held at "starting" for a unit test; the parser of ``list-jobs``
## is tested on its verbatim format.

import std/[options, os, sets, strutils, unittest]

import repro_infra/addon_diagnostics
import repro_addon/[addon_apply, base_identity, collision, ledger]

const Unit = "a9boot-fixture.service"
const Alias = "a9boot-alias.service"
  ## Another name of ``Unit`` (its ``Names``), as Debian's ``sshd.service``
  ## is of ``ssh.service``: ``list-jobs`` lists ``Unit``'s job by ``Unit``.
const Other = "a9boot-other.service"
  ## An unrelated base unit, inactive with nothing queued.

proc fixtureDriver(root: string; active: string; boot: HostBootState):
    CollisionDriver =
  createDir(root / "var/lib/dpkg/info")
  writeFile(root / "var/lib/dpkg/status", "")
  result = newDpkgDriver(root, proc(u: string): UnitProvision {.gcsafe.} =
    if u in [Unit, Alias]:
      UnitProvision(loadState: "loaded", unitFileState: "enabled",
                    activeState: active, names: @[Unit, Alias],
                    fragmentPath: "/usr/lib/systemd/system/" & Unit)
    elif u == Other:
      UnitProvision(loadState: "loaded", unitFileState: "enabled",
                    activeState: "inactive", names: @[Other],
                    fragmentPath: "/usr/lib/systemd/system/" & Other)
    else:
      UnitProvision(loadState: "not-found"))
  let b = boot
  result.bootState = proc(): HostBootState = b

proc unitStates(units: openArray[string]): string =
  for u in units:
    result.add("systemd.unitState {\n  name = \"" & u &
      "\"\n  state = \"running\"\n}\n")

proc planAt(name, active: string; boot: HostBootState; accept: bool;
            purpose = ""; units = @[Unit]): AddonApplyResult =
  ## A plan-only switch over a fixture: everything it observes of systemd
  ## comes from the fixture driver, so it runs end to end on a build host.
  let state = getTempDir() / ("repro-a9boot-" & name & "-" &
                              $getCurrentProcessId())
  let root = state & "-root"
  removeDir(state); removeDir(root)
  createDir(state / "addon")
  defer:
    removeDir(state)
    removeDir(root)
  writeFile(state / "addon" / "own.profile", "")
  writeFile(state / "addon" / "user.profile", "")
  writeLedger(state / "addon-ledger", Ledger(generation: "g1"))
  runAddonApply(AddonApplyOptions(stateDir: state,
    userProfileText: unitStates(units),
    planOnly: true, acceptBooting: accept, purpose: purpose,
    driver: fixtureDriver(root, active, boot),
    # The build host is not a matrix base; the plan is over a fixture.
    baseIdentity: some(BaseIdentity(id: "debian", versionId: "13",
                                    architecture: "amd64"))))

proc recorded(r: AddonApplyResult; unit: string): string =
  ## The ``baseActiveState`` the plan records for ``unit``'s first ledger
  ## entry; "(none)" when it records none.
  result = "(none)"
  for b in r.baseRecords:
    if b.address.endsWith(":" & unit): return b.activeState

let booting = HostBootState(systemState: "starting",
                            startQueued: toHashSet([Unit]))
let settled = HostBootState(systemState: "running")

suite "what systemd says about the boot":
  test "is-system-running: only initializing and starting are a boot":
    for s in ["initializing", "starting"]:
      check HostBootState(systemState: s).isBooting
    for s in ["running", "degraded", "maintenance", "stopping", "offline",
              "unknown", ""]:
      check not HostBootState(systemState: s).isBooting
  test "list-jobs: the units a queued job will start":
    # `systemctl list-jobs --no-legend --plain --full`, verbatim shape
    # (JOB UNIT TYPE STATE).
    let text = "112 cloud-final.service start waiting\n" &
      "98 cloud-config.service start running\n" &
      "120 a.service restart waiting\n" &
      "121 b.service reload-or-start waiting\n" &
      "122 c.service stop waiting\n" &
      "123 d.service try-restart waiting\n" &
      "124 e.service verify-active waiting\n" &
      "125 f.service reload waiting\n" &
      "\n"
    check startQueuedFromListJobs(text) == toHashSet(["cloud-final.service",
      "cloud-config.service", "a.service", "b.service"])
    check startQueuedFromListJobs("").len == 0
  test "show: every name a unit is known by":
    let u = unitProvisionFromShow("Id=ssh.service\nNames=ssh.service " &
      "sshd.service\nLoadState=loaded\nActiveState=inactive\n")
    check u.names == @["ssh.service", "sshd.service"]
    check unitProvisionFromShow("LoadState=not-found\n").names.len == 0
  test "a queued start job matches the unit by any of its names":
    let b = HostBootState(systemState: "starting",
                          startQueued: toHashSet(["ssh.service"]))
    let ssh = UnitProvision(names: @["ssh.service", "sshd.service"])
    check b.startQueuedFor("ssh.service", ssh)
    check b.startQueuedFor("sshd.service", ssh)
    # Control: an unrelated unit, and one systemd named nothing for.
    check not b.startQueuedFor("cron.service",
                               UnitProvision(names: @["cron.service"]))
    check not b.startQueuedFor("cron.service", UnitProvision())

suite "the base state a switch records":
  test "as reported, unless the boot is starting the unit and the flag counts it":
    let act = UnitProvision(activeState: "activating")
    let ina = UnitProvision(activeState: "inactive")
    check recordedBaseActiveState(UnitProvision(activeState: "active"), false,
                                  false) == "active"
    check recordedBaseActiveState(act, false, false) == "activating"
    check recordedBaseActiveState(ina, true, false) == "inactive"
    check recordedBaseActiveState(act, false, true) == "active"
    check recordedBaseActiveState(ina, true, true) == "active"
    # Inactive with nothing queued stays inactive, flag or not; a failed
    # unit is not one the boot is starting.
    check recordedBaseActiveState(ina, false, true) == "inactive"
    check recordedBaseActiveState(UnitProvision(activeState: "failed"), false,
                                  true) == "failed"
    # Reloading is running, always.
    check recordedBaseActiveState(UnitProvision(activeState: "reloading"),
                                  false, false) == "active"

suite "a hand-back of a unit the boot was starting":
  test "recorded under the flag it is left running; recorded as reported it is stopped":
    let counted = recordedBaseActiveState(UnitProvision(activeState: "inactive"),
                                          true, true)
    # The hand-back runs later, with the unit running (the boot started it).
    check unitHandBackAction(counted, "loaded", "active", quiet = true) == ""
    check unitHandBackAction(counted, "loaded", "active", quiet = false) == "restart"
    # The record the defect made: inactive, so the hand-back stops it.
    check unitHandBackAction("inactive", "loaded", "active", quiet = true) == "stop"

suite "a switch while the host is still booting":
  test "refused when it would first record a loaded base unit, naming the flag":
    var refused = false
    try:
      discard planAt("refused", "inactive", booting, accept = false)
    except EAddOn as e:
      refused = true
      check e.diagnostic == adHostBooting
      check "--accept-booting" in e.msg
      check Unit in e.msg
      check "starting" in e.msg
    check refused
  test "an operator's rollback is refused the same way":
    var refused = false
    try:
      discard planAt("rollback", "activating", booting, accept = false,
                     purpose = "rollback")
    except EAddOn as e:
      refused = e.diagnostic == adHostBooting
    check refused
  test "with --accept-booting, or as a recovery, it is not refused":
    let first = @[Unit]
    check bootingRefusal(booting, acceptBooting = true, exempt = false,
                         first) == ""
    check bootingRefusal(booting, acceptBooting = false, exempt = true,
                         first) == ""
    let why = bootingRefusal(booting, acceptBooting = false, exempt = false,
                             first)
    check "--accept-booting" in why and Unit in why
  test "a settled host, or a switch that first records nothing, is not refused":
    check bootingRefusal(settled, false, false, @[Unit]) == ""
    check bootingRefusal(booting, false, false, @[]) == ""
  test "only a loaded unit the ledger does not record yet is a first record":
    let obs = @[
      BaseUnitObservation(address: "unitState:" & Unit, unit: Unit, loaded: true),
      BaseUnitObservation(address: "unitState:absent.service",
                          unit: "absent.service", loaded: false),
      BaseUnitObservation(address: "systemUnit:known.service",
                          unit: "known.service", loaded: true)]
    check firstBaseRecords(obs, toHashSet(["systemUnit:known.service"])) ==
      @[Unit]
    check firstBaseRecords(obs, toHashSet(["unitState:" & Unit,
      "systemUnit:known.service"])).len == 0

suite "the base state the switch records while the host boots":
  test "with --accept-booting the switch records a queued base unit as running":
    let r = planAt("accept", "inactive", booting, accept = true)
    check r.recorded(Unit) == "active"
    check r.countedRunning == @[Unit & " (inactive, start job queued)"]
  test "on a settled host the flag counts nothing":
    # Control: the same unit, inactive with nothing queued once the boot is
    # over, is recorded as reported.
    let r = planAt("settled", "inactive", settled, accept = true)
    check r.recorded(Unit) == "inactive"
    check r.countedRunning.len == 0
  test "a recovery during the boot is not refused and counts queued units":
    for purpose in ["revert", "replay"]:
      var r: AddonApplyResult
      var refused = ""
      try:
        r = planAt("recovery-" & purpose, "inactive", booting,
                   accept = false, purpose = purpose)
      except EAddOn as e:
        refused = e.msg
      check refused == ""
      check r.recorded(Unit) == "active"
      check r.countedRunning == @[Unit & " (inactive, start job queued)"]
  test "a unit named by an alias is counted by its queued primary name":
    let r = planAt("alias", "inactive", booting, accept = true,
                   units = @[Alias, Other])
    check r.recorded(Alias) == "active"
    check r.countedRunning == @[Alias & " (inactive, start job queued)"]
    # Control: the unrelated base unit has no queued job and stays as
    # systemd reported it.
    check r.recorded(Other) == "inactive"
