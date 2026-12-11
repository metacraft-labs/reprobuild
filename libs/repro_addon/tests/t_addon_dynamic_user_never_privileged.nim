## ``DynamicUser=yes`` never combines with a privileged group or an existing
## account, whatever the unit's floor, exceptions or waiver (#645).
##
## ``DynamicUser=yes`` reads as a fresh, unprivileged account. systemd grants
## ``Group=`` and ``SupplementaryGroups=`` to that account as written, and
## uses a static user or group of the configured name instead when one
## exists (systemd.exec(5), ``DynamicUser=``). So a unit that combines it
## with a privileged group, or with an existing account, is refused:
##
## - when the add-on admits it (``parseAddOnUserProfile``), floored, with
##   exceptions, or with its whole floor waived (``serviceFloor: <why>``):
##   each group of the documented list (``service_floor``'s
##   ``PrivilegedGroups`` and ``DynamicUserExtraGroups``) as ``Group=`` and
##   as ``SupplementaryGroups=``, waived and unwaived; an existing account
##   (root, a uid, an account the profile creates, the account systemd
##   names after the unit when ``User=`` is empty), waived and unwaived;
##   and a privileged group the profile gives the dynamic account;
## - on the host (``effective_floor.accountProblems``, which the effective
##   check runs for floored units and for waived ``DynamicUser=yes`` units):
##   an account only the host has, and a privileged gid under another name.
##
## The controls: a clean ``DynamicUser=yes`` unit, floored and waived, is
## admitted, and so is one with an unprivileged group the profile creates;
## on the host, a name nobody has, and the dynamic user of a running unit
## (getent knows it through nss-systemd, at a uid systemd's own record gives
## that name), so a re-apply while the unit runs is not refused.
##
## The list is written out here rather than read from the source, so a
## group dropped from it turns its case red.
##
## Falsifying build: ``dynamic-user-waiver-covers-groups`` (a waiver covers
## these rules) turns the waived cases red:
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-waiver-covers-groups \
##     "a waived unit is still refused each privileged group" \
##     "account exceptions do not cover a privileged group" \
##     "an existing account is refused, waived or not"
##
## Falsifying build: ``dynamic-user-allocated-is-existing`` (the dynamic user
## systemd allocated counts as an existing account) turns the running unit's
## control red:
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-allocated-is-existing \
##     "the dynamic user of a running unit is not an existing account"

import std/[strutils, unittest]

import repro_infra/errors
import repro_addon/addon_apply
import repro_addon/effective_floor

const
  Prefix = "/repro/store/prefixes/svc/1.0"
  Exec = "ExecStart=" & Prefix & "/bin/svc\n"
  Waived = "  floorExceptions = [\"serviceFloor: a third-party unit\"]\n"
  AccountExceptions = "  floorExceptions = [\"User: spelled as it needs\", " &
    "\"DynamicUser: allocated\", \"SupplementaryGroups: its own groups\"]\n"
  DocumentedGroups = ["root", "0", "sudo", "wheel", "adm", "admin", "disk",
    "shadow", "kmem", "docker", "lxd", "incus", "incus-admin", "libvirt",
    "kvm", "systemd-journal", "systemd-network", "plugdev", "staff",
    "ssl-cert", "netdev", "lpadmin", "tty", "video", "render", "input",
    "audio", "dialout", "uucp", "lp", "cdrom", "floppy", "tape", "tss",
    "utmp", "mail", "crontab"]
    ## Every group a DynamicUser=yes unit may not hold (the module header).

proc unitStanza(name, service: string; extra = ""): string =
  "systemd.systemUnit {\n  name = \"" & name & "\"\n  content = \"[Unit]\n" &
    "Description=x\n\n[Service]\n" & service & "\n[Install]\n" &
    "WantedBy=multi-user.target\n\"\n" & extra & "}\n"

proc refused(text: string): string =
  ## The admission's refusal of ``text``, or "" when it is admitted.
  try:
    discard parseAddOnUserProfile(text)
  except ESystemProfileInvalid as e:
    return e.msg
  ""

proc dynUnit(service: string; extra = ""; name = "a.service"): string =
  unitStanza(name, "DynamicUser=yes\n" & service & Exec, extra)

suite "DynamicUser=yes and a privileged group, at admission":
  test "an unwaived DynamicUser unit is refused each privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g
        let why = refused(dynUnit(k & "=" & g & "\n"))
        check why.len > 0
        check g in why

  test "a waived unit is still refused each privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g & " under the whole-floor waiver"
        let why = refused(dynUnit(k & "=" & g & "\n", Waived))
        check why.len > 0
        check g in why

  test "account exceptions do not cover a privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g & " with the account exceptions"
        let why = refused(dynUnit(k & "=" & g & "\n", AccountExceptions))
        check why.len > 0
        check g in why

  test "the group systemd names like the account is judged too":
    # No Group=: systemd names the group like the user, and uses the static
    # group of that name.
    for extra in ["", Waived]:
      checkpoint "User=video" & (if extra.len > 0: ", waived" else: "")
      check "video" in refused(dynUnit("User=video\n", extra))
      checkpoint "a unit named disk.service" &
        (if extra.len > 0: ", waived" else: "")
      check "disk" in refused(dynUnit("", extra, name = "disk.service"))

  test "a privileged group the profile gives the dynamic account":
    let member = "passwd.group {\n  name = \"sudo\"\n  members = [\"dyn\"]\n}\n"
    for extra in ["", Waived]:
      checkpoint (if extra.len > 0: "waived" else: "unwaived")
      check "sudo" in refused(member & dynUnit("User=dyn\n", extra))

suite "DynamicUser=yes and an existing account, at admission":
  test "an existing account is refused, waived or not":
    let profileUser = "passwd.user {\n  name = \"app\"\n}\n"
    let sysusersUser = "linux.sysusersEntry {\n  name = \"app2\"\n}\n"
    for extra in ["", Waived, AccountExceptions]:
      let how = if extra == Waived: ", waived"
                elif extra == AccountExceptions: ", with the account exceptions"
                else: ""
      checkpoint "User=root" & how
      check "root" in refused(dynUnit("User=root\n", extra))
      checkpoint "User=1000" & how
      check "1000" in refused(dynUnit("User=1000\n", extra))
      checkpoint "a passwd.user of the profile" & how
      check "existing account app" in refused(profileUser &
        dynUnit("User=app\n", extra))
      checkpoint "a sysusers user of the profile" & how
      check "existing account app2" in refused(sysusersUser &
        dynUnit("User=app2\n", extra))
      checkpoint "no User=, a unit named like the profile's account" & how
      check "existing account app" in refused(profileUser &
        dynUnit("", extra, name = "app.service"))

  test "the floor's own DynamicUser=yes is judged as well":
    # No User= and no DynamicUser=: the floor renders DynamicUser=yes.
    check "video" in refused(unitStanza("a.service",
      "SupplementaryGroups=video\n" & Exec))
    check "existing account app" in refused("passwd.user {\n  name = " &
      "\"app\"\n}\n" & unitStanza("app.service", Exec))

suite "DynamicUser=yes, the controls":
  test "a clean DynamicUser unit is admitted, waived or not":
    for extra in ["", Waived, AccountExceptions]:
      checkpoint "DynamicUser=yes" & (if extra.len > 0: ", " & extra else: "")
      check refused(dynUnit("", extra)) == ""
      check refused(dynUnit("User=fresh\n", extra)) == ""
    check refused(unitStanza("a.service", Exec)) == ""
    # An unprivileged group the profile creates.
    check refused("passwd.group {\n  name = \"app-data\"\n}\n" &
      dynUnit("SupplementaryGroups=app-data\n")) == ""
    check refused("passwd.group {\n  name = \"app-data\"\n}\n" &
      dynUnit("Group=app-data\n", Waived)) == ""

  test "a static account outside DynamicUser is left to the floor":
    # The whole-floor waiver still lets a unit with a static account run
    # in a privileged group: only DynamicUser=yes is held to these rules.
    check refused("passwd.user {\n  name = \"app\"\n}\n" &
      unitStanza("a.service", "User=app\nSupplementaryGroups=video\n" & Exec,
                 Waived)) == ""

# The host's databases, as getent would answer them.
proc hostUid(n: string): int =
  case n
  of "root": 0
  of "www-data": 33
  of "app": 1000
  of "web": 61300     # web.service's dynamic user, while the unit runs
  of "squat": 61400   # a uid of systemd's range that its record does not name
  else: -1

proc hostGroups(n: string): seq[string] =
  case n
  of "root": @["root"]
  of "www-data": @["www-data"]
  of "app": @["app"]
  of "web": @["web"]
  of "squat": @["squat"]
  else: @["root"]   # as ``systemGroups``: an unknown account is refused

proc hostGid(g: string): int =
  case g
  of "root": 0
  of "disk": 6
  of "www-data": 33
  of "video", "vid": 44     # "vid": a second name for video's gid
  of "app", "app-data": 1000
  of "web": 61300
  of "squat": 61400
  else: -1

proc hostRecord(uid: int): string =
  ## systemd's record of the dynamic users it has allocated
  ## (``/run/systemd/dynamic-uid/<uid>``).
  if uid == 61300: "web" else: ""

proc onHost(user, group, supplementary: string;
            unit = "a.service"): seq[string] =
  accountProblems(user, group, supplementary, "yes", unit, hostUid,
                  hostGroups, hostGid, dynamicUserOf = hostRecord)

suite "DynamicUser=yes on the host (the effective half)":
  test "an account only the host has is refused":
    check onHost("www-data", "", "").join("\n").contains(
      "existing account www-data")
    check onHost("", "", "", unit = "www-data.service").join("\n").contains(
      "existing account www-data")
    check onHost("app", "", "").join("\n").contains("existing account app")
    # A uid of systemd's dynamic range is no dynamic user unless systemd's
    # own record gives it that name.
    check onHost("squat", "", "").join("\n").contains(
      "existing account squat")

  test "a privileged group by name or by its gid is refused":
    check onHost("", "video", "").join("\n").contains("privileged group video")
    check onHost("", "vid", "").join("\n").contains("privileged group vid")
    check onHost("", "", "input").join("\n").contains("privileged group input")
    check onHost("", "", "vid").join("\n").contains("privileged group vid")

  test "the control: a name nobody has, with an unprivileged group":
    check onHost("", "", "").len == 0
    check onHost("fresh", "", "").len == 0
    check onHost("fresh", "app-data", "app-data").len == 0

  test "the dynamic user of a running unit is not an existing account":
    # While web.service runs, getent knows its dynamic user through
    # nss-systemd, at the uid systemd's own record gives that name: the
    # switch that re-applies the profile meanwhile is not refused for it.
    check onHost("web", "", "").len == 0
    check onHost("", "", "", unit = "web.service").len == 0
    check onHost("web", "web", "").len == 0
