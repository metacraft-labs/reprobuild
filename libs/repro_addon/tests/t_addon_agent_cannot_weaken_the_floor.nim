## An unattended (deploy-agent) apply may not weaken a service's
## confinement (ReproOS Add-On Mode §10.1, *An agent apply never weakens
## the floor*): a new whole-floor waiver, a new named exception, or a
## waived unit moved onto root, gid 0 or a privileged group is an
## operator's apply, exactly as a strengthening of the floor already was.
## So is adding, changing or removing a drop-in over a unit the profile
## does not define (a distribution package's, which the floor does not
## cover and which may run as root).
##
## Before this rule the asymmetry was the defect recorded in reprobuild-pm
## ``issues/2026-11-12-agent-applies-can-weaken-confinement-unattended-but-cannot-strengthen-it-so-the-management.md``:
## an agent tick could add root units and new exceptions, printed only in
## a plan nobody reads, while removing an exception needed an operator.
##
## Falsifying builds (``scripts/run_addon_unit_mutation.sh``):
## ``-d:reproAddonMutation=agent-may-weaken-floor`` turns every weakening
## case red; ``agent-may-change-package-dropins`` turns the package
## drop-in cases red; ``agent-take-over-reads-stored-bytes`` turns the
## bootstrapped-host take-over case red; ``numeric-gids-by-name`` (group
## names compared, numbers taken as written) turns the cases of a group
## written by number red; ``account-gid-names-from-sysusers-ids`` (a
## sysusers entry's requested id taken as its group's gid) turns the cases
## of a number a sysusers entry requests red; ``gids-judged-however-reached``
## (a gid reached through a name judged by number too) turns the control of
## a sysusers group given by name red.
##
## No mocks. The profiles are parsed by the production parsers the add-on
## plan uses -- the stored generation by ``parseStoredUserProfile``, the
## target by ``parseAddOnUserProfile`` -- and the agent's refusal set is
## computed by the production procs the plan calls. The plan itself
## (``runAddonApply`` with ``planOnly``) cannot be driven here: on the
## NixOS build host ``/etc/systemd/system`` is a symbolic link, which the
## collision pass refuses before the floor is looked at (threat model
## G29). A non-plan agent apply needs root and a bootstrapped host; the VM
## gates provide those.

import std/[os, strutils, unittest]

import repro_infra
import repro_infra/intent
import repro_infra/service_floor
import repro_addon/[addon_apply, cli, ledger]

const Prefix = "/repro/store/prefixes/svc/1.0"

proc unitStanza(name, service: string; extra = ""): string =
  "systemd.systemUnit {\n  name = \"" & name & "\"\n  content = \"[Unit]\n" &
    "Description=x\n\n[Service]\n" & service & "\n[Install]\n" &
    "WantedBy=multi-user.target\n\"\n" & extra & "}\n"

proc waived(why: string): string =
  "  floorExceptions = [\"serviceFloor: " & why & "\"]\n"

const Accounts = "passwd.user {\n  name = \"svc\"\n}\n\n"

proc storedAs(installed: string): string =
  ## The stored generation an add-on apply of the profile ``installed``
  ## leaves (``runAddonApply`` stores ``renderProfileText`` of the profile
  ## as the add-on parsed it): a unit the floor reached, waived or not,
  ## carries ``hardening = "serviceFloor"`` and its floor version.
  renderProfileText(parseAddOnUserProfile(installed))

proc planOf(previousStored, target: string): AddonApplyResult =
  ## The confinement changes the add-on plan of ``target`` reports on a
  ## host whose current generation is ``previousStored`` (stored form; ""
  ## for a host with none), parsed as the plan parses them.
  let state = getTempDir() / ("repro-addon-weaken-" & $getCurrentProcessId())
  removeDir(state)
  createDir(state)
  defer: removeDir(state)
  let previous = if previousStored.len > 0:
                   parseStoredUserProfile(previousStored, state)
                 else: SystemProfile()
  planFloorChanges(result, previous, Ledger(), parseAddOnUserProfile(target))

suite "an agent apply cannot weaken the floor":
  test "a new waiver, a new exception and root under a waiver need an operator":
    let previous = Accounts &
      # floored, no exception
      unitStanza("a.service", "User=svc\nExecStart=" & Prefix & "/bin/a\n") &
      # floored, no exception
      unitStanza("b.service", "User=svc\nExecStart=" & Prefix & "/bin/b\n") &
      # waived, as an unprivileged account
      unitStanza("e.service", "User=svc\nExecStart=" & Prefix & "/bin/e\n",
                 waived("an operator approved it")) &
      # floored with an exception the target keeps
      unitStanza("f.service", "User=svc\nExecStart=" & Prefix & "/bin/f\n",
                 "  floorExceptions = [\"UMask: shares files\"]\n") &
      # waived as root, approved by an operator
      unitStanza("g.service", "ExecStart=" & Prefix & "/bin/g --v1\n",
                 waived("an operator approved root"))
    let target = Accounts &
      # a new named exception
      unitStanza("a.service", "User=svc\nExecStart=" & Prefix & "/bin/a\n",
                 "  floorExceptions = [\"UMask: shares files\"]\n") &
      # a new whole-floor waiver (it runs as root: no User=)
      unitStanza("b.service", "ExecStart=" & Prefix & "/bin/b\n",
                 waived("a signed profile says so")) &
      # a new unit with a waiver
      unitStanza("c.service", "ExecStart=" & Prefix & "/bin/c\n",
                 waived("a signed profile says so")) &
      # a new unit with a named exception
      unitStanza("d.service", "User=svc\nExecStart=" & Prefix & "/bin/d\n",
                 "  floorExceptions = [\"UMask: shares files\"]\n") &
      # a waived unit moved onto root
      unitStanza("e.service", "User=root\nExecStart=" & Prefix & "/bin/e\n",
                 waived("an operator approved it")) &
      # unchanged confinement: never named
      unitStanza("f.service", "User=svc\nExecStart=" & Prefix & "/bin/f\n",
                 "  floorExceptions = [\"UMask: shares files\"]\n") &
      unitStanza("g.service", "ExecStart=" & Prefix & "/bin/g --v2\n",
                 waived("an operator approved root"))
    let r = planOf(storedAs(previous), target)
    # What the agent refuses: the production decision ``runAddonApply``
    # raises ``AddonNeedsOperator`` (``aoOperatorAction``) from.
    let refused = agentApplyRefusal(r)
    checkpoint "the agent's refusal: " & refused
    check refused.startsWith("operator action required")
    for u in ["a.service", "b.service", "c.service", "d.service",
              "e.service"]:
      checkpoint u & " weakens its confinement in an unattended apply"
      check u in refused
    for u in ["f.service", "g.service"]:
      check u notin refused
    check r.floorWeakened == @[
      "a.service (floor version " & FloorVersion & ", exception UMask added)",
      "b.service (whole floor waived; runs as root)",
      "c.service (whole floor waived on a new unit; runs as root)",
      "d.service (floor version " & FloorVersion &
        ", exception UMask added on a new unit)",
      "e.service (whole floor waived; account changes: runs as root)"]
    # Each is printed in the operator's plan, apart from the other lists.
    let rendered = renderAddonSections(r)
    check "service floor weakened" in rendered
    for l in r.floorWeakened: check ("  " & l & "\n") in rendered

  test "a privileged group given to a waived unit's account needs an operator":
    let unit = unitStanza("e.service", "User=svc\nExecStart=" & Prefix &
                          "/bin/e\n", waived("an operator approved it"))
    let r = planOf(storedAs(Accounts & unit),
      "passwd.user {\n  name = \"svc\"\n  groups = [\"sudo\"]\n}\n\n" & unit)
    check r.floorWeakened ==
      @["e.service (whole floor waived; account changes: runs in the " &
        "privileged group sudo)"]
    check "e.service" in agentApplyRefusal(r)

  # A group written as a number is the group of that gid: systemd hands a
  # numeric Group= or SupplementaryGroups= value to the kernel as it is.
  # The plan resolves the number through its group database, the profile's
  # own pinned ``passwd.group`` gids, so it decides the same on every host
  # and never reads this host's /etc/group. ``GroupDb`` is that database
  # for these cases: disk at gid 6 and shadow at gid 42, the Debian base's
  # numbers.
  const GroupDb = "passwd.group {\n  name = \"disk\"\n  gid = \"6\"\n}\n\n" &
    "passwd.group {\n  name = \"shadow\"\n  gid = \"42\"\n}\n\n"

  proc waivedSvc(service: string): string =
    unitStanza("e.service", "User=svc\n" & service & "ExecStart=" & Prefix &
               "/bin/e\n", waived("an operator approved it"))

  test "a waived unit given a privileged group by number needs an operator":
    for (service, why) in [
        ("SupplementaryGroups=6\n",
         "runs in the privileged group disk (gid 6)"),
        ("Group=42\n", "runs in the privileged group shadow (gid 42)")]:
      checkpoint service
      let r = planOf(storedAs(Accounts & GroupDb & waivedSvc("")),
                     Accounts & GroupDb & waivedSvc(service))
      check r.floorWeakened ==
        @["e.service (whole floor waived; account changes: " & why & ")"]
      # The unattended tick's decision: ``runAddonApply`` raises
      # ``AddonNeedsOperator`` with it and writes nothing.
      let refused = agentApplyRefusal(r)
      check refused.startsWith("operator action required")
      check "e.service" in refused
    # A membership written by number is the same group.
    let member = "passwd.user {\n  name = \"svc\"\n  groups = [\"6\"]\n}\n\n"
    let m = planOf(storedAs(Accounts & GroupDb & waivedSvc("")),
                   member & GroupDb & waivedSvc(""))
    check m.floorWeakened == @["e.service (whole floor waived; account " &
      "changes: runs in the privileged group disk (gid 6))"]
    check "e.service" in agentApplyRefusal(m)

  test "a waived unit given a group by a number the profile does not name needs an operator":
    # Without a group of the profile at that gid, the plan cannot tell what
    # gid 6 or 42 is on a host (disk and shadow on Debian), so the profile
    # does not show the unit unprivileged: an operator decides.
    for (service, gid) in [("SupplementaryGroups=6\n", "6"),
                           ("Group=42\n", "42")]:
      checkpoint service
      let r = planOf(storedAs(Accounts & waivedSvc("")),
                     Accounts & waivedSvc(service))
      check r.floorWeakened == @["e.service (whole floor waived; account " &
        "changes: runs with gid " & gid & ", which the profile does not " &
        "show unprivileged)"]
      check "e.service" in agentApplyRefusal(r)

  test "a waived unit given an unprivileged group by number is not refused":
    # The control: the profile's group at that gid is not a privileged one.
    let groups = GroupDb &
      "passwd.group {\n  name = \"svcdata\"\n  gid = \"1500\"\n}\n\n"
    for service in ["SupplementaryGroups=1500\n", "Group=1500\n"]:
      checkpoint service
      let r = planOf(storedAs(Accounts & groups & waivedSvc("")),
                     Accounts & groups & waivedSvc(service))
      check r.floorWeakened.len == 0
      check agentApplyRefusal(r) == ""
    # A unit an operator already applied in such a group keeps it: only a
    # change is the operator's.
    let kept = Accounts & GroupDb & waivedSvc("SupplementaryGroups=6\n")
    let same = planOf(storedAs(kept), kept)
    check same.floorWeakened.len == 0
    check agentApplyRefusal(same) == ""

  # A ``linux.sysusersEntry`` id is a request: systemd-sysusers creates the
  # group at another gid when that one is taken (by disk at 6, say), so the
  # group it names is not the group a number names on the host.
  proc sysusersGroup(id: string): string =
    "linux.sysusersEntry {\n  name = \"svcgrp\"\n  kind = \"group\"\n" &
      "  id = \"" & id & "\"\n}\n\n"

  proc gidUnknown(gid: string): seq[string] =
    @["e.service (whole floor waived; account changes: runs with gid " & gid &
      ", which the profile does not show unprivileged)"]

  test "a waived unit given a number a sysusers group requests needs an operator":
    # 6 and 42 are disk and shadow on a Debian host, where the entry's group
    # gets another gid; 1500 is refused alike, since the plan cannot tell a
    # free gid from a taken one (Group=svcgrp, by name, is not refused).
    for (service, gid) in [("SupplementaryGroups=6\n", "6"),
                           ("Group=42\n", "42"), ("Group=1500\n", "1500")]:
      checkpoint service
      let groups = sysusersGroup(gid)
      let r = planOf(storedAs(Accounts & groups & waivedSvc("")),
                     Accounts & groups & waivedSvc(service))
      check r.floorWeakened == gidUnknown(gid)
      let refused = agentApplyRefusal(r)
      check refused.startsWith("operator action required")
      check "e.service" in refused
    # A membership written by number is the same group (useradd -G 6).
    let member = "passwd.user {\n  name = \"svc\"\n  groups = [\"6\"]\n}\n\n"
    let m = planOf(storedAs(Accounts & sysusersGroup("6") & waivedSvc("")),
                   member & sysusersGroup("6") & waivedSvc(""))
    check m.floorWeakened == gidUnknown("6")
    check "e.service" in agentApplyRefusal(m)

  test "a waived unit whose sysusers user requests the number of its Group= needs an operator":
    # The user's own group is the entry's request too: Group=6 is gid 6 on
    # the host, whatever the entry asked for.
    let svc = "linux.sysusersEntry {\n  name = \"svc\"\n  id = \"6\"\n}\n\n"
    let r = planOf(storedAs(svc & waivedSvc("")), svc & waivedSvc("Group=6\n"))
    check r.floorWeakened == gidUnknown("6")
    check "e.service" in agentApplyRefusal(r)

  test "a waived unit given a sysusers group by name is not refused":
    # The control: a group reached through its name is judged by the name,
    # which is the group systemd-sysusers creates, whatever its gid.
    let groups = sysusersGroup("1500")
    for service in ["Group=svcgrp\n", "SupplementaryGroups=svcgrp\n"]:
      checkpoint service
      let r = planOf(storedAs(Accounts & groups & waivedSvc("")),
                     Accounts & groups & waivedSvc(service))
      check r.floorWeakened.len == 0
      check agentApplyRefusal(r) == ""
    # So is a sysusers user's own group, its primary group by name.
    let svc2 = "linux.sysusersEntry {\n  name = \"svc2\"\n  id = \"1500\"\n}\n\n"
    let moved = unitStanza("e.service", "User=svc2\nExecStart=" & Prefix &
                           "/bin/e\n", waived("an operator approved it"))
    let u = planOf(storedAs(Accounts & svc2 & waivedSvc("")),
                   Accounts & svc2 & moved)
    check u.floorWeakened.len == 0
    check agentApplyRefusal(u) == ""

  test "a floored unit in a privileged group by number does not parse":
    # The parse-time floor resolves the number through the same database.
    # A SupplementaryGroups exception lifts the spelling rule only, never a
    # privileged group; a membership is not spelled in the unit at all.
    let supp = Accounts & GroupDb & unitStanza("f.service", "User=svc\n" &
      "SupplementaryGroups=6\nExecStart=" & Prefix & "/bin/f\n",
      "  floorExceptions = [\"SupplementaryGroups: a numeric group\"]\n")
    let member = "passwd.user {\n  name = \"svc\"\n  groups = [\"42\"]\n}\n\n" &
      GroupDb & unitStanza("f.service", "User=svc\nExecStart=" & Prefix &
      "/bin/f\n")
    for (profile, why) in [(supp, "privileged group disk (gid 6)"),
                           (member, "privileged group shadow (gid 42)")]:
      checkpoint profile
      try:
        discard parseAddOnUserProfile(profile)
        checkpoint "parsed; the floor should have refused it"
        fail()
      except ESystemProfileInvalid as e:
        checkpoint e.msg
        check why in e.msg
    # A number the profile does not name is left to the effective check,
    # which resolves it by gid on the host (getent) before the unit starts.
    discard parseAddOnUserProfile(Accounts & unitStanza("f.service",
      "User=svc\nSupplementaryGroups=6\nExecStart=" & Prefix & "/bin/f\n",
      "  floorExceptions = [\"SupplementaryGroups: a numeric group\"]\n"))

  test "a drop-in that moves a waived unit onto root needs an operator":
    # The account is read from the unit and the profile's drop-ins onto it,
    # as systemd reads it: a drop-in's User= wins.
    let unit = unitStanza("e.service", "User=svc\nExecStart=" & Prefix &
                          "/bin/e\n", waived("an operator approved it"))
    let r = planOf(storedAs(Accounts & unit), Accounts & unit &
      "systemd.systemDropIn {\n  unit = \"e.service\"\n  name = \"root\"\n" &
      "  content = \"[Service]\nUser=root\n\"\n}\n")
    check r.floorWeakened ==
      @["e.service (whole floor waived; account changes: runs as root)"]
    check "e.service" in agentApplyRefusal(r)

  test "a waived unit given a root command or capabilities needs an operator":
    # The account stays svc, but a '+' or '!' command, PermissionsStartOnly=
    # or ambient capabilities run with root's powers all the same.
    let before = Accounts & unitStanza("e.service", "User=svc\nExecStart=" &
      Prefix & "/bin/e\n", waived("an operator approved it"))
    for (service, why) in [
        ("ExecStartPre=+" & Prefix & "/bin/setup\n",
         "runs ExecStartPre=+" & Prefix & "/bin/setup as root"),
        ("ExecStartPre=!" & Prefix & "/bin/setup\n",
         "runs ExecStartPre=!" & Prefix & "/bin/setup as root"),
        ("PermissionsStartOnly=yes\nExecStartPre=" & Prefix & "/bin/setup\n",
         "runs its other commands as root (PermissionsStartOnly=)"),
        ("AmbientCapabilities=CAP_SYS_ADMIN\n",
         "runs with the ambient capabilities CAP_SYS_ADMIN")]:
      checkpoint service
      let r = planOf(storedAs(before), Accounts & unitStanza("e.service",
        "User=svc\n" & service & "ExecStart=" & Prefix & "/bin/e\n",
        waived("an operator approved it")))
      check r.floorWeakened ==
        @["e.service (whole floor waived; account changes: " & why & ")"]
      check "e.service" in agentApplyRefusal(r)

  test "a unit installed before the floor and now waived as root needs an operator":
    # Unconfined before (no floor) and after (waived): only its account
    # can weaken, and running as root where it ran as svc does.
    let prefloor = Accounts & unitStanza("p.service", "User=svc\nExecStart=" &
      Prefix & "/bin/p\n")
    let r = planOf(prefloor, Accounts & unitStanza("p.service", "ExecStart=" &
      Prefix & "/bin/p\n", waived("now as root")))
    check r.floorIntroduced.len == 0
    check r.floorWeakened ==
      @["p.service (whole floor waived; account changes: runs as root)"]
    check "p.service" in agentApplyRefusal(r)

  test "a unit that ran no command, now waived with one, needs an operator":
    # A socket with no command line had nothing to confine; a waiver that
    # comes with its first command line is a new root command.
    let socket = "systemd.systemUnit {\n  name = \"s.socket\"\n  content = " &
      "\"[Unit]\nDescription=x\n\n[Socket]\nListenStream=/run/s.sock\n" &
      "%EXEC%\n[Install]\nWantedBy=sockets.target\n\"\n%EXTRA%}\n"
    let r = planOf(storedAs(socket.replace("%EXEC%", "").replace("%EXTRA%", "")),
      socket.replace("%EXEC%", "ExecStartPre=" & Prefix & "/bin/s\n").
        replace("%EXTRA%", waived("prepares the socket")))
    check r.floorWeakened == @["s.socket (whole floor waived; runs as root)"]
    check "s.socket" in agentApplyRefusal(r)

  test "an exception that adds a value needs an operator":
    let unit = proc(adds: string): string =
      Accounts & unitStanza("f.service", "User=svc\nExecStart=" & Prefix &
        "/bin/f\n", "  floorExceptions = [\"AmbientCapabilities+" & adds &
        ": binds a low port\"]\n")
    let r = planOf(storedAs(unit("CAP_NET_BIND_SERVICE")),
                   unit("CAP_NET_BIND_SERVICE CAP_NET_RAW"))
    check r.floorWeakened == @["f.service (floor version " & FloorVersion &
      ", exception AmbientCapabilities+CAP_NET_BIND_SERVICE CAP_NET_RAW added)"]
    check "f.service" in agentApplyRefusal(r)

  test "a drop-in over a package's unit needs an operator":
    # cron.service is the distribution's and runs as root; the floor does
    # not cover it. A drop-in can give it a command line, an account or an
    # environment (LD_PRELOAD) that runs with root's powers, so adding,
    # changing or removing one is an operator's apply.
    let dropIn = proc(service: string): string =
      "systemd.systemDropIn {\n  unit = \"cron.service\"\n  name = \"tune\"\n" &
        "  content = \"[Service]\n" & service & "\"\n}\n"
    let collision = proc(service: string): string =
      "systemd.systemUnit {\n  name = \"ssh-agent.service\"\n" &
        "  content = \"[Service]\n" & service & "\"\n" &
        "  collision = \"dropIn\"\n}\n"
    let path = "/etc/systemd/system/cron.service.d/50-repro-tune.conf"
    let base = Accounts & unitStanza("a.service", "User=svc\nExecStart=" &
      Prefix & "/bin/a\n")
    for (before, after, want) in [
        ("", dropIn("ExecStartPre=" & Prefix & "/bin/x\n"),
         "cron.service (drop-in over a unit the profile does not define " &
           "added: " & path & ")"),
        (dropIn("Nice=5\n"), dropIn("Environment=LD_PRELOAD=" & Prefix &
           "/lib/x.so\n"),
         "cron.service (drop-in over a unit the profile does not define " &
           "changed: " & path & ")"),
        (dropIn("User=nobody\n"), "",
         "cron.service (drop-in over a unit the profile does not define " &
           "removed: " & path & ")"),
        ("", collision("User=root\n"),
         "ssh-agent.service (drop-in over a unit the profile does not " &
           "define added: collision = dropIn: ssh-agent.service)")]:
      checkpoint after
      let r = planOf(storedAs(base & before), base & after)
      check r.floorWeakened == @[want]
      let refused = agentApplyRefusal(r)
      check refused.startsWith("operator action required")
      check ("changes a drop-in over a unit the profile does not define") in
        refused
    # On a host with no generation, a profile's first such drop-in is an
    # operator's apply too.
    check planOf("", base & dropIn("Nice=5\n")).floorWeakened.len == 1

  test "a drop-in that cannot change what a package's unit runs is not refused":
    # The same drop-in again, and a drop-in with no [Service] and no
    # command line (an ordering), change nothing that runs.
    let base = Accounts & unitStanza("a.service", "User=svc\nExecStart=" &
      Prefix & "/bin/a\n")
    let same = base & "systemd.systemDropIn {\n  unit = \"cron.service\"\n" &
      "  name = \"tune\"\n  content = \"[Service]\nNice=5\n\"\n}\n"
    check planOf(storedAs(same), same).floorWeakened.len == 0
    let ordering = base & "systemd.systemDropIn {\n  unit = \"cron.service\"\n" &
      "  name = \"order\"\n  content = \"[Unit]\nAfter=a.service\n\"\n}\n"
    let r = planOf(storedAs(base), ordering)
    check r.floorWeakened.len == 0
    check agentApplyRefusal(r) == ""

  test "a root service's first deployment is an operator's apply":
    # A host with no stored generation: every waiver is new.
    let r = planOf("", unitStanza("c.service", "ExecStart=" & Prefix &
      "/bin/c\n", waived("a root service")))
    check r.floorWeakened ==
      @["c.service (whole floor waived on a new unit; runs as root)"]
    check agentApplyRefusal(r).len > 0

  test "after an operator deploys a root service, the agent applies it beside a floored one":
    # The adversarial-audit bed's shape (``t_e2e_addon_audit_bed``, gate
    # ``addon_adversarial_audit_bed``):
    # the agent's sequence 1 carries a waived root service and a new
    # floored one. Straight onto the bootstrapped host (no stored user
    # generation) the agent refuses it; once an operator has applied the
    # waived service, the same sequence is the agent's to apply.
    let waivedRoot = unitStanza("w.service", "ExecStart=/bin/sleep infinity\n",
                                waived("a test fixture"))
    let target = waivedRoot &
      unitStanza("f.service", "ExecStart=" & Prefix & "/bin/f 864000\n")
    let straight = planOf("", target)
    check straight.floorWeakened ==
      @["w.service (whole floor waived on a new unit; runs as root)"]
    check agentApplyRefusal(straight).len > 0
    let afterOperator = planOf(storedAs(waivedRoot), target)
    check afterOperator.floorWeakened.len == 0
    check afterOperator.floorIntroduced.len == 0
    check agentApplyRefusal(afterOperator) == ""

  test "a legacy agent's units are taken over as they run":
    # A migration commits what the legacy agent already applied: the
    # add-on has no generation to compare with, but nothing on the host is
    # weakened, so only the stricter-floor half refuses.
    let r = planOf("", unitStanza("c.service", "ExecStart=" & Prefix &
      "/bin/c\n", waived("installed by the legacy agent")))
    check r.floorWeakened.len == 1
    check agentApplyRefusal(r, migration = true) == ""
    check agentApplyRefusal(r).len > 0

  test "a legacy agent's take-over of a bootstrapped host is not refused":
    # The take-over happens on a bootstrapped host. Bootstrap stores
    # generation 0 by applying the empty user profile, so the host HAS a
    # stored user profile -- the empty one, stored as a lone newline -- but
    # no add-on user generation of its own: the take-over is exempt from
    # the weakening half. Over an operator's generation that declares
    # units it is not. The stored profile is written and read back from a
    # real state directory, as ``runAddonApply`` reads it.
    let state = getTempDir() / ("repro-addon-takeover-" & $getCurrentProcessId())
    removeDir(state)
    createDir(state)
    defer: removeDir(state)
    let target = unitStanza("c.service", "ExecStart=" & Prefix & "/bin/c\n",
                            waived("installed by the legacy agent"))
    proc takeOver(stored: string; migratedFrom = "66ac8b48"): string =
      ## The agent's refusal of ``target`` over the stored user profile
      ## ``stored`` ("" for no ``user.profile`` at all).
      if stored.len > 0:
        createDir(parentDir(userProfilePath(state)))
        writeFile(userProfilePath(state), stored)
      elif fileExists(userProfilePath(state)):
        removeFile(userProfilePath(state))
      let text = if fileExists(userProfilePath(state)):
                   readFile(userProfilePath(state)) else: ""
      let r = planOf(text, target)
      check r.floorWeakened ==
        @["c.service (whole floor waived on a new unit; runs as root)"]
      agentApplyRefusal(r, migration =
        isLegacyAgentTakeOver(migratedFrom, text, state))
    let bootstrapped = storedAs("")
    check bootstrapped == "\n"
    check takeOver(bootstrapped) == ""
    check takeOver("") == ""
    # Not a take-over: the same generation is the agent's ordinary apply.
    check "whole floor waived on a new unit" in
      takeOver(bootstrapped, migratedFrom = "")
    # Over an operator's generation with a unit, the take-over is judged
    # against it.
    let operator = storedAs(Accounts & unitStanza("a.service",
      "User=svc\nExecStart=" & Prefix & "/bin/a\n"))
    check "whole floor waived on a new unit" in takeOver(operator)

  test "what does not weaken confinement is not refused":
    # The same profile again; a unit installed before the floor (stored
    # without ``hardening``) and now waived keeps what it had: no floor.
    let profile = Accounts & unitStanza("f.service", "User=svc\nExecStart=" &
      Prefix & "/bin/f\n", "  floorExceptions = [\"UMask: shares files\"]\n")
    let same = planOf(storedAs(profile), profile)
    check same.floorWeakened.len == 0
    check same.floorIntroduced.len == 0
    check agentApplyRefusal(same) == ""
    let prefloor = unitStanza("p.service", "ExecStart=" & Prefix & "/bin/p\n")
    let r = planOf(prefloor, unitStanza("p.service", "ExecStart=" & Prefix &
      "/bin/p\n", waived("kept as it ran")))
    check r.floorWeakened.len == 0
    check r.floorIntroduced.len == 0
    check agentApplyRefusal(r) == ""
    # A waived unit as an account the profile does not create (the host's
    # www-data), or with capabilities and a root command it already had,
    # whose command line changes: its privilege is what it was.
    for service in ["User=www-data\n",
                    "User=svc\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n" &
                      "ExecStartPre=+" & Prefix & "/bin/setup\n"]:
      checkpoint service
      let waivedUnit = proc(v: string): string =
        Accounts & unitStanza("w.service", service & "ExecStart=" & Prefix &
          "/bin/w --" & v & "\n", waived("an operator approved it"))
      let w = planOf(storedAs(waivedUnit("v1")), waivedUnit("v2"))
      check w.floorWeakened.len == 0
      check agentApplyRefusal(w) == ""
    # Dropping an exception is still refused, as a stricter floor.
    let stricter = planOf(storedAs(profile), Accounts & unitStanza("f.service",
      "User=svc\nExecStart=" & Prefix & "/bin/f\n"))
    check stricter.floorWeakened.len == 0
    check "exception UMask removed" in agentApplyRefusal(stricter)

  test "the agent gates' waived fixture units are deployed by an operator first":
    # The shapes of the agent VM gates under tests/e2e/addon/, which once
    # handed such units straight to the agent and were refused:
    # fixture units under the test-bed waiver that run the base's own
    # binaries -- as root, under ``DynamicUser=``, and a disabled oneshot.
    # Straight onto a host whose stored generation lacks them, the agent
    # refuses them. Once an operator's apply stored each unit, under the
    # same waiver and account but with a placeholder command and no
    # credentials, the agent applies its real command, its credentials and
    # its health check. A health check added later to such a unit, which
    # is how those gates make a generation fail its confirm, is not refused
    # either; nor is a new target beside it, which runs no command and is
    # outside the floor.
    const Fixture = "a test fixture that runs the base's own binaries"
    let secretDecls = "secrets.secretFile {\n  service = \"r\"\n  name = \"tok\"\n" &
      "}\n\nsecrets.secretFile {\n  service = \"d\"\n  name = \"tok\"\n}\n\n"
    proc fixtures(placeholder: bool; health = ""): string =
      let run = if placeholder: "ExecStart=/bin/sleep infinity\n"
                else: "ExecStart=/bin/sh -c 'cat $$CREDENTIALS_DIRECTORY/tok; " &
                        "exec sleep infinity'\n"
      let creds = if placeholder: "" else: "  credentials = [\"tok\"]\n"
      (if placeholder: "" else: secretDecls) &
        unitStanza("r.service", run, waived(Fixture) & creds & health) &
        unitStanza("d.service", "DynamicUser=yes\n" & run,
                   waived(Fixture) & creds) &
        unitStanza("o.service", "Type=oneshot\nExecStart=/usr/bin/true\n",
                   waived(Fixture) & "  enabled = false\n")
    let straight = planOf("", fixtures(placeholder = false))
    check straight.floorWeakened == @[
      "r.service (whole floor waived on a new unit; runs as root)",
      "d.service (whole floor waived on a new unit)",
      "o.service (whole floor waived on a new unit; runs as root)"]
    check agentApplyRefusal(straight).len > 0
    let operator = storedAs(fixtures(placeholder = true))
    let after = planOf(operator, fixtures(placeholder = false))
    check after.floorWeakened.len == 0
    check after.floorIntroduced.len == 0
    check agentApplyRefusal(after) == ""
    let failing = planOf(storedAs(fixtures(placeholder = false)),
      fixtures(placeholder = false, "  healthCheck = \"tcp:127.0.0.1:9\"\n") &
      "systemd.systemUnit {\n  name = \"t.target\"\n  content = \"[Unit]\n" &
      "Description=t\n\n[Install]\nWantedBy=multi-user.target\n\"\n}\n")
    check failing.floorWeakened.len == 0
    check failing.floorIntroduced.len == 0
    check agentApplyRefusal(failing) == ""
