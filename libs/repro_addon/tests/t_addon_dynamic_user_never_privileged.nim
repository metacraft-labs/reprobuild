## ``DynamicUser=yes`` never combines with a privileged group, an existing
## account or a command as root, whatever the unit's floor, exceptions or
## waiver (SEC-645).
##
## ``DynamicUser=yes`` reads as a fresh, unprivileged account. systemd grants
## ``Group=`` and ``SupplementaryGroups=`` to that account as written, uses a
## static user or group of the configured name instead when one exists, and
## gives every unit that names the same dynamic user or group the same id
## (systemd.exec(5), ``DynamicUser=``); a command with the ``+``, ``!`` or
## ``!!`` prefix runs as root, and so does every command but ``ExecStart=``
## under ``PermissionsStartOnly=yes`` (systemd.service(5)). So a unit that
## combines it with any of these is refused:
##
## - when the add-on admits it (``parseAddOnUserProfile``), floored, with
##   exceptions, or with its whole floor waived (``serviceFloor: <why>``),
##   in every spelling systemd reads as true (``y`` and ``t`` included):
##   each group of the documented list (``service_floor``'s
##   ``PrivilegedGroups`` and ``DynamicUserExtraGroups``) as ``Group=`` and
##   as ``SupplementaryGroups=``, waived and unwaived; an existing account
##   (root, a uid, an account the profile creates, the account systemd
##   names after the unit when ``User=`` is empty), waived and unwaived; a
##   privileged group the profile gives the dynamic account; the dynamic
##   users of the add-on's own units, as the user or a group; a ``+``, ``!``
##   or ``!!`` command, or ``PermissionsStartOnly=`` turned on -- each
##   setting read as systemd reads it, so a later empty or invalid
##   ``DynamicUser=`` or ``PermissionsStartOnly=`` line, which systemd
##   ignores, leaves the earlier ``yes``; and the same in a drop-in onto a
##   unit the profile does not install (a package's);
## - on the host (``effective_floor.accountProblems``, which the effective
##   check runs for floored units, and ``dynamicUserUnitProblems``, its pass
##   over every other unit of the profile and every unit a drop-in of the
##   profile modifies): an account only the host has, a privileged gid
##   under another name, any group the host has that the add-on did not
##   create for the profile -- one the host already had, which the add-on
##   adopted, included, whether /etc/group listed it or only the host's
##   name service knew it (``addonCreatedGroups``, from the switch's own
##   getent answers: ``SwitchGroup``, ``nssGroupBefore``) --, the dynamic
##   user or group of a unit outside the profile, a command flag that runs
##   as root, and ``PermissionsStartOnly=`` turned on in the files systemd
##   loaded -- judged on what systemd loaded, whatever the profile spells;
## - and while the switch's check runs, a waived ``DynamicUser=yes`` unit
##   and its activators are held (``dynamicUserHeldUnits``).
##
## The controls: a clean ``DynamicUser=yes`` unit, floored and waived, is
## admitted, and so is one with an unprivileged group the profile declares
## (the host's databases decide at the switch), a command with the ``-``,
## ``:`` or ``@`` prefix, or ``PermissionsStartOnly=`` turned off; a false
## spelling of ``DynamicUser=`` leaves a waived unit to its waiver; on the
## host, a name nobody has, a group the add-on created for the profile, and
## the dynamic user and group the profile's own units hold while one of
## them runs -- the unit's own, a running instance's of the same template,
## or another unit's of the profile that names the same ``User=`` (getent
## knows them through nss-systemd, at the ids ``systemctl show`` prints for
## that unit and systemd's own record names so: ``profileDynamicIds``) --,
## so a re-apply while they run is not refused.
##
## The list is written out here rather than read from the source, so a
## group dropped from it turns its case red.
##
## Falsifying builds, each turning the named cases red:
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-waiver-covers-groups \
##     "a waived unit is still refused each privileged group" \
##     "account exceptions do not cover a privileged group" \
##     "an existing account is refused, waived or not" \
##     "the pass judges what systemd loaded, not what the profile spells"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-allocated-is-existing \
##     "the dynamic user of a running unit is not an existing account"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-short-booleans \
##     "DynamicUser=y and =t are judged, waived or not" \
##     "the pass judges what systemd loaded, not what the profile spells"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-existing-groups-admitted \
##     "an existing group off the list is refused unless the add-on created it" \
##     "the pass refuses an existing group the add-on did not create"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-adopted-groups-admitted \
##     "a group the host already had is adopted, not created" \
##     "the pass refuses an existing group the add-on did not create"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-held-by-any-unit \
##     "another unit's dynamic user or group is an existing one" \
##     "the add-on's own dynamic users are refused at admission" \
##     "the add-on's own dynamic users are refused on the host"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-held-by-own-unit-only \
##     "a dynamic user the profile's units share is not an existing account" \
##     "the pass admits the dynamic ids the profile's units share"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-root-commands \
##     "a waived DynamicUser unit may not run a command as root" \
##     "the pass refuses a command flag that runs as root"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-permissions-start-only \
##     "PermissionsStartOnly= turned on is refused, waived or not" \
##     "the pass refuses PermissionsStartOnly= in the files systemd loaded"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-ignored-booleans-count \
##     "a later empty or invalid DynamicUser= leaves it on" \
##     "a later empty or invalid PermissionsStartOnly= leaves it on" \
##     "the pass keeps PermissionsStartOnly= on past an empty or invalid line"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-created-from-etc-group \
##     "a group only the name service had is not created" \
##     "the pass refuses a group only the host's name service had"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-drop-ins-unjudged \
##     "a drop-in onto a package's unit is judged when it turns DynamicUser on" \
##     "the pass judges a unit a drop-in of the profile modifies"
##
##   scripts/run_addon_unit_mutation.sh t_addon_dynamic_user_never_privileged \
##     dynamic-user-units-unheld \
##     "waived DynamicUser units and their activators are held"
##
## Mocks: the host's account databases and ``systemctl show`` are written
## out here (``hostUid`` ... ``hostRecord``, ``showOf``), because what getent
## and systemd answer is the input under test.

import std/[os, sets, strutils, tables, tempfiles, unittest]

import repro_infra/errors
import repro_infra/profile
import repro_addon/addon_apply
import repro_addon/collision
import repro_addon/effective_floor
import repro_addon/ledger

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
  AddonNames = ["repro-addon-evidence", "repro-agent-fetch"]
    ## The dynamic users of the add-on's own units.

proc unitStanza(name, service: string; extra = ""): string =
  "systemd.systemUnit {\n  name = \"" & name & "\"\n  content = \"[Unit]\n" &
    "Description=x\n\n[Service]\n" & service & "\n[Install]\n" &
    "WantedBy=multi-user.target\n\"\n" & extra & "}\n"

proc dropInStanza(unit, content: string; name = "x"): string =
  "systemd.systemDropIn {\n  unit = \"" & unit & "\"\n  name = \"" & name &
    "\"\n  content = \"" & content & "\"\n}\n"

proc refused(text: string): string =
  ## The admission's refusal of ``text``, or "" when it is admitted.
  try:
    discard parseAddOnUserProfile(text)
  except ESystemProfileInvalid as e:
    return e.msg
  ""

proc dynUnit(service: string; extra = ""; name = "a.service"): string =
  unitStanza(name, "DynamicUser=yes\n" & service & Exec, extra)

proc refusesGroup(why, g: string): bool =
  ## ``why`` refuses the group ``g`` as such: as a privileged group by name,
  ## as a group by number (``0``), or, for ``Group=root`` under the floor,
  ## by the floor's own root rule.
  ("privileged group " & g) in why or
    (g == "0" and "a group by number" in why) or
    (g in ["root", "0"] and "runs the service as root" in why)

suite "DynamicUser=yes and a privileged group, at admission":
  test "an unwaived DynamicUser unit is refused each privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g
        let why = refused(dynUnit(k & "=" & g & "\n"))
        check refusesGroup(why, g)

  test "a waived unit is still refused each privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g & " under the whole-floor waiver"
        let why = refused(dynUnit(k & "=" & g & "\n", Waived))
        check ("privileged group " & g) in why or
          (g == "0" and "a group by number" in why)

  test "account exceptions do not cover a privileged group":
    for g in DocumentedGroups:
      for k in ["Group", "SupplementaryGroups"]:
        checkpoint k & "=" & g & " with the account exceptions"
        let why = refused(dynUnit(k & "=" & g & "\n", AccountExceptions))
        check refusesGroup(why, g)

  test "the group systemd names like the account is judged too":
    # No Group=: systemd names the group like the user, and uses the static
    # group of that name.
    for extra in ["", Waived]:
      checkpoint "User=video" & (if extra.len > 0: ", waived" else: "")
      check "privileged group video" in refused(dynUnit("User=video\n", extra))
      checkpoint "a unit named disk.service" &
        (if extra.len > 0: ", waived" else: "")
      check "privileged group disk" in refused(dynUnit("", extra,
                                                       name = "disk.service"))

  test "a privileged group the profile gives the dynamic account":
    let member = "passwd.group {\n  name = \"sudo\"\n  members = [\"dyn\"]\n}\n"
    for extra in ["", Waived]:
      checkpoint (if extra.len > 0: "waived" else: "unwaived")
      check "privileged group sudo" in refused(member &
        dynUnit("User=dyn\n", extra))

suite "DynamicUser= in every spelling systemd reads as true":
  test "DynamicUser=y and =t are judged, waived or not":
    # systemd's parse_boolean() reads 1, yes, y, true, t and on, in any
    # case, as true: each turns the rules on.
    let profileUser = "passwd.user {\n  name = \"app\"\n}\n"
    for spelling in ["y", "t", "Y", "T", "1", "on", "TRUE", "Yes"]:
      for extra in [Waived, AccountExceptions]:
        let how = if extra == Waived: ", waived" else: ", with exceptions"
        checkpoint "DynamicUser=" & spelling & " Group=disk" & how
        check "privileged group disk" in refused(unitStanza("a.service",
          "DynamicUser=" & spelling & "\nGroup=disk\n" & Exec, extra))
        checkpoint "DynamicUser=" & spelling & " User=app" & how
        check "existing account app" in refused(profileUser &
          unitStanza("a.service", "DynamicUser=" & spelling & "\nUser=app\n" &
                     Exec, extra))

  test "a false spelling leaves a waived unit to its waiver":
    for spelling in ["n", "f", "no", "false", "0", "off"]:
      checkpoint "DynamicUser=" & spelling
      check refused(unitStanza("a.service", "DynamicUser=" & spelling &
        "\nGroup=disk\n" & Exec, Waived)) == ""

  test "a later empty or invalid DynamicUser= leaves it on":
    # systemd ignores a DynamicUser= that is no boolean, an empty one
    # included ("Failed to parse boolean value, ignoring"), and keeps the
    # earlier yes: in the same file, or in a drop-in onto the unit.
    for later in ["", "bogus", "yess", "2"]:
      checkpoint "DynamicUser=yes, then DynamicUser=" & later
      check "privileged group disk" in refused(unitStanza("a.service",
        "DynamicUser=yes\nDynamicUser=" & later & "\nGroup=disk\n" & Exec,
        Waived))
      check "privileged group disk" in refused(unitStanza("a.service",
        "DynamicUser=yes\nGroup=disk\n" & Exec, Waived) &
        dropInStanza("a.service", "[Service]\nDynamicUser=" & later & "\n"))
    # A valid no after it turns it off: the waiver decides.
    check refused(unitStanza("a.service",
      "DynamicUser=yes\nGroup=disk\n" & Exec, Waived) &
      dropInStanza("a.service", "[Service]\nDynamicUser=no\n")) == ""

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
    # Under the floor, root is the floor's own rule; waived, it is an
    # existing account like any other.
    check "existing account root" in refused(dynUnit("User=root\n", Waived))
    check "runs the service as root" in refused(dynUnit("User=root\n",
                                                        AccountExceptions))
    for extra in [Waived, AccountExceptions]:
      checkpoint "User=1000, judged as an existing account"
      check "existing account 1000" in refused(dynUnit("User=1000\n", extra))

  test "the floor's own DynamicUser=yes is judged as well":
    # No User= and no DynamicUser=: the floor renders DynamicUser=yes.
    check "privileged group video" in refused(unitStanza("a.service",
      "SupplementaryGroups=video\n" & Exec))
    check "existing account app" in refused("passwd.user {\n  name = " &
      "\"app\"\n}\n" & unitStanza("app.service", Exec))

suite "DynamicUser=yes and the add-on's own dynamic users":
  test "the add-on's own dynamic users are refused at admission":
    for n in AddonNames:
      for extra in ["", Waived, AccountExceptions]:
        checkpoint n & (if extra.len > 0: ", " & extra else: "")
        check ("takes " & n & ", the dynamic user of another unit") in
          refused(dynUnit("User=" & n & "\n", extra))
        check ("holds " & n & ", the dynamic group of another unit") in
          refused(dynUnit("Group=" & n & "\n", extra))
        check ("holds " & n & ", the dynamic group of another unit") in
          refused(dynUnit("SupplementaryGroups=" & n & "\n", extra))
        # No User=: systemd names the account after the unit, so a unit
        # named like the add-on's (a template, so any instance) takes it.
        check ("takes " & n & ", the dynamic user of another unit") in
          refused(dynUnit("", extra, name = n & "@.service"))
      checkpoint "an account or group of the profile named " & n
      for stanza in ["passwd.user {\n  name = \"" & n & "\"\n}\n",
                     "passwd.group {\n  name = \"" & n & "\"\n}\n",
                     "linux.sysusersEntry {\n  name = \"" & n & "\"\n}\n"]:
        check (n & " is the dynamic user of one of the add-on's own units") in
          refused(stanza & dynUnit(""))

suite "DynamicUser=yes and a command as root, at admission":
  test "a waived DynamicUser unit may not run a command as root":
    for prefix in ["+", "!", "!!", "-+", "@!", ":!!"]:
      for key in ["ExecStartPre", "ExecStart", "ExecStopPost"]:
        checkpoint key & "=" & prefix & " under the whole-floor waiver"
        let line = key & "=" & prefix & Prefix & "/bin/setup" &
          (if prefix.contains('@'): " setup" else: "") & "\n"
        let why = refused(dynUnit(line, Waived))
        check "prefixes run a command as root" in why
        check (key & "=" & prefix) in why
        checkpoint key & "=" & prefix & ", floored"
        check refused(dynUnit(line)).len > 0
        check refused(dynUnit(line, AccountExceptions)).len > 0

  test "the other prefixes, and a reset of a root command, are admitted":
    for prefix in ["-", ":", "@"]:
      checkpoint "ExecStartPre=" & prefix
      check refused(dynUnit("ExecStartPre=" & prefix & Prefix & "/bin/setup" &
        (if prefix == "@": " setup" else: "") & "\n", Waived)) == ""
    # A drop-in that resets the root command away leaves none.
    check refused(dynUnit("ExecStartPre=+" & Prefix & "/bin/setup\n", Waived) &
      dropInStanza("a.service", "[Service]\nExecStartPre=\nExecStartPre=" &
                   Prefix & "/bin/setup\n")) == ""
    # A drop-in onto the waived unit that adds one is the unit's.
    check "prefixes run a command as root" in refused(dynUnit("", Waived) &
      dropInStanza("a.service", "[Service]\nExecStartPre=!" & Prefix &
                   "/bin/setup\n"))

suite "DynamicUser=yes and PermissionsStartOnly=, at admission":
  test "PermissionsStartOnly= turned on is refused, waived or not":
    # systemd runs every command but ExecStart= without the user change,
    # as root, and reads every spelling of true as true.
    for spelling in ["yes", "y", "T", "1", "on", "True"]:
      checkpoint "PermissionsStartOnly=" & spelling & ", waived"
      let why = refused(dynUnit("PermissionsStartOnly=" & spelling & "\n",
                                Waived))
      check ("PermissionsStartOnly=" & spelling) in why
      check "as root, not as the dynamic account" in why
      checkpoint "PermissionsStartOnly=" & spelling & ", floored"
      check refused(dynUnit("PermissionsStartOnly=" & spelling & "\n")).len > 0
      check refused(dynUnit("PermissionsStartOnly=" & spelling & "\n",
                            AccountExceptions)).len > 0
    # A drop-in onto the waived unit that turns it on is the unit's.
    check "PermissionsStartOnly=yes" in refused(dynUnit("", Waived) &
      dropInStanza("a.service", "[Service]\nPermissionsStartOnly=yes\n"))
    # And so is one onto a package's unit that turns DynamicUser on.
    let viaDropIn = refused(dynUnit("") & dropInStanza("pkg.service",
      "[Service]\nDynamicUser=yes\nPermissionsStartOnly=yes\n"))
    check "PermissionsStartOnly=yes" in viaDropIn
    check "a drop-in onto pkg.service" in viaDropIn

  test "PermissionsStartOnly= turned off, or off again, is admitted":
    for spelling in ["no", "n", "false", "0", "off"]:
      checkpoint "PermissionsStartOnly=" & spelling
      check refused(dynUnit("PermissionsStartOnly=" & spelling & "\n",
                            Waived)) == ""
    # The last assignment wins: a drop-in that turns it off again.
    check refused(dynUnit("PermissionsStartOnly=yes\n", Waived) &
      dropInStanza("a.service", "[Service]\nPermissionsStartOnly=no\n")) == ""
    # Without DynamicUser=yes, a waived unit is left to its waiver.
    check refused("passwd.user {\n  name = \"app\"\n}\n" &
      unitStanza("a.service", "User=app\nPermissionsStartOnly=yes\n" & Exec,
                 Waived)) == ""

  test "a later empty or invalid PermissionsStartOnly= leaves it on":
    # systemd ignores a PermissionsStartOnly= that is no boolean, an empty
    # one included, and keeps the earlier yes.
    for later in ["", "bogus", "yess", "2"]:
      checkpoint "PermissionsStartOnly=yes, then PermissionsStartOnly=" & later
      check "PermissionsStartOnly=yes" in refused(dynUnit(
        "PermissionsStartOnly=yes\nPermissionsStartOnly=" & later & "\n",
        Waived))
      check "PermissionsStartOnly=yes" in refused(dynUnit(
        "PermissionsStartOnly=yes\n", Waived) & dropInStanza("a.service",
        "[Service]\nPermissionsStartOnly=" & later & "\n"))

suite "DynamicUser=yes in a drop-in onto a unit the profile does not install":
  test "a drop-in onto a package's unit is judged when it turns DynamicUser on":
    let base = dynUnit("")
    for (content, want) in [
        ("[Service]\nDynamicUser=yes\nSupplementaryGroups=disk\n",
         "privileged group disk"),
        ("[Service]\nDynamicUser=y\nUser=root\n", "existing account root"),
        ("[Service]\nDynamicUser=on\nGroup=repro-agent-fetch\n",
         "holds repro-agent-fetch, the dynamic group of another unit"),
        ("[Service]\nDynamicUser=t\nExecStartPre=+/usr/bin/true\n",
         "prefixes run a command as root")]:
      checkpoint content
      let viaDropIn = refused(base & dropInStanza("pkg.service", content))
      check want in viaDropIn
      check "a drop-in onto pkg.service" in viaDropIn
      let viaCollision = refused(base & "systemd.systemUnit {\n  name = " &
        "\"pkg.service\"\n  content = \"" & content & "\"\n  collision = " &
        "\"dropIn\"\n}\n")
      check want in viaCollision
    # The package's own file is the host's: judged at the switch, with it.
    check refused(base & dropInStanza("pkg.service",
      "[Service]\nSupplementaryGroups=disk\n")) == ""
    check refused(base & dropInStanza("pkg.service",
      "[Service]\nDynamicUser=yes\n")) == ""

suite "DynamicUser=yes, the controls":
  test "a clean DynamicUser unit is admitted, waived or not":
    for extra in ["", Waived, AccountExceptions]:
      checkpoint "DynamicUser=yes" & (if extra.len > 0: ", " & extra else: "")
      check refused(dynUnit("", extra)) == ""
      check refused(dynUnit("User=fresh\n", extra)) == ""
    check refused(unitStanza("a.service", Exec)) == ""
    # An unprivileged group the profile declares: the host's databases
    # decide at the switch whether the add-on created it.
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
  of "repro-agent-fetch": 61500   # the add-on's fetch unit, while it runs
  of "t": 61600       # t@.service's instances' dynamic user, while one runs
  of "shared": 61700  # the dynamic user of the units naming User=shared
  of "foreign": 61800 # x.service's, a unit outside the profile, while it runs
  else: -1

proc hostGroups(n: string): seq[string] =
  case n
  of "root": @["root"]
  of "www-data": @["www-data"]
  of "app": @["app"]
  of "web": @["web"]
  of "squat": @["squat"]
  of "repro-agent-fetch": @["repro-agent-fetch"]
  of "t", "shared", "foreign": @[n]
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
  of "repro-agent-fetch": 61500
  of "t": 61600
  of "shared": 61700
  of "foreign": 61800
  else: -1

proc hostRecord(uid: int): string =
  ## systemd's record of the dynamic users it has allocated
  ## (``/run/systemd/dynamic-uid/<uid>``).
  case uid
  of 61300: "web"
  of 61500: "repro-agent-fetch"
  of 61600: "t"
  of 61700: "shared"
  of 61800: "foreign"
  else: ""

proc onHost(user, group, supplementary: string; unit = "a.service";
            ownUid = -1; ownGid = -1; createdGroups: seq[string] = @[];
            heldUids: seq[int] = @[]; heldGids: seq[int] = @[]):
            seq[string] =
  ## ``accountProblems`` for a DynamicUser=yes unit over the host above,
  ## with the names the add-on's checks reserve (``reservedDynamicUsers``);
  ## ``ownUid`` and ``ownGid``: the ids ``systemctl show`` prints for the
  ## unit (-1: not running); ``createdGroups``: the groups the add-on
  ## created for the profile; ``heldUids``, ``heldGids``: the ids the
  ## profile's other units hold (``profileDynamicIds``).
  accountProblems(user, group, supplementary, "yes", unit, hostUid,
                  hostGroups, hostGid, dynamicUserOf = hostRecord,
                  ownUid = ownUid, ownGid = ownGid,
                  createdGroups = createdGroups,
                  reservedNames = reservedDynamicUsers(),
                  heldUids = heldUids, heldGids = heldGids)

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

  test "an existing group off the list is refused unless the add-on created it":
    # Not on the documented list, but the host has it: www-data (a web
    # server's files), or app-data, which the add-on did not create.
    check onHost("", "www-data", "").join("\n").contains(
      "existing group www-data (gid 33)")
    check onHost("", "", "www-data").join("\n").contains(
      "existing group www-data (gid 33)")
    check onHost("", "app-data", "").join("\n").contains(
      "existing group app-data (gid 1000)")
    # No Group=: the group named like the account, which the host has.
    check onHost("", "", "", unit = "app-data.service").join("\n").contains(
      "existing group app-data (gid 1000)")
    # A group the add-on created for the profile, and a name the host does
    # not have.
    check onHost("", "app-data", "app-data",
                 createdGroups = @["app-data"]).len == 0
    check onHost("", "fresh-group", "").len == 0
    # A group the add-on created is still refused when the list names it.
    check onHost("", "video", "", createdGroups = @["video"]).join(
      "\n").contains("privileged group video")

  test "another unit's dynamic user or group is an existing one":
    # web.service runs and holds the dynamic user web (61300): a.service,
    # not running or running as another uid, would share it.
    check onHost("web", "", "").join("\n").contains("existing account web")
    check onHost("web", "", "", ownUid = 61400, ownGid = 61400).join(
      "\n").contains("existing account web")
    check onHost("fresh", "web", "").join("\n").contains(
      "existing group web (gid 61300)")
    check onHost("fresh", "", "web").join("\n").contains(
      "existing group web (gid 61300)")

  test "the control: a name nobody has, with a group the add-on created":
    check onHost("", "", "").len == 0
    check onHost("fresh", "", "").len == 0
    check onHost("fresh", "app-data", "app-data",
                 createdGroups = @["app-data"]).len == 0

  test "the dynamic user of a running unit is not an existing account":
    # While web.service runs, getent knows its dynamic user and group
    # through nss-systemd, at the ids systemctl show prints for the unit
    # and systemd's own record names so: the switch that re-applies the
    # profile meanwhile is not refused for them.
    check onHost("", "", "", unit = "web.service", ownUid = 61300,
                 ownGid = 61300).len == 0
    check onHost("web", "", "", unit = "b.service", ownUid = 61300,
                 ownGid = 61300).len == 0
    check onHost("web", "web", "", unit = "b.service", ownUid = 61300,
                 ownGid = 61300).len == 0

  test "a dynamic user the profile's units share is not an existing account":
    # t@.service's instances share the dynamic user t, named after the
    # template's prefix: while t@1.service runs (61600), the template is
    # judged through its observation instance, which does not run.
    let observed = templateObservationName("t@.service")
    check onHost("", "", "", unit = observed, heldUids = @[61600],
                 heldGids = @[61600]).len == 0
    check onHost("t", "", "", unit = observed, heldUids = @[61600],
                 heldGids = @[61600]).len == 0
    # a.service and b.service both name User=shared: while a.service runs
    # (61700), b.service, stopped, would share its ids.
    check onHost("shared", "", "", unit = "b.service", heldUids = @[61700],
                 heldGids = @[61700]).len == 0
    check onHost("fresh", "shared", "shared", unit = "b.service",
                 heldUids = @[61700], heldGids = @[61700]).len == 0
    # Without a unit of the profile holding them, they are another's.
    check onHost("", "", "", unit = observed).join("\n").contains(
      "existing account t")
    check onHost("shared", "", "", unit = "b.service").join("\n").contains(
      "existing account shared")
    # A held id that systemd's record does not give that name is no
    # dynamic user of the profile's (61400: squat's, which no record names;
    # 61300: web's, not shared's).
    check onHost("squat", "", "", heldUids = @[61400]).join("\n").contains(
      "existing account squat")
    check onHost("shared", "", "", unit = "b.service", heldUids = @[61300],
                 heldGids = @[61300]).join("\n").contains(
      "existing account shared")

suite "the groups the add-on created for the profile (addonCreatedGroups)":
  test "a group the host already had is adopted, not created":
    let resources = parseAddOnUserProfile(
      "passwd.group {\n  name = \"www-data\"\n}\n" &
      "passwd.group {\n  name = \"app-data\"\n}\n" &
      "linux.sysusersEntry {\n  kind = \"group\"\n  name = \"sys-data\"\n}\n" &
      "passwd.group {\n  name = \"old-data\"\n}\n" & dynUnit("")).resources
    # This switch: the host had www-data, which the add-on adopts; it had
    # neither app-data nor sys-data, which the switch creates. old-data has
    # no record at all.
    let before = @[
      SwitchGroup(name: "www-data", etcGroupBefore: "33:"),
      SwitchGroup(name: "app-data", nssAbsent: true),
      SwitchGroup(name: "sys-data", nssAbsent: true)]
    check addonCreatedGroups(resources, before, []) ==
      @["app-data", "sys-data"]
    # A later switch: every group exists now, and the ledger tells them
    # apart -- www-data adopted (it replaced the host's), app-data created
    # by its passwd.group (it replaced nothing), sys-data by the sysusers
    # fragment (a resource-less entry), old-data adopted.
    let now = @[
      SwitchGroup(name: "www-data", etcGroupBefore: "33:"),
      SwitchGroup(name: "app-data", etcGroupBefore: "1000:"),
      SwitchGroup(name: "sys-data", etcGroupBefore: "990:"),
      SwitchGroup(name: "old-data", etcGroupBefore: "1001:")]
    let ledger = @[
      LedgerEntry(class: lcAccount, path: "group:www-data", value: "33:",
                  resource: "passwd.group.www-data", replaced: "33:"),
      LedgerEntry(class: lcAccount, path: "group:app-data", value: "1000:",
                  resource: "passwd.group.app-data", replaced: ""),
      LedgerEntry(class: lcAccount, path: "group:sys-data", value: "990:"),
      LedgerEntry(class: lcAccount, path: "group:old-data", value: "1001:",
                  resource: "passwd.group.old-data", replaced: "1001:"),
      # Another kind's entry of that name is not the group's.
      LedgerEntry(class: lcEtcFile, path: "group:www-data")]
    check addonCreatedGroups(resources, now, ledger) ==
      @["app-data", "sys-data"]
    # Without the ledger, a group that exists now is no group the add-on
    # created.
    check addonCreatedGroups(resources, now, []).len == 0

  test "a group only the name service had is not created":
    # getent knows ldap-data (from LDAP, sssd or nss-systemd) while
    # /etc/group has no line for it: a passwd.group's decision adopts it,
    # and systemd-sysusers leaves it alone -- the switch creates nothing.
    let resources = parseAddOnUserProfile(
      "passwd.group {\n  name = \"ldap-data\"\n}\n" &
      "linux.sysusersEntry {\n  kind = \"group\"\n  name = \"sss-data\"\n}\n" &
      "passwd.group {\n  name = \"new-data\"\n}\n" & dynUnit("")).resources
    let nssOnly = @[
      SwitchGroup(name: "ldap-data", nssAbsent: false, etcGroupBefore: ""),
      SwitchGroup(name: "sss-data", nssAbsent: false, etcGroupBefore: ""),
      SwitchGroup(name: "new-data", nssAbsent: true, etcGroupBefore: "")]
    check addonCreatedGroups(resources, nssOnly, []) == @["new-data"]
    # Declared twice, it is created only when both found it absent.
    let twice = parseAddOnUserProfile(
      "passwd.group {\n  name = \"new-data\"\n}\n" &
      "linux.sysusersEntry {\n  kind = \"group\"\n  name = \"new-data\"\n}\n" &
      dynUnit("")).resources
    check addonCreatedGroups(twice, @[
      SwitchGroup(name: "new-data", nssAbsent: true),
      SwitchGroup(name: "new-data", nssAbsent: false)], []).len == 0
    check addonCreatedGroups(twice, @[
      SwitchGroup(name: "new-data", nssAbsent: true),
      SwitchGroup(name: "new-data", nssAbsent: true)], []) == @["new-data"]
    # The name service's answer before the switch: a lookup that cannot
    # answer is no "absent".
    check nssGroupBefore("ldap-data", proc (g: string): int = 5000) ==
      "present"
    check nssGroupBefore("new-data", proc (g: string): int = -1) == "absent"
    check nssGroupBefore("sss-data", proc (g: string): int =
      raise newException(AccountLookupFailed, "getent: backend down")) == ""

# ``systemctl show --all``, as the pass reads it: only the lines it judges.
proc showOf(dynamic = "yes"; user = ""; group = ""; supplementary = "";
            uid = "[not set]"; gid = "[not set]"; preFlags = "";
            fragment = ""; dropIns: seq[string] = @[]): string =
  result = "Type=simple\nFragmentPath=" & fragment & "\nDropInPaths=" &
    dropIns.join(" ") & "\nUser=" & user & "\nGroup=" & group &
    "\nDynamicUser=" & dynamic & "\nSupplementaryGroups=" & supplementary &
    "\nUID=" & uid & "\nGID=" & gid & "\n" &
    "ExecStart={ path=" & Prefix & "/bin/svc ; argv[]=" & Prefix &
    "/bin/svc ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; " &
    "pid=0 ; code=(null) ; status=0/0 }\n" &
    "ExecStartEx={ path=" & Prefix & "/bin/svc ; argv[]=" & Prefix &
    "/bin/svc ; flags= ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; " &
    "code=(null) ; status=0/0 }\n"
  if preFlags.len > 0:
    result.add("ExecStartPreEx={ path=/usr/bin/setup ; argv[]=/usr/bin/" &
      "setup ; flags=" & preFlags & " ; start_time=[n/a] ; stop_time=[n/a] " &
      "; pid=0 ; code=(null) ; status=0/0 }\n")

var shown: seq[string]
var shows: Table[string, string]

proc stubShow(unit: string): string =
  shown.add(unit)
  if unit == "boom.service":
    raise newException(OSError, "systemctl show boom.service: no reply")
  shows.getOrDefault(unit, showOf(dynamic = "no"))

var running: Table[string, seq[string]]
  ## The instances of each template that hold their ids (``systemctl
  ## list-units``).

proc stubIds(unit: string): string =
  ## ``systemctl show -p UID -p GID``, from ``shows``; not recorded in
  ## ``shown``, which is the pass's own.
  if unit == "boom.service":
    raise newException(OSError, "systemctl show boom.service: no reply")
  shows.getOrDefault(unit, showOf(dynamic = "no"))

proc pass(profile: string; floored: openArray[string] = [];
          created: seq[string] = @[]): seq[string] =
  ## The switch's DynamicUser=yes pass over ``profile`` (the add-on's
  ## defaults applied; not refused at admission), with ``floored`` as the
  ## units the floor judges, ``shows`` as what systemd reports, ``running``
  ## as the instances that hold their ids, and ``created`` as the groups the
  ## add-on created for the profile; the ids the profile's units hold come
  ## from ``profileDynamicIds``, as the switch reads them.
  shown.setLen(0)
  var judged = initHashSet[string]()
  for f in floored: judged.incl(f)
  let resources = parseSystemProfile(profile, addOnDefaults = true).resources
  let held = profileDynamicIds(resources, stubIds,
    proc (tmpl: string): seq[string] = running.getOrDefault(tmpl))
  dynamicUserUnitProblems(resources, judged, stubShow, hostUid, hostGroups,
    hostGid, proc (uid: int): string = "", hostRecord, created, held.uids,
    held.gids)

proc lineFor(lines: seq[string]; unit: string): string =
  for l in lines:
    if l.startsWith(unit & ": "): result.add(l & "\n")

suite "the switch's DynamicUser=yes pass (dynamicUserUnitProblems)":
  test "the pass judges what systemd loaded, not what the profile spells":
    # w.service's profile has no DynamicUser= at all and y.service spells
    # it y; systemd runs both with DynamicUser=yes (a host drop-in turned
    # w's on).
    shows = {"w.service": showOf(group = "disk"),
             "y.service": showOf(supplementary = "video")}.toTable
    let got = pass(unitStanza("w.service", Exec, Waived) &
                   unitStanza("y.service", "DynamicUser=y\n" & Exec, Waived))
    check "privileged group disk" in lineFor(got, "w.service")
    check "[rule:account key:User,Group,DynamicUser,SupplementaryGroups]" in
      lineFor(got, "w.service")
    check "privileged group video" in lineFor(got, "y.service")

  test "the pass refuses an existing group the add-on did not create":
    shows = {"w.service": showOf(supplementary = "www-data"),
             "p.service": showOf(group = "app-data")}.toTable
    let profile = unitStanza("w.service", Exec, Waived) &
      unitStanza("p.service", Exec, Waived)
    let got = pass(profile)
    check "existing group www-data (gid 33)" in lineFor(got, "w.service")
    check "existing group app-data (gid 1000)" in lineFor(got, "p.service")
    # The profile declares both groups, which the host already had: the
    # add-on adopted them, so they are still existing groups.
    let declared = "passwd.group {\n  name = \"www-data\"\n}\n" &
      "passwd.group {\n  name = \"app-data\"\n}\n" & profile
    let resources = parseSystemProfile(declared, addOnDefaults = true).resources
    let hadBoth = @[SwitchGroup(name: "www-data", etcGroupBefore: "33:"),
                    SwitchGroup(name: "app-data", etcGroupBefore: "1000:")]
    let adopted = pass(declared,
                       created = addonCreatedGroups(resources, hadBoth, []))
    check "existing group www-data (gid 33)" in lineFor(adopted, "w.service")
    check "existing group app-data (gid 1000)" in lineFor(adopted, "p.service")
    # The host had no app-data before the switch, which creates it:
    # p.service may hold it.
    let hadOne = @[SwitchGroup(name: "www-data", etcGroupBefore: "33:"),
                   SwitchGroup(name: "app-data", nssAbsent: true)]
    let mine = pass(declared,
                    created = addonCreatedGroups(resources, hadOne, []))
    check lineFor(mine, "p.service") == ""
    check "existing group www-data" in lineFor(mine, "w.service")

  test "the pass refuses a group only the host's name service had":
    # getent knows app-data (gid 1000; through LDAP, sssd or nss-systemd)
    # and /etc/group has no line for it. The profile declares it, as a
    # passwd.group (the add-on adopts it) or a sysusers group
    # (systemd-sysusers leaves it alone): p.service may not hold it.
    shows = {"p.service": showOf(group = "app-data")}.toTable
    for decl in ["passwd.group {\n  name = \"app-data\"\n}\n",
        "linux.sysusersEntry {\n  kind = \"group\"\n  name = \"app-data\"\n}\n"]:
      checkpoint decl
      let profile = decl & unitStanza("p.service", Exec, Waived)
      let resources = parseSystemProfile(profile, addOnDefaults = true).resources
      let known = @[SwitchGroup(name: "app-data", nssAbsent: false,
                                etcGroupBefore: "")]
      check "existing group app-data (gid 1000)" in lineFor(pass(profile,
        created = addonCreatedGroups(resources, known, [])), "p.service")
      # The control: the name service had none either, so the switch
      # created it.
      let absent = @[SwitchGroup(name: "app-data", nssAbsent: true,
                                 etcGroupBefore: "")]
      check lineFor(pass(profile,
        created = addonCreatedGroups(resources, absent, [])), "p.service") == ""

  test "the add-on's own dynamic users are refused on the host":
    # Units of the profile that systemd runs as the fetch unit's dynamic
    # user (sharing its ids while it runs: what systemd does when two units
    # name the same one), or with the add-on's dynamic users as groups. The
    # pass reserves those names itself (``reservedDynamicUsers``).
    shows = {"w.service": showOf(user = "repro-agent-fetch", uid = "61500",
                                 gid = "61500"),
             "v.service": showOf(group = "repro-addon-evidence"),
             "u.service": showOf(supplementary = "repro-agent-fetch")}.toTable
    let got = pass(unitStanza("w.service", Exec, Waived) &
      unitStanza("v.service", Exec, Waived) &
      unitStanza("u.service", Exec, Waived))
    check "takes repro-agent-fetch, the dynamic user of another unit" in
      lineFor(got, "w.service")
    check "holds repro-addon-evidence, the dynamic group of another unit" in
      lineFor(got, "v.service")
    check "holds repro-agent-fetch, the dynamic group of another unit" in
      lineFor(got, "u.service")
    # The account rule the effective check runs for the floored units, with
    # the same names.
    for n in AddonNames:
      checkpoint n
      check onHost(n, "", "").join("\n").contains(
        "takes " & n & ", the dynamic user of another unit")
      check onHost("fresh", n, "").join("\n").contains(
        "holds " & n & ", the dynamic group of another unit")
    check onHost("repro-agent-fetch", "", "", ownUid = 61500,
                 ownGid = 61500).join("\n").contains("takes repro-agent-fetch")

  test "the pass admits the dynamic ids the profile's units share":
    # t@1.service, an instance of the profile's template, runs as t
    # (61600): the template, judged through its observation instance, is
    # not refused. a.service runs as shared (61700): b.service, stopped,
    # names the same User=. x.service, outside the profile, runs as
    # foreign (61800): c.service, which names it, would share its ids.
    let observed = templateObservationName("t@.service")
    shows = {observed: showOf(user = "t"),
             "t@1.service": showOf(user = "t", uid = "61600", gid = "61600"),
             "a.service": showOf(user = "shared", uid = "61700",
                                 gid = "61700"),
             "b.service": showOf(user = "shared"),
             "c.service": showOf(user = "foreign"),
             "x.service": showOf(user = "foreign", uid = "61800",
                                 gid = "61800")}.toTable
    running = {"t@.service": @["t@1.service"]}.toTable
    let got = pass(unitStanza("t@.service", Exec, Waived) &
      unitStanza("a.service", "User=shared\n" & Exec, Waived) &
      unitStanza("b.service", "User=shared\n" & Exec, Waived) &
      unitStanza("c.service", "User=foreign\n" & Exec, Waived))
    check observed in shown
    check lineFor(got, observed) == ""
    check lineFor(got, "a.service") == ""
    check lineFor(got, "b.service") == ""
    check "existing account foreign" in lineFor(got, "c.service")
    # With no instance running, nothing of the profile holds t: the
    # template is judged on the host's account alone.
    running = initTable[string, seq[string]]()
    check "existing account t" in lineFor(pass(unitStanza("t@.service", Exec,
                                                          Waived)), observed)

  test "the pass refuses a command flag that runs as root":
    for flags in ["privileged", "no-setuid", "ambient",
                  "ignore-failure privileged"]:
      checkpoint flags
      shows = {"w.service": showOf(preFlags = flags)}.toTable
      let got = lineFor(pass(unitStanza("w.service", Exec, Waived)),
                        "w.service")
      check "ExecStartPre /usr/bin/setup carrying the flag" in got
      check "[rule:commands key:ExecStartPre]" in got
    for flags in ["ignore-failure", "no-env-expand"]:
      checkpoint flags & ", a control"
      shows = {"w.service": showOf(preFlags = flags)}.toTable
      check pass(unitStanza("w.service", Exec, Waived)).len == 0

  test "the pass refuses PermissionsStartOnly= in the files systemd loaded":
    let dir = createTempDir("t_dynamic_user_", "")
    defer: removeDir(dir)
    writeFile(dir / "on.service", "[Service]\nPermissionsStartOnly=yes\n")
    writeFile(dir / "plain.service", "[Service]\nNice=5\n")
    writeFile(dir / "off.conf", "[Service]\nPermissionsStartOnly=no\n")
    writeFile(dir / "on.conf", "[Service]\nPermissionsStartOnly=t\n")
    # w: its unit file turns it on; v: a drop-in turns it off again; u: a
    # host drop-in turns it on; m: a file systemd loaded cannot be read.
    shows = {"w.service": showOf(fragment = dir / "on.service"),
             "v.service": showOf(fragment = dir / "on.service",
                                 dropIns = @[dir / "off.conf"]),
             "u.service": showOf(fragment = dir / "plain.service",
                                 dropIns = @[dir / "on.conf"]),
             "m.service": showOf(fragment = dir / "missing.service"),
             "n.service": showOf(dynamic = "no",
                                 fragment = dir / "on.service")}.toTable
    let got = pass(unitStanza("w.service", Exec, Waived) &
      unitStanza("v.service", Exec, Waived) &
      unitStanza("u.service", Exec, Waived) &
      unitStanza("m.service", Exec, Waived) &
      unitStanza("n.service", Exec, Waived))
    check "PermissionsStartOnly=yes with DynamicUser=yes" in
      lineFor(got, "w.service")
    check "[rule:commands key:PermissionsStartOnly]" in lineFor(got, "w.service")
    check lineFor(got, "v.service") == ""
    check "PermissionsStartOnly=t with DynamicUser=yes" in
      lineFor(got, "u.service")
    check "[rule:unreadable key:FragmentPath,DropInPaths]" in
      lineFor(got, "m.service")
    # Without DynamicUser=yes, the pass leaves the unit to the floor.
    check lineFor(got, "n.service") == ""

  test "the pass keeps PermissionsStartOnly= on past an empty or invalid line":
    # systemd ignores a PermissionsStartOnly= that is no boolean, an empty
    # one included, and keeps the earlier yes: a drop-in it loaded after
    # the unit file, or a later line in the same file.
    let dir = createTempDir("t_dynamic_user_", "")
    defer: removeDir(dir)
    writeFile(dir / "on.service", "[Service]\nPermissionsStartOnly=yes\n")
    writeFile(dir / "empty.conf", "[Service]\nPermissionsStartOnly=\n")
    writeFile(dir / "bogus.conf", "[Service]\nPermissionsStartOnly=bogus\n")
    writeFile(dir / "both.service",
      "[Service]\nPermissionsStartOnly=on\nPermissionsStartOnly=\n")
    writeFile(dir / "off.conf", "[Service]\nPermissionsStartOnly=0\n")
    shows = {"e.service": showOf(fragment = dir / "on.service",
                                 dropIns = @[dir / "empty.conf"]),
             "b.service": showOf(fragment = dir / "on.service",
                                 dropIns = @[dir / "bogus.conf"]),
             "s.service": showOf(fragment = dir / "both.service"),
             "o.service": showOf(fragment = dir / "on.service",
                                 dropIns = @[dir / "bogus.conf",
                                             dir / "off.conf"])}.toTable
    let got = pass(unitStanza("e.service", Exec, Waived) &
      unitStanza("b.service", Exec, Waived) &
      unitStanza("s.service", Exec, Waived) &
      unitStanza("o.service", Exec, Waived))
    check "PermissionsStartOnly=yes with DynamicUser=yes" in
      lineFor(got, "e.service")
    check "PermissionsStartOnly=yes with DynamicUser=yes" in
      lineFor(got, "b.service")
    check "PermissionsStartOnly=on with DynamicUser=yes" in
      lineFor(got, "s.service")
    # A valid false after them turns it off.
    check lineFor(got, "o.service") == ""

  test "the pass judges a unit a drop-in of the profile modifies":
    # pkg.service is a package's: its file is the host's, and systemd runs
    # it with DynamicUser=yes as root's account.
    shows = {"pkg.service": showOf(user = "root"),
             "pkg2.service": showOf(preFlags = "privileged")}.toTable
    let got = pass(unitStanza("a.service", Exec) &
      dropInStanza("pkg.service", "[Service]\nNice=5\n") &
      "systemd.systemUnit {\n  name = \"pkg2.service\"\n  content = " &
      "\"[Service]\nNice=5\n\"\n  collision = \"dropIn\"\n}\n",
      floored = ["a.service"])
    check "existing account root" in lineFor(got, "pkg.service")
    check "carrying the flag privileged" in lineFor(got, "pkg2.service")

  test "the pass leaves the floor's units and the add-on's own alone":
    # f.service is floored (the floor judges it, its template's instances
    # too); the add-on's fetch unit is not the profile's.
    shows = {"f.service": showOf(group = "disk"),
             "t@x.service": showOf(group = "disk"),
             "repro-agent-fetch.service": showOf(group = "disk")}.toTable
    let got = pass(unitStanza("f.service", Exec) &
      unitStanza("t@.service", Exec) &
      dropInStanza("t@x.service", "[Service]\nNice=5\n"),
      floored = ["f.service", "t@.service"])
    check got.len == 0
    check "f.service" notin shown
    check "t@x.service" notin shown
    check "repro-agent-fetch.service" notin shown

  test "the pass's controls: a clean unit, the unit's own dynamic user":
    shows = {"c.service": showOf(),
             "web.service": showOf(uid = "61300", gid = "61300"),
             "b.service": showOf(user = "web", uid = "61300", gid = "61300"),
             "n.service": showOf(dynamic = "no", group = "disk")}.toTable
    let got = pass(unitStanza("c.service", Exec, Waived) &
      unitStanza("web.service", Exec, Waived) &
      unitStanza("b.service", "User=web\n" & Exec, Waived) &
      unitStanza("n.service", Exec, Waived))
    check got.len == 0
    for u in ["c.service", "web.service", "b.service", "n.service"]:
      check u in shown

  test "a unit systemd cannot show is refused":
    shows = initTable[string, string]()
    let got = pass(unitStanza("boom.service", Exec, Waived))
    check "[rule:show key:-]" in lineFor(got, "boom.service")

suite "the switch holds a waived DynamicUser=yes unit while it checks it":
  test "waived DynamicUser units and their activators are held":
    let p = parseAddOnUserProfile(
      unitStanza("w.service", "DynamicUser=y\n" & Exec, Waived) &
      "systemd.systemUnit {\n  name = \"w.timer\"\n  content = \"[Timer]\n" &
      "OnCalendar=daily\nUnit=w.service\n\n[Install]\nWantedBy=" &
      "timers.target\n\"\n}\n" &
      unitStanza("f.service", Exec) &
      unitStanza("s.service", Exec, Waived))
    check dynamicUserHeldUnits(p.resources) == @["w.service", "w.timer"]
