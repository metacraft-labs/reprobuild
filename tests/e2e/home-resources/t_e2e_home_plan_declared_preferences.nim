## A home profile declares a GSettings key and a macOS user default like any
## other resource -- `linuxGsettings(...)` and `macosUserDefault(...)` in its
## `resources:` block -- and `repro home plan` / `repro home apply` plan and
## write them (`gsettings set`, `defaults write`).
##
## `e2e_plan_lists_declared_preference_keys`: the profile declares
## `color-scheme = "prefer-dark"` in `org.gnome.desktop.interface` under
## `when linux():`, and a boolean user default that restarts the Dock under
## `when macos():`. Through the real `build/bin/repro`:
##
## * the profile compiles, and the envelope it publishes carries both
##   resources with their kind, address and typed value (a string and a
##   bool), whatever the host;
## * on Linux, `repro home plan` and `repro home apply --plan` list the
##   GSettings key as an update (the key holds its schema default) and plan
##   no user default; on macOS the user default is a create; on Windows
##   neither is planned -- each is guarded to its own platform.
##
## `e2e_apply_round_trips_declared_gsettings_values`: on Linux, a profile
## declares one key of each type a value can take -- a string with a `'`,
## a double, an integer for a double key, an empty list, an `i` integer, and
## two `u` integers, one beyond the int32 range. The planner looks each key's
## type up in its schema (`gsettings range`), so:
##
## * with GSettings on its in-memory backend, which keeps nothing it is
##   given, the plan is refused before anything is written;
## * `repro home apply` stores each value as `gsettings get` prints it for
##   that type (`uint32 250`, `2.0`, `"it's"`, `@as []`);
## * the next `repro home plan` is a no-op with 0 drifts, and the next
##   `repro home apply` a no-op;
## * dropping a key from the profile resets it to its schema default
##   (`gsettings reset`) on the next apply, and leaves the others.
##
## `e2e_plan_refuses_gsettings_values_the_schema_cannot_take`: on Linux, a
## profile declares a key of a schema this host does not have, an integer
## for a tuple key, a string for a `u` key, an integer outside a key's
## range, and a string that is not one of an enum key's values. The plan
## and the apply refuse, naming every one of those entries and why, and
## nothing is written.
##
## Off Linux the GSettings entries are guarded out: the plan lists none.
##
## GSettings is confined to the sandbox: only the scratch schemas compiled
## below are visible (`GSETTINGS_SCHEMA_DIR`, an empty `XDG_DATA_DIRS`),
## values go to GLib's keyfile backend under the sandbox's `XDG_CONFIG_HOME`,
## and the session bus address names a socket that does not exist, so the
## developer's dconf database is never read or written. The user default
## names a domain no Mac holds.
##
## No mocks: the real `build/bin/repro`, the real profile compile edge, the
## real planner, observers and drivers, the real `gsettings`, in the
## harness's isolated sandbox (its own HOME, XDG roots, state and store).
## Linux needs GLib's `gsettings` and `glib-compile-schemas` on `PATH`.
## Platforms: every host.

import std/[os, strtabs, strutils, tables, unittest]
from repro_core/paths import extendedPath

import repro_profile
import repro_test_support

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

  InterfaceSchema = """<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="org.gnome.desktop.interface" path="/org/gnome/desktop/interface/">
    <key name="color-scheme" type="s"><default>'default'</default></key>
  </schema>
</schemalist>
"""

  TypedSchema = "org.example.reprobuild.typed"
  StrictSchema = "org.example.reprobuild.strict"

  TypedSchemas = """<?xml version="1.0" encoding="UTF-8"?>
<schemalist>
  <schema id="org.example.reprobuild.typed" path="/org/example/reprobuild/typed/">
    <key name="greeting" type="s"><default>'hello'</default></key>
    <key name="scale" type="d"><default>1.0</default></key>
    <key name="ratio" type="d"><default>1.0</default></key>
    <key name="tags" type="as"><default>['default']</default></key>
    <key name="count" type="i"><default>0</default></key>
    <key name="delay" type="u"><default>500</default></key>
    <key name="budget" type="u"><default>0</default></key>
  </schema>
  <enum id="org.example.reprobuild.strict.Mode">
    <value nick="light" value="0"/>
    <value nick="dark" value="1"/>
  </enum>
  <schema id="org.example.reprobuild.strict" path="/org/example/reprobuild/strict/">
    <key name="pair" type="(ii)"><default>(1, 2)</default></key>
    <key name="delay" type="u"><default>500</default></key>
    <key name="level" type="i"><range min="0" max="100"/><default>5</default></key>
    <key name="mode" enum="org.example.reprobuild.strict.Mode"><default>'light'</default></key>
  </schema>
</schemalist>
"""

  TypedEntries = [
    ("greeting", "\"it's\"", "\"it's\""),
    ("scale", "1.1", "1.1000000000000001"),
    ("ratio", "2", "2.0"),
    ("tags", "newSeq[string]()", "@as []"),
    ("count", "42", "42"),
    ("delay", "250", "uint32 250"),
    ("budget", "3000000000", "uint32 3000000000")]
    ## (key, the `value` the profile writes, what `gsettings get` prints).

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

proc typedProfile(keys: openArray[string]): string =
  ## A profile declaring the `TypedEntries` whose key is in `keys`.
  result = "import repro_profile\n\nprofile \"typedGsettings\":\n" &
    "  activity default:\n    discard\n\n  resources:\n    when linux():\n"
  for (key, value, _) in TypedEntries:
    if key in keys:
      result.add "      linuxGsettings(schema = \"" & TypedSchema &
        "\", key = \"" & key & "\", value = " & value & ")\n"

proc typedKeys(): seq[string] =
  for (key, _, _) in TypedEntries:
    result.add key

proc typedAddress(key: string): string =
  "linux.gsettings:" & TypedSchema & ":" & key

const RefusedProfile = """import repro_profile

profile "refusedGsettings":
  activity default:
    discard

  resources:
    when linux():
      linuxGsettings(schema = "org.example.reprobuild.absent",
        key = "anything", value = 1)
      linuxGsettings(schema = "org.example.reprobuild.strict", key = "pair",
        value = 1)
      linuxGsettings(schema = "org.example.reprobuild.strict", key = "delay",
        value = "soon")
      linuxGsettings(schema = "org.example.reprobuild.strict", key = "level",
        value = 101)
      linuxGsettings(schema = "org.example.reprobuild.strict", key = "mode",
        value = "dim")
"""

proc confinedGsettings(sb: ProfileSandbox; schemaXml: string):
    tuple[env: seq[(string, string)]; compiled: CmdSplitResult] =
  ## The environment that confines GSettings to the sandbox (see the
  ## header), with `schemaXml` compiled into its schema directory. Off Linux
  ## nothing is compiled (`compiled.code` is 0).
  let schemaDir = sb.root / "gsettings-schemas"
  let noData = sb.root / "no-xdg-data-dirs"
  createDir(extendedPath(schemaDir))
  createDir(extendedPath(noData))
  writeFile(extendedPath(schemaDir / "reprobuild-e2e.gschema.xml"), schemaXml)
  when defined(linux):
    let compiler = findExe("glib-compile-schemas")
    result.compiled =
      if compiler.len == 0:
        (127, "", "glib-compile-schemas is not on PATH")
      else:
        runProgramSplit(compiler, [schemaDir], cwd = sb.root)
  result.env = @[("GSETTINGS_SCHEMA_DIR", schemaDir),
    ("XDG_DATA_DIRS", noData),
    ("GSETTINGS_BACKEND", "keyfile"),
    ("DBUS_SESSION_BUS_ADDRESS", "unix:path=" & (sb.root / "no-session-bus"))]

proc withEnv(env: seq[(string, string)]; key, value: string):
    seq[(string, string)] =
  result = env
  for i in 0 ..< result.len:
    if result[i][0] == key:
      result[i][1] = value
      return
  result.add((key, value))

proc gsettingsGet(sb: ProfileSandbox; env: seq[(string, string)];
                  schema, key: string): string =
  ## What `gsettings get` prints for the key, in the confined environment.
  let full = sb.sandboxEnv()
  for (k, v) in env:
    full[k] = v
  full["LC_ALL"] = "C.UTF-8"
  let exe = findExe("gsettings")
  if exe.len == 0:
    return "<gsettings is not on PATH>"
  let r = runProgramSplit(exe, ["get", schema, key], cwd = sb.root,
    env = full)
  if r.code != 0:
    return "<gsettings get exited " & $r.code & ": " & r.stderr.strip() & ">"
  r.stdout.strip()

proc keyfilePath(sb: ProfileSandbox): string =
  ## Where GLib's keyfile backend keeps the sandbox's values.
  sb.root / "xdg-config" / "glib-2.0" / "settings" / "keyfile"

proc runOutput(run: ReproRun): string =
  "exit " & $run.exitCode & "\n--- stdout\n" & run.stdout &
    "\n--- stderr\n" & run.stderr

suite "home plan: a profile declares GSettings keys and user defaults":

  test "e2e_plan_lists_declared_preference_keys":
    let sb = newProfileSandbox("declared-prefs", PreferencesProfile)
    defer: sb.dispose()
    let confined = confinedGsettings(sb, InterfaceSchema)
    checkpoint("glib-compile-schemas -> " & $confined.compiled.code & ": " &
      confined.compiled.stderr)
    require confined.compiled.code == 0
    let env = confined.env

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

    # The plan writes the one this host's platform selects.
    let items = resourceItems(plan.output)
    checkpoint("[resource] items: " & items.join(" | "))
    when defined(linux):
      check plannedAction(items, GsettingsAddress) == "update"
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
    checkpoint("repro home apply --plan -> " & applyPlan.runOutput)
    require applyPlan.exitCode == 0
    check resourceItems(applyPlan.stdout) == items

  test "e2e_apply_round_trips_declared_gsettings_values":
    let sb = newProfileSandbox("typed-gsettings", typedProfile(typedKeys()))
    defer: sb.dispose()
    let confined = confinedGsettings(sb, TypedSchemas)
    checkpoint("glib-compile-schemas -> " & $confined.compiled.code & ": " &
      confined.compiled.stderr)
    require confined.compiled.code == 0
    let env = confined.env

    when defined(linux):
      # The in-memory backend keeps nothing: refused before any write.
      let inMemory = sb.runHomePlan(
        extraEnv = env.withEnv("GSETTINGS_BACKEND", "memory"))
      checkpoint("repro home plan, in-memory backend -> exit " &
        $inMemory.exitCode & "\n" & inMemory.output)
      check inMemory.exitCode != 0
      check "in-memory backend" in inMemory.output
      check not fileExists(extendedPath(sb.keyfilePath))

      let apply = sb.runRepro(["home", "apply"], extraEnv = env)
      checkpoint("repro home apply -> " & apply.runOutput)
      require apply.exitCode == 0
      for (key, _, printed) in TypedEntries:
        check sb.gsettingsGet(env, TypedSchema, key) == printed

      let replan = sb.runHomePlan(extraEnv = env)
      checkpoint("repro home plan after the apply -> exit " &
        $replan.exitCode & "\n" & replan.output)
      check replan.exitCode == 0
      check ", 0 drift(s)" in replan.output
      let items = resourceItems(replan.output)
      for key in typedKeys():
        check plannedAction(items, typedAddress(key)) == "no-op"

      let reapply = sb.runRepro(["home", "apply"], extraEnv = env)
      checkpoint("repro home apply again -> " & reapply.runOutput)
      check reapply.exitCode == 0
      check "no-op" in reapply.stdout & reapply.stderr

      # Drop `delay`: the next apply resets it to the schema default.
      var kept: seq[string]
      for key in typedKeys():
        if key != "delay":
          kept.add key
      sb.writeProfileFile("home.nim", typedProfile(kept))
      let dropped = sb.runRepro(["home", "apply"], extraEnv = env)
      checkpoint("repro home apply without delay -> " & dropped.runOutput)
      require dropped.exitCode == 0
      check sb.gsettingsGet(env, TypedSchema, "delay") == "uint32 500"
      check "delay=" notin readFile(extendedPath(sb.keyfilePath))
      check sb.gsettingsGet(env, TypedSchema, "count") == "42"
      check sb.gsettingsGet(env, TypedSchema, "budget") ==
        "uint32 3000000000"
    else:
      let plan = sb.runHomePlan(extraEnv = env)
      checkpoint("repro home plan -> exit " & $plan.exitCode & "\n" &
        plan.output)
      require plan.exitCode == 0
      let items = resourceItems(plan.output)
      for key in typedKeys():
        check plannedAction(items, typedAddress(key)) == ""

  test "e2e_plan_refuses_gsettings_values_the_schema_cannot_take":
    let sb = newProfileSandbox("refused-gsettings", RefusedProfile)
    defer: sb.dispose()
    let confined = confinedGsettings(sb, TypedSchemas)
    checkpoint("glib-compile-schemas -> " & $confined.compiled.code & ": " &
      confined.compiled.stderr)
    require confined.compiled.code == 0
    let env = confined.env

    let plan = sb.runHomePlan(extraEnv = env)
    checkpoint("repro home plan -> exit " & $plan.exitCode & "\n" &
      plan.output)
    when defined(linux):
      check plan.exitCode != 0
      let absent = "linux.gsettings:org.example.reprobuild.absent:anything"
      check absent in plan.output
      check "No such schema" in plan.output
      check "linux.gsettings:" & StrictSchema & ":pair" in plan.output
      check "type `(ii)`" in plan.output
      check "linux.gsettings:" & StrictSchema & ":delay" in plan.output
      check "type `u`" in plan.output
      check "a string" in plan.output
      check "linux.gsettings:" & StrictSchema & ":level" in plan.output
      check "101 is outside the key's range, 0 to 100" in plan.output
      check "linux.gsettings:" & StrictSchema & ":mode" in plan.output
      check "'dim' is not one of the key's values: 'light', 'dark'" in
        plan.output

      let apply = sb.runRepro(["home", "apply"], extraEnv = env)
      checkpoint("repro home apply -> " & apply.runOutput)
      check apply.exitCode != 0
      check "linux.gsettings:" & StrictSchema & ":pair" in
        apply.stdout & apply.stderr
      check not fileExists(extendedPath(sb.keyfilePath))
    else:
      require plan.exitCode == 0
      let items = resourceItems(plan.output)
      for item in items:
        check not item.contains("linux.gsettings:")
