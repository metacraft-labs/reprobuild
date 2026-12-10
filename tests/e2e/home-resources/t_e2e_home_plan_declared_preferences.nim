## A home profile declares a GSettings key and a macOS user default like any
## other resource -- `linuxGsettings(...)` and `macosUserDefault(...)` in its
## `resources:` block -- and `repro home plan` / `repro home apply --plan`
## plan them for the drivers that write them (`gsettings set`,
## `defaults write`).
##
## `e2e_plan_creates_declared_preference_keys`: the profile declares
## `color-scheme = "prefer-dark"` in `org.gnome.desktop.interface` under
## `when linux():`, and a boolean user default that restarts the Dock under
## `when macos():`. Through the real `build/bin/repro`:
##
## * the profile compiles, and the envelope it publishes carries both
##   resources with their kind, address and typed value (a string and a
##   bool), whatever the host;
## * on Linux, `repro home plan` and `repro home apply --plan` list the
##   GSettings key as a create and plan no user default; on macOS the
##   reverse; on Windows neither -- each is guarded to its own platform.
##
## Without the two constructors the compile failed on the undeclared
## `linuxGsettings`, so `repro home plan` and `repro home apply` refused any
## profile declaring either kind.
##
## The sandbox points GSettings at an empty schema directory (`XDG_DATA_DIRS`,
## `GSETTINGS_SCHEMA_DIR`): `gsettings get` then finds no schema on any host,
## GNOME desktop or not, so the key's first plan is a create. (Where the
## schema answers, the first plan is an update to the declared value instead:
## a GSettings key always holds one.) The user default names a domain no Mac
## holds, for the same reason.
##
## No mocks: the real `build/bin/repro`, the real profile compile edge, the
## real planner and observers, in the harness's isolated sandbox (its own
## HOME, XDG roots, state and store). Nothing is applied. Platforms: every
## host.

import std/[os, strutils, tables, unittest]
from repro_core/paths import extendedPath

import repro_profile

import ../m83/profile_compile_edge_harness

const
  GsettingsAddress =
    "linux.gsettings:org.gnome.desktop.interface:color-scheme"
  UserDefaultAddress = "macos.userDefault:org.reprobuild.plan-gate:autohide"

  PreferencesProfile = """import repro_profile

profile "declaredPreferences":
  activity default:
    discard

  resources:
    when linux():
      linuxGsettings(schema = "org.gnome.desktop.interface",
        key = "color-scheme", value = "prefer-dark")
    when macos():
      macosUserDefault(domain = "org.reprobuild.plan-gate", key = "autohide",
        value = true, restartTarget = "Dock")
"""

proc shown(fv: FieldValue): string =
  ## A field as `<type> <value>`, so a check names the type it got.
  case fv.kind
  of fvkString: "string " & fv.s
  of fvkInt: "int " & $fv.i
  of fvkBool: "bool " & $fv.b
  of fvkList: "list " & fv.items.join(", ")
  of fvkExpr: "expr " & fv.expr

proc resourcesOfKind(intent: ProfileIntent; kind: string):
    seq[ResourceIntent] =
  for r in intent.resources:
    if r.kind == kind:
      result.add r

proc resourceItems(preview: string): seq[string] =
  ## The item lines of the preview's `  [resource]` section.
  var inside = false
  for line in preview.splitLines():
    if line.startsWith("  [") and not line.startsWith("   "):
      inside = line.strip() == "[resource]"
    elif inside and line.startsWith("    "):
      result.add line.strip()

proc plannedAction(items: seq[string]; address: string): string =
  ## The action the preview gives `address`; "" when it does not plan it.
  for item in items:
    let words = item.splitWhitespace()
    if words.len >= 2 and words[1] == address:
      return words[0]

suite "home plan: a profile declares GSettings keys and user defaults":

  test "e2e_plan_creates_declared_preference_keys":
    let sb = newProfileSandbox("declared-prefs", PreferencesProfile)
    defer: sb.dispose()
    let noSchemas = sb.root / "no-gsettings-schemas"
    createDir(extendedPath(noSchemas))
    let env = [("XDG_DATA_DIRS", noSchemas),
               ("GSETTINGS_SCHEMA_DIR", noSchemas)]

    let plan = sb.runHomePlan(extraEnv = env)
    checkpoint("repro home plan -> exit " & $plan.exitCode & "\n" &
      plan.output)
    require plan.exitCode == 0

    # The compile published both, whatever this host is.
    let gsettingsKeys = plan.intent.resourcesOfKind("linux.gsettings")
    let userDefaults = plan.intent.resourcesOfKind("macos.userDefault")
    require gsettingsKeys.len == 1
    require userDefaults.len == 1
    let gs = gsettingsKeys[0]
    check gs.address == GsettingsAddress
    check gs.fields.getOrDefault("schema").shown ==
      "string org.gnome.desktop.interface"
    check gs.fields.getOrDefault("key").shown == "string color-scheme"
    check gs.fields.getOrDefault("value").shown == "string prefer-dark"
    let ud = userDefaults[0]
    check ud.address == UserDefaultAddress
    check ud.fields.getOrDefault("domain").shown ==
      "string org.reprobuild.plan-gate"
    check ud.fields.getOrDefault("key").shown == "string autohide"
    check ud.fields.getOrDefault("value").shown == "bool true"
    check ud.fields.getOrDefault("restartTarget").shown == "string Dock"

    # The plan creates the one this host's platform selects.
    let items = resourceItems(plan.output)
    checkpoint("[resource] items: " & items.join(" | "))
    when defined(linux):
      check plannedAction(items, GsettingsAddress) == "create"
      check plannedAction(items, UserDefaultAddress) == ""
    elif defined(macosx):
      check plannedAction(items, UserDefaultAddress) == "create"
      check plannedAction(items, GsettingsAddress) == ""
    else:
      check plannedAction(items, GsettingsAddress) == ""
      check plannedAction(items, UserDefaultAddress) == ""
    check ", 0 drift(s)" in plan.output

    # `repro home apply --plan` previews the same.
    let applyPlan = sb.runRepro(["home", "apply", "--plan"], extraEnv = env)
    checkpoint("repro home apply --plan -> exit " & $applyPlan.exitCode &
      "\n--- stdout\n" & applyPlan.stdout & "\n--- stderr\n" &
      applyPlan.stderr)
    require applyPlan.exitCode == 0
    check resourceItems(applyPlan.stdout) == items
