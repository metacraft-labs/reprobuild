## A dynamic user's groups, in every check that judges a service's account.
##
## systemd sets a ``DynamicUser=yes`` service's supplementary groups with
## ``initgroups(3)`` for the dynamic user's name and its primary gid, and
## ``SupplementaryGroups=`` adds to them (systemd.exec(5)
## ``SupplementaryGroups=``: "this option does not override, but extends
## the list of supplementary groups configured in the system group database
## for the user"). So a group whose member list names the dynamic user's
## name is one the service runs with, as its own group and
## ``SupplementaryGroups=`` are, and every check over the shared resolver
## (``repro_infra/service_account``) sees it:
##
## - the parse-time floor (``floorAccountRefusal``, through
##   ``parseAddOnUserProfile``): a ``passwd.group`` of the profile that names
##   the dynamic user;
## - the plan's account check of a waived unit (``floorWeakenedUnits``,
##   ``waivedAccountPrivilege``): the same;
## - the effective-unit check (``accountProblems``): ``getent group``'s
##   member lists (``memberGroupsOf``); without them the dynamic user's
##   groups are unknown, and refused.
##
## The carried-state confinement check (``confinementProblem``) is covered
## in ``repro_infra``'s ``t_service_account``. A static user is the control
## in each, and ``SupplementaryGroups=`` on a dynamic user is held in each.
##
## Mocks: the effective check's account databases are stubs, as in
## ``t_addon_floor_round5``, because the judgement is under test.

import std/[strutils, unittest]

import repro_infra/profile
import repro_infra/errors
import repro_addon/addon_apply
import repro_addon/effective_floor

const Prefix = "/repro/store/prefixes/svc/1.0"

proc unitStanza(name, service: string; extra = ""): string =
  "systemd.systemUnit {\n  name = \"" & name & "\"\n  content = \"[Unit]\n" &
    "Description=x\n\n[Service]\n" & service & "\n[Install]\n" &
    "WantedBy=multi-user.target\n\"\n" & extra & "}\n"

proc groupStanza(name: string; members: openArray[string]; gid = ""): string =
  var m: seq[string]
  for x in members: m.add("\"" & x & "\"")
  "passwd.group {\n  name = \"" & name & "\"\n" &
    (if gid.len > 0: "  gid = \"" & gid & "\"\n" else: "") &
    "  members = [" & m.join(", ") & "]\n}\n"

proc refused(text: string): string =
  try:
    discard parseAddOnUserProfile(text)
  except ESystemProfileInvalid as e:
    return e.msg
  ""

proc weakened(text: string): string =
  ## The plan's confinement changes for the profile ``text`` on a host with
  ## no generation yet (every unit is new).
  floorWeakenedUnits(SystemProfile(), parseAddOnUserProfile(text)).join("\n")

let dynUnit = unitStanza("dynsvc.service", "DynamicUser=yes\nExecStart=" &
  Prefix & "/bin/svc\n")
let staticUnit = unitStanza("svc.service", "User=svc\nExecStart=" & Prefix &
  "/bin/svc\n")
const SvcInSudo = "passwd.user {\n  name = \"svc\"\n  groups = [\"sudo\"]\n}\n"
  ## A static account the profile puts in sudo (a declared account takes
  ## its groups through ``groups``, not a group's ``members``).
const Waiver = "  floorExceptions = [\"serviceFloor: an operator approved it\"]\n"

suite "the parse-time floor: the groups that name a dynamic user":
  test "a privileged group of the profile that names the dynamic user":
    check "privileged group sudo" in refused(groupStanza("sudo", ["dynsvc"]) &
      dynUnit)
    check "privileged group root" in refused(groupStanza("root", ["dynsvc"]) &
      dynUnit)

  test "a group of gid 0 the profile creates for the dynamic user":
    check "gid 0" in refused(groupStanza("dynzero", ["dynsvc"], gid = "0") &
      dynUnit)

  test "SupplementaryGroups= on a dynamic user":
    check "privileged group sudo" in refused(unitStanza("dynsvc.service",
      "DynamicUser=yes\nSupplementaryGroups=sudo\nExecStart=" & Prefix &
      "/bin/svc\n"))

  test "the controls: a static user in sudo; a dynamic user in no privileged group":
    check "privileged group sudo" in refused(SvcInSudo & staticUnit)
    check refused(groupStanza("dynsvc-data", ["dynsvc"]) & dynUnit) == ""
    check refused(dynUnit) == ""

suite "the plan's check of a waived unit: the groups that name a dynamic user":
  test "a privileged group of the profile that names the dynamic user":
    let unit = unitStanza("dynsvc.service", "DynamicUser=yes\nExecStart=" &
      Prefix & "/bin/svc\n", Waiver)
    check "runs in the privileged group sudo" in weakened(
      groupStanza("sudo", ["dynsvc"]) & unit)
    check "runs with gid 0" in weakened(
      groupStanza("dynzero", ["dynsvc"], gid = "0") & unit)

  test "the controls: a static user in sudo; a dynamic user in no privileged group":
    let s = unitStanza("svc.service", "User=svc\nExecStart=" & Prefix &
      "/bin/svc\n", Waiver)
    check "runs in the privileged group sudo" in weakened(SvcInSudo & s)
    let d = unitStanza("dynsvc.service", "DynamicUser=yes\nExecStart=" &
      Prefix & "/bin/svc\n", Waiver)
    check "privileged" notin weakened(groupStanza("dynsvc-data", ["dynsvc"]) & d)
    check "runs in the privileged group disk" in weakened(unitStanza(
      "dynsvc.service", "DynamicUser=yes\nSupplementaryGroups=disk\n" &
      "ExecStart=" & Prefix & "/bin/svc\n", Waiver))

# The effective check's account databases: ``svc`` is a static account,
# any other name none (a dynamic user's while its unit is stopped).
proc uidOf(n: string): int =
  case n
  of "root": 0
  of "svc": 1000
  else: -1

proc groupsOf(n: string): seq[string] = @[n]

proc gidOf(g: string): int =
  case g
  of "root": 0
  of "disk": 6
  of "sudo": 27
  of "svc": 1000
  else: -1

proc noName(uid: int): string = ""

suite "the effective check: a dynamic user's groups":
  test "a dynamic user whose groups cannot be listed is refused":
    let p = accountProblems("dynsvc", "", "", "yes", "dynsvc.service", uidOf,
      groupsOf, gidOf, noName).join("\n")
    check "the groups that name the dynamic user dynsvc" in p
    check "refused" in p

  test "SupplementaryGroups= on a dynamic user":
    check "privileged group disk" in accountProblems("dynsvc", "", "disk",
      "yes", "dynsvc.service", uidOf, groupsOf, gidOf, noName).join("\n")

  test "the control: a static user in sudo":
    let p = accountProblems("svc", "", "", "no", "svc.service", uidOf,
      proc (n: string): seq[string] = @[n, "sudo"], gidOf, noName)
    check "privileged group sudo" in p.join("\n")

# The rest takes the groups that name a dynamic user (``memberGroupsOf``).
proc memberGroupsOf(n: string): seq[string] =
  case n
  of "dynsvc", "svc": @["disk"]
  of "dynroot": @["root"]
  of "dyncustom": @["nosuchgroup"]
  else: @[]

suite "the effective check lists the groups that name a dynamic user":
  test "a privileged group that names the dynamic user":
    let p = accountProblems("dynsvc", "", "", "yes", "dynsvc.service", uidOf,
      groupsOf, gidOf, noName, memberGroupsOf).join("\n")
    check "privileged group disk" in p
    check "cannot list" notin p
    check "privileged group root" in accountProblems("dynroot", "", "", "yes",
      "dynroot.service", uidOf, groupsOf, gidOf, noName,
      memberGroupsOf).join("\n")
    check "privileged group disk" in accountProblems("", "", "", "yes",
      "dynsvc.service", uidOf, groupsOf, gidOf, noName,
      memberGroupsOf).join("\n")

  test "a group getent does not know is refused":
    check "which getent does not know" in accountProblems("dyncustom", "", "",
      "yes", "dyncustom.service", uidOf, groupsOf, gidOf, noName,
      memberGroupsOf).join("\n")

  test "the controls: a dynamic user no group names; a static user's groups":
    check accountProblems("dynx", "", "", "yes", "dynx.service", uidOf,
      groupsOf, gidOf, noName, memberGroupsOf).len == 0
    # A static account's groups come from ``groupsOf``, not the dynamic
    # user's lookup: ``svc``'s own group only, so no problem.
    check accountProblems("svc", "", "", "no", "svc.service", uidOf,
      groupsOf, gidOf, noName, memberGroupsOf).len == 0
