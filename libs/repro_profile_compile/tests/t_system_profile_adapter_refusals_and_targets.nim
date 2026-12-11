## What the system adapter refuses and what a plan target selects.
##
## Refusals: a system profile that imports a contribution catalog, carries a
## `hosts:` map, lists packages in an activity (directly or under a guard),
## is planned for a host that enables a single activity the profile does not
## declare, or sets an `addOn:` confirm timeout past the maximum is refused
## with a `ValueError` naming what is misplaced; the maximum itself is
## accepted and carried.
##
## Targets: `systemPlanTarget` always enables the `default` activity, so a
## resource or an action edge of `activity default:` is planned whatever else
## the host selects; `selectedBuildActions` keeps every profile-level edge;
## `unitPrefixRefusal` refuses a unit that runs from an edge the host does
## not realise and accepts one that runs from edges it does; an add-on target
## puts its units under the default service floor and a full target does not.
##
## No mocks: intents are built in-process with the profile constructors and
## carried through the real adapter; nothing is compiled or applied.

import std/[sets, strutils, tables, unittest]

import repro_infra
import repro_profile
import repro_profile_compile

const StorePrefixes = "/repro/store/prefixes/"

proc edge(id, activity: string): ProfileBuildAction =
  ## A store-package action edge; its prefix is its `cwd`.
  ProfileBuildAction(id: id, argv: @["/bin/sh", "-c", "exit 70"],
    cwd: StorePrefixes & id & "/1", outputs: @["bin"], activity: activity)

proc ids(actions: seq[ProfileBuildAction]): seq[string] =
  for a in actions:
    result.add a.id

proc refusal(p: ProfileIntent; target: SystemPlanTarget): string =
  ## The adapter's refusal message for `p` on `target`, or "" when accepted.
  try:
    discard adaptSystemProfile(p, target)
  except ValueError as e:
    return e.msg
  ""

proc fullTarget(activities: varargs[string]): SystemPlanTarget =
  systemPlanTarget("sys-host", toHashSet(activities))

proc serviceIntent(): ProfileIntent =
  ## One service unit running from a store prefix, profile-wide.
  result = ProfileIntent(name: "floor")
  systemdSystemUnit(result.resources, name = "svc.service",
    content = "[Service]\nExecStart=" & StorePrefixes &
    "svc/1/bin/svc --serve\n",
    address = "svc")

proc storeIntent(unitContent: string): ProfileIntent =
  ## Two activities with a store package each, a profile-level package, and
  ## a unit of the `vaultwarden` activity with `unitContent`.
  result = ProfileIntent(name: "store")
  result.activities.add ActivityIntent(name: "vaultwarden")
  result.activities.add ActivityIntent(name: "ethereum_validator")
  result.buildActions = @[edge("common", ""),
    edge("vaultwarden-prefix", "vaultwarden"),
    edge("geth-prefix", "ethereum_validator")]
  systemdSystemUnit(result.resources, name = "vaultwarden.service",
    content = unitContent, address = "vw")
  applyActivity(result.resources, 0, "vaultwarden")

proc prefixRefusal(p: ProfileIntent; target: SystemPlanTarget): string =
  ## What the plan of `p` for `target` says about the units' store prefixes.
  let sp = profileIntentToSystemProfile(p, target)
  unitPrefixRefusal(sp, p.buildActions,
    selectedBuildActions(p.buildActions, target))

suite "system profile adapter: misplaced declarations are refused":

  test "a system profile importing one contribution catalog is refused":
    var p = ProfileIntent(name: "cat")
    p.catalogImports = @["catalogs/tools.nim"]
    let why = refusal(p, fullTarget())
    checkpoint why
    check "contribution catalogs" in why
    check "catalogs/tools.nim" in why

  test "a system profile with a hosts map is refused, naming the host":
    var p = ProfileIntent(name: "hosts")
    p.hosts["rpi2"] = @["default"]
    let why = refusal(p, fullTarget())
    checkpoint why
    check "`hosts:` (rpi2)" in why
    check "second host registry" in why

  test "packages listed in a system activity are refused, naming the activity":
    var p = ProfileIntent(name: "pkgs")
    p.activities.add ActivityIntent(name: "tools", body: @[package "ripgrep"])
    let why = refusal(p, fullTarget())
    checkpoint why
    check "activity `tools` lists package references" in why
    var guardedPkg = ProfileIntent(name: "pkgs-guarded")
    guardedPkg.activities.add ActivityIntent(name: "tools",
      body: @[guarded(linux(), [package "ripgrep"])])
    let whyGuarded = refusal(guardedPkg, fullTarget())
    checkpoint whyGuarded
    check "activity `tools` lists package references" in whyGuarded
    # Negative control: the same activity without packages is accepted.
    var bare = ProfileIntent(name: "no-pkgs")
    bare.activities.add ActivityIntent(name: "tools")
    check refusal(bare, fullTarget("tools")) == ""

  test "a host enabling one activity the profile does not declare is refused":
    var p = ProfileIntent(name: "undeclared")
    p.activities.add ActivityIntent(name: "tools")
    let why = refusal(p, fullTarget("ghost"))
    checkpoint why
    check "host `sys-host` selects system activity ghost" in why
    check "does not declare (declared: tools)" in why
    # Negative control: enabling the declared activity is accepted.
    check refusal(p, fullTarget("tools")) == ""

  test "the maximum confirm timeout is accepted and one second more is refused":
    var atMax = ProfileIntent(name: "timeout-max")
    atMax.addOn = AddOnIntent(declared: true,
      confirmTimeoutSec: MaxConfirmTimeoutSec)
    let sp = profileIntentToSystemProfile(atMax, fullTarget())
    check sp.addOn.confirmTimeoutSec == MaxConfirmTimeoutSec
    var past = ProfileIntent(name: "timeout-past")
    past.addOn = AddOnIntent(declared: true,
      confirmTimeoutSec: MaxConfirmTimeoutSec + 1)
    let why = refusal(past, fullTarget())
    checkpoint why
    check ("confirmTimeout " & $(MaxConfirmTimeoutSec + 1)) in why
    check "must be between 1 and" in why

suite "system plan targets: what a host gets":

  test "a target always enables the default activity":
    check DefaultSystemActivity in fullTarget().activities
    check DefaultSystemActivity in fullTarget("vaultwarden").activities
    check DefaultSystemActivity in systemPlanTarget("sys-host",
      toHashSet(["vaultwarden"]), srAddOnDebian).activities

  test "a resource of activity default is planned on a host selecting another":
    var p = ProfileIntent(name: "default-scoped")
    p.activities.add ActivityIntent(name: "default")
    p.activities.add ActivityIntent(name: "tools")
    fsSystemFile(p.resources, path = "/etc/base.conf", content = "b",
      address = "base")
    applyActivity(p.resources, 0, "default")
    let sp = profileIntentToSystemProfile(p, fullTarget("tools"))
    check sp.resources.len == 1 and sp.resources[0].address == "base"

  test "an action edge of activity default is selected on every host":
    let actions = @[edge("base-prefix", DefaultSystemActivity),
                    edge("tools-prefix", "tools")]
    check ids(selectedBuildActions(actions, fullTarget("vaultwarden"))) ==
      @["base-prefix"]

  test "profile-level action edges are selected on every host":
    let actions = @[edge("common", ""), edge("vaultwarden-prefix", "vaultwarden"),
                    edge("geth-prefix", "ethereum_validator")]
    check ids(selectedBuildActions(actions, fullTarget())) == @["common"]
    check ids(selectedBuildActions(actions, fullTarget("vaultwarden"))) ==
      @["common", "vaultwarden-prefix"]

  test "a unit running from its host's realised packages is not refused":
    let p = storeIntent("[Service]\nExecStart=" & StorePrefixes &
      "vaultwarden-prefix/1/bin/vw\nExecStartPre=" & StorePrefixes &
      "common/1/bin/check\n")
    check prefixRefusal(p, fullTarget("vaultwarden")) == ""

  test "a unit running from a package its host does not realise is refused":
    let p = storeIntent("[Service]\nExecStart=" & StorePrefixes &
      "geth-prefix/1/bin/geth\n")
    let why = prefixRefusal(p, fullTarget("vaultwarden"))
    checkpoint why
    check why.startsWith("unit vaultwarden.service runs from the store prefix " &
      StorePrefixes & "geth-prefix/1")
    check "`geth-prefix` of activity `ethereum_validator`" in why
    # Negative control: the host that also selects geth's activity realises it.
    check prefixRefusal(p, fullTarget("vaultwarden", "ethereum_validator")) ==
      ""

  test "an add-on target puts its units under the default service floor":
    let p = serviceIntent()
    let onAddOn = adaptSystemProfile(p, systemPlanTarget("sys-host",
      toHashSet([DefaultSystemActivity]), srAddOnDebian)).profile
    check onAddOn.resources.len == 1
    check effectiveHardening(onAddOn.resources[0]) == "serviceFloor"
    check "NoNewPrivileges=yes" in renderedSystemUnitContent(onAddOn.resources[0])
    # Negative control: a full target leaves the unit as written.
    let onFull = adaptSystemProfile(p, fullTarget()).profile
    check onFull.resources.len == 1
    check effectiveHardening(onFull.resources[0]) == ""
    check "NoNewPrivileges=yes" notin renderedSystemUnitContent(
        onFull.resources[0])
