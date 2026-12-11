## Smoke test for the M63 apply pipeline library. Pins the public
## API surface compiles, the planner produces deterministic plans,
## and the partial-recovery marker round-trips.

import std/[os, strutils, tables, unittest]
from repro_core/paths import extendedPath

import repro_home_apply
import repro_home_intent
import repro_home_resources
from repro_test_support import testCaseScratchSlug

let SmokeDir = "build/test-tmp/home-apply-smoke" / testCaseScratchSlug()

proc resetDir(path: string) =
  if dirExists(extendedPath(path)):
    removeDir(extendedPath(path))
  createDir(extendedPath(path))

suite "Home-apply smoke":

  test "partial-recovery marker round-trips":
    resetDir(SmokeDir)
    writeMarker(SmokeDir, "abcd1234", "in-progress")
    let m = readMarker(SmokeDir)
    check m.present
    check m.generationId == "abcd1234"
    check m.reason == "in-progress"
    clearMarker(SmokeDir)
    let cleared = readMarker(SmokeDir)
    check (not cleared.present)

  test "stow discovery strips GNU stow package level":
    # M73: each immediate subdirectory of `stow/` is a GNU `stow`
    # package; the package name is STRIPPED on materialization. A
    # file directly under `stow/` is a loose file, not materialized.
    let profileDir = SmokeDir / "profile"
    let homeDir = SmokeDir / "home"
    resetDir(profileDir)
    resetDir(homeDir)
    createDir(extendedPath(profileDir / "stow" / "gitpkg"))
    createDir(extendedPath(profileDir / "stow" / "confpkg" / ".config" / "foo"))
    writeFile(extendedPath(profileDir / "stow" / "gitpkg" / ".gitconfig"),
      "[user]\n  email = test@example.com\n")
    writeFile(extendedPath(profileDir / "stow" / "confpkg" / ".config" / "foo" / "bar.toml"),
      "[a]\n")
    # A loose file directly under stow/ — not valid GNU stow layout.
    writeFile(extendedPath(profileDir / "stow" / "loose.txt"), "loose\n")
    let discovery = discoverStowEntries(profileDir, homeDir)
    check discovery.entries.len == 2
    var rels: seq[string]
    var targets: seq[string]
    for e in discovery.entries:
      rels.add e.homeRelativePath
      targets.add e.targetAbsolutePath
    # Package level stripped: `gitpkg`/`confpkg` do NOT appear.
    check ".gitconfig" in rels
    check ".config/foo/bar.toml" in rels
    check (homeDir / ".gitconfig") in targets
    check (homeDir / ".config" / "foo" / "bar.toml") in targets
    # The loose file is reported, not turned into an entry.
    check discovery.looseFiles == @["loose.txt"]

  test "suppression layer pairs stow file with package output":
    var pkgOutput = PlannedGeneratedFile(
      absoluteOutputPath: "/home/u/.gitconfig",
      relativeHomePath: ".gitconfig",
      sourceKind: pgfsPackageOutput,
      contributingPackage: "git-config",
      contentBytes: @[byte('a')])
    var stowEntry = PlannedGeneratedFile(
      absoluteOutputPath: "/home/u/.gitconfig",
      relativeHomePath: ".gitconfig",
      sourceKind: pgfsStowFile,
      stowSourcePath: "/profile/stow/.gitconfig",
      contentBytes: @[byte('s')])
    let contribs = @[ConfigContribution(packageName: "git-config",
      configKey: "userEmail")]
    let res = suppressStowShadowed(@[pkgOutput, stowEntry], contribs)
    check res.files.len == 1
    check res.files[0].sourceKind == pgfsStowFile
    check res.diagnostics.len == 1
    check res.diagnostics[0].code == sdWStowOverridesShadowed
    check "userEmail" in res.diagnostics[0].deadConfigKeys

  test "runApplyPlan fails-closed on a shell-injected resource (M68)":
    # M68 / M69 Phase C: the `--plan` path composes the resource plan
    # via `composePlan` -> `observeResource` -> the observe procs,
    # which SHELL OUT. The pre-dispatch validation gate must therefore
    # fire on the `--plan` path exactly as it does on `runApply`,
    # refusing an operator-controlled field that bears a shell
    # metacharacter BEFORE any observe driver runs. This drives
    # `runApplyPlan` (the `repro home apply --plan` entry point) with
    # an injected `linux.gsettings` resource whose schema carries a
    # `$( ... )` command substitution and asserts it is rejected.
    let profileDir = SmokeDir / "plan-inject-profile"
    let stateDir = SmokeDir / "plan-inject-state"
    let storeRoot = SmokeDir / "plan-inject-store"
    let homeDir = SmokeDir / "plan-inject-home"
    resetDir(profileDir)
    resetDir(stateDir)
    resetDir(storeRoot)
    resetDir(homeDir)
    writeFile(extendedPath(profileDir / "home.nim"),
      "import repro/profile\n\nprofile \"m68-plan-inject\":\n" &
      "  activity default:\n    m68-plan-inject-fixture\n")

    # An injected `linux.gsettings` resource. The `;` is the seam's
    # own field separator, so the metacharacter is a `$( ... )`
    # command substitution embedded in the schema — `$`, `(`, `)` are
    # all in `ShellMetaCharacters`, so `resourceValidationError`
    # refuses it. Seam: gsettings:<address>:<schema>;<path>;<key>;<lit>
    putEnv("REPRO_TEST_RESOURCES",
      "gsettings:g.injected:org.gnome.x$(touch /tmp/pwn);;clock-format;'24h'")
    defer: delEnv("REPRO_TEST_RESOURCES")

    var raised = false
    var sawPreDispatch = false
    var reason = ""
    try:
      discard runApplyPlan(ApplyOptions(
        profileDir: profileDir,
        host: "m68-plan-inject-host",
        stateDir: stateDir,
        storeRoot: storeRoot,
        homeDir: homeDir))
    except EResourceDriver as e:
      raised = true
      # `operation == "pre-dispatch validation"` proves the gate fired
      # BEFORE `composePlan` / `observeGsettings` — an observe-driver
      # failure would carry a different operation tag.
      sawPreDispatch = e.operation == "pre-dispatch validation"
      reason = e.msg
    # The `--plan` preview must REFUSE the unsafe resource.
    check raised
    check sawPreDispatch
    check reason.contains("g.injected")
    check reason.contains("shell metacharacter")

  # ---------------------------------------------------------------------
  # M82 home-scope follow-up: dependency graph + topological sort.
  #
  # These tests drive the home `dep_graph` module directly against a
  # synthesized `seq[Resource]`. They cover the three load-bearing
  # behaviors the integration gate also asserts but at the unit-test
  # layer they pin the graph builder's contracts (cycle refusal,
  # multi-hop chains, stable secondary order) without spinning up the
  # full apply pipeline.
  # ---------------------------------------------------------------------

  test "dep-graph: cyclic depends_on refused with the cycle named":
    # A 3-node cycle A -> B -> C -> A. All three are `fs.managedBlock`
    # so the test is platform-pure.
    let a = Resource(kind: rkFsManagedBlock, address: "A",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/A", managedBlockId: "id-A",
      managedBlockContent: "a",
      dependsOn: @[(kind: "fs.managedBlock", name: "C")])
    let b = Resource(kind: rkFsManagedBlock, address: "B",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/B", managedBlockId: "id-B",
      managedBlockContent: "b",
      dependsOn: @[(kind: "fs.managedBlock", name: "A")])
    let c = Resource(kind: rkFsManagedBlock, address: "C",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/C", managedBlockId: "id-C",
      managedBlockContent: "c",
      dependsOn: @[(kind: "fs.managedBlock", name: "B")])
    var raised = false
    var detail = ""
    try:
      discard orderResourcesTopologically(@[a, b, c])
    except EHomePlanCyclicDependency as e:
      raised = true
      detail = e.msg
      # 3 nodes + 1 closing repetition; first == last.
      check e.cyclePath.len == 4
      check e.cyclePath[0] == e.cyclePath[^1]
      let nodes = e.cyclePath[0 ..< 3]
      check "A" in nodes
      check "B" in nodes
      check "C" in nodes
    check raised
    check "cycle" in detail.toLowerAscii()

  test "dep-graph: multi-hop explicit chain ordered correctly":
    # Declaration order: D, C, B, A (REVERSED). Chain: A -> B -> C -> D
    # (arrow == "must run BEFORE"). Encoded via `depends_on` on B, C, D.
    let d = Resource(kind: rkFsManagedBlock, address: "D",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/D", managedBlockId: "id-D",
      managedBlockContent: "d",
      dependsOn: @[(kind: "fs.managedBlock", name: "C")])
    let c = Resource(kind: rkFsManagedBlock, address: "C",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/C", managedBlockId: "id-C",
      managedBlockContent: "c",
      dependsOn: @[(kind: "fs.managedBlock", name: "B")])
    let b = Resource(kind: rkFsManagedBlock, address: "B",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/B", managedBlockId: "id-B",
      managedBlockContent: "b",
      dependsOn: @[(kind: "fs.managedBlock", name: "A")])
    let a = Resource(kind: rkFsManagedBlock, address: "A",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/A", managedBlockId: "id-A",
      managedBlockContent: "a")
    let sorted = orderResourcesTopologically(@[d, c, b, a])
    check sorted.len == 4
    check sorted[0].address == "A"
    check sorted[1].address == "B"
    check sorted[2].address == "C"
    check sorted[3].address == "D"

  test "dep-graph: independent ops keep declaration order (stable secondary key)":
    # Three independent resources — no edges between them. The
    # emitted order must match the declaration order so the plan is
    # byte-comparable across runs.
    let alpha = Resource(kind: rkFsManagedBlock, address: "alpha",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/alpha", managedBlockId: "id-alpha",
      managedBlockContent: "1")
    let bravo = Resource(kind: rkFsManagedBlock, address: "bravo",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/bravo", managedBlockId: "id-bravo",
      managedBlockContent: "2")
    let charlie = Resource(kind: rkFsManagedBlock, address: "charlie",
      lifecyclePolicy: lpDefault,
      hostFilePath: "/tmp/charlie", managedBlockId: "id-charlie",
      managedBlockContent: "3")
    let sorted = orderResourcesTopologically(@[alpha, bravo, charlie])
    check sorted.len == 3
    check sorted[0].address == "alpha"
    check sorted[1].address == "bravo"
    check sorted[2].address == "charlie"

# ---------------------------------------------------------------------------
# Test home fence over the apply materialisers.
#
# `repro_home_resources/test_home_fence` refuses home writes inside a fenced
# home (see that module for the rule). The drivers in `repro_home_resources`
# are covered by `t_smoke_home_resources`; these cases pin that the apply
# pipeline's own writers -- generated files, managed blocks, stow links and
# launchers -- refuse too and leave the fenced home unchanged. Real files
# under the scratch root; nothing is mocked.
# ---------------------------------------------------------------------------

proc withFence(protectedRoot: string; body: proc ()) =
  let prior = getEnv(TestHomeFenceEnvVar)
  let priorAllow = getEnv(TestHomeFenceAllowEnvVar)
  putEnv(TestHomeFenceEnvVar, protectedRoot)
  delEnv(TestHomeFenceAllowEnvVar)
  try:
    body()
  finally:
    if prior.len > 0: putEnv(TestHomeFenceEnvVar, prior)
    else: delEnv(TestHomeFenceEnvVar)
    if priorAllow.len > 0: putEnv(TestHomeFenceAllowEnvVar, priorAllow)
    else: delEnv(TestHomeFenceAllowEnvVar)

suite "Home-apply smoke: test home fence":

  test "apply materialisers refuse writes into a fenced home and change nothing":
    let root = SmokeDir / "fence"
    resetDir(root)
    let home = root / "home"
    let profileDir = root / "profile"
    createDir(extendedPath(home))
    createDir(extendedPath(profileDir / "stow" / "pkg"))
    writeFile(extendedPath(profileDir / "stow" / "pkg" / ".gitconfig"), "[user]\n")
    const Initial = "# the user's own rc\n"
    writeFile(extendedPath(home / ".bashrc"), Initial)
    let launcherBin = home / ".local" / "bin"
    # `removeLauncher` deletes the platform's launcher artifact: a `.cmd`
    # shim on Windows, a script named after the command elsewhere.
    const LauncherFile = when defined(windows): "tool.cmd" else: "tool"
    createDir(extendedPath(launcherBin))
    writeFile(extendedPath(launcherBin / LauncherFile), "#!/bin/sh\n")
    withFence(home, proc () =
      expect TestHomeFenceError:
        discard materializePackageOutput(PlannedGeneratedFile(
          absoluteOutputPath: home / ".config" / "tool.toml",
          relativeHomePath: ".config/tool.toml",
          sourceKind: pgfsPackageOutput, contentBytes: @[byte('x')]))
      check not dirExists(extendedPath(home / ".config"))
      expect TestHomeFenceError:
        deleteRemovedFile(home / ".bashrc")
      expect TestHomeFenceError:
        discard applyManagedBlock(PlannedManagedBlock(
          hostFilePath: home / ".bashrc", blockId: "leak",
          blockBytes: "export PATH=/leak\n"))
      check readFile(extendedPath(home / ".bashrc")) == Initial
      check not fileExists(extendedPath(home / ".bashrc.repro.tmp"))
      let entries = discoverStowEntries(profileDir, home).entries
      check entries.len == 1
      expect TestHomeFenceError:
        discard materializeStowEntry(profileDir, home, entries[0])
      check not fileExists(extendedPath(home / ".gitconfig"))
      check not symlinkExists(extendedPath(home / ".gitconfig"))
      expect TestHomeFenceError:
        removeLauncher(launcherBin, "tool")
      check fileExists(extendedPath(launcherBin / LauncherFile)))
    # The same calls go through once the fence is off, so the refusals
    # above are the fence's and not some other failure.
    let rec = materializePackageOutput(PlannedGeneratedFile(
      absoluteOutputPath: home / ".config" / "tool.toml",
      relativeHomePath: ".config/tool.toml",
      sourceKind: pgfsPackageOutput, contentBytes: @[byte('x')]))
    check rec.absoluteOutputPath == home / ".config" / "tool.toml"
    check readFile(extendedPath(home / ".config" / "tool.toml")) == "x"
    removeLauncher(launcherBin, "tool")
    check not fileExists(extendedPath(launcherBin / LauncherFile))

# ---------------------------------------------------------------------------
# Typed preference values (`linux.gsettings`, `macos.userDefault`).
#
# The planner compares what `gsettings get` / `defaults read` print with the
# text it would write, so a declared value must become exactly that text:
# otherwise a converged key reads as drift after every apply. These cases
# read a profile's `resources:` block the way the planner does
# (`parseProfileResources`); no driver runs, so both kinds plan on any host.
# ---------------------------------------------------------------------------

proc preferenceProfile(label, resources: string): string =
  let dir = SmokeDir / ("prefs-" & label)
  resetDir(dir)
  result = dir / "home.nim"
  writeFile(extendedPath(result), "import repro/profile\n\n" &
    "profile \"prefs\":\n  activity default:\n    neovim\n\n" &
    "  resources:\n" & resources)

suite "Home-apply smoke: typed preference values":

  test "a GSettings key and a user default carry the text their driver reads back":
    let path = preferenceProfile("typed", """    linux.gsettings colorScheme:
      schema = "org.gnome.desktop.interface"
      key = "color-scheme"
      value = "prefer-dark"
    linux.gsettings showSeconds:
      schema = "org.gnome.desktop.interface"
      key = "clock-show-seconds"
      value = true
    linux.gsettings repeatDelay:
      schema = "org.gnome.desktop.peripherals.keyboard"
      key = "delay"
      value = 250
    linux.gsettings textScaling:
      schema = "org.gnome.desktop.interface"
      key = "text-scaling-factor"
      value = 1.25
    linux.gsettings favorites:
      schema = "org.gnome.shell"
      key = "favorite-apps"
      value = ["firefox.desktop", "a \"b\".desktop"]
    linux.gsettings terminalBinding:
      schema = "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding"
      path = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/"
      key = "binding"
      value = "<Ctrl><Alt>t"
    linux.gsettings mouseSpeed:
      schema = "org.gnome.desktop.peripherals.mouse"
      key = "speed"
      value = 0.1
    linux.gsettings magnification:
      schema = "org.gnome.desktop.a11y.magnifier"
      key = "mag-factor"
      value = 2.0
    linux.gsettings touchpadSpeed:
      schema = "org.gnome.desktop.peripherals.touchpad"
      key = "speed"
      value = 1e-05
    linux.gsettings terminalName:
      schema = "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding"
      path = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom1/"
      key = "name"
      value = "Bob's \"quick\" terminal"
    linux.gsettings xkbOptions:
      schema = "org.gnome.desktop.input-sources"
      key = "xkb-options"
      value = []
    linux.gsettings extensions:
      schema = "org.gnome.shell"
      key = "enabled-extensions"
      value = ["dash@example.org", "Bob's@example.org"]
""" & "    linux.gsettings titlebarFont:\n" &
      "      schema = \"org.gnome.desktop.wm.preferences\"\n" &
      "      key = \"titlebar-font\"\n" &
      "      value = \"Sans\tBold \\\\ 11\"\n" & """
    macos.userDefault dockAutohide:
      domain = "com.apple.dock"
      key = "autohide"
      value = true
      restartTarget = "Dock"
    macos.userDefault interfaceStyle:
      domain = "NSGlobalDomain"
      key = "AppleInterfaceStyle"
      value = "Dark"
    macos.userDefault tileSize:
      domain = "com.apple.dock"
      key = "tilesize"
      value = 48
""")
    let desired = parseProfileResources(loadProfile(path),
      SmokeDir / "prefs-home", "smoke-host")
    check desired.resources.len == 16
    let scheme = desired.resources["colorScheme"]
    check scheme.kind == rkLinuxGsettings
    check scheme.gsettingsSchema == "org.gnome.desktop.interface"
    check scheme.gsettingsKey == "color-scheme"
    check scheme.gsettingsPath == ""
    # Each literal is what `gsettings get` prints for a key of the type the
    # value was declared as -- an integer as an `i` key prints it. Once the
    # host's schema has been read, the planner re-spells it for the key's
    # actual type (`typedGsettingsLiteral`, below): the keyboard `delay` is
    # a `u` key, so `250` is written and read back as `uint32 250`.
    check scheme.gsettingsValueLiteral == "'prefer-dark'"
    check scheme.gsettingsValueKind == "string"
    check desired.resources["showSeconds"].gsettingsValueLiteral == "true"
    check desired.resources["showSeconds"].gsettingsValueKind == "bool"
    check desired.resources["repeatDelay"].gsettingsValueLiteral == "250"
    check desired.resources["repeatDelay"].gsettingsValueKind == "int"
    check desired.resources["textScaling"].gsettingsValueLiteral == "1.25"
    check desired.resources["favorites"].gsettingsValueLiteral ==
      "['firefox.desktop', 'a \"b\".desktop']"
    check desired.resources["favorites"].gsettingsValueKind == "strings"
    check desired.resources["textScaling"].gsettingsValueKind == "float"
    let binding = desired.resources["terminalBinding"]
    check binding.gsettingsPath ==
      "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/"
    check binding.gsettingsValueLiteral == "'<Ctrl><Alt>t'"
    # GLib prints a double with 17 significant digits (`%.17g`) and a `.0`
    # when that has no point; a string holding a `'` in double quotes,
    # escaping the quote in use, `\` and control characters; and an empty
    # array with its type. These are the texts `gsettings get` printed for
    # each value under GLib 2.80.
    check desired.resources["mouseSpeed"].gsettingsValueLiteral ==
      "0.10000000000000001"
    check desired.resources["magnification"].gsettingsValueLiteral == "2.0"
    check desired.resources["touchpadSpeed"].gsettingsValueLiteral ==
      "1.0000000000000001e-05"
    check desired.resources["terminalName"].gsettingsValueLiteral ==
      "\"Bob's \\\"quick\\\" terminal\""
    check desired.resources["xkbOptions"].gsettingsValueLiteral == "@as []"
    check desired.resources["extensions"].gsettingsValueLiteral ==
      "['dash@example.org', \"Bob's@example.org\"]"
    check desired.resources["titlebarFont"].gsettingsValueLiteral ==
      "'Sans\\tBold \\\\ 11'"
    let dock = desired.resources["dockAutohide"]
    check dock.kind == rkMacosUserDefault
    check dock.defaultsDomain == "com.apple.dock"
    check dock.defaultsKey == "autohide"
    check dock.defaultsRestartTarget == "Dock"
    # `defaults read` prints a stored boolean as 1 / 0 and a string bare:
    # the declared text canonicalizes to that printout.
    check dock.defaultsValueLiteral == "1"
    let style = desired.resources["interfaceStyle"]
    check style.defaultsRestartTarget == ""
    check style.defaultsValueLiteral == "\"Dark\""
    check canonicalizeDefaultsValue(style.defaultsValueLiteral) ==
      canonicalizeDefaultsValue("Dark")
    check desired.resources["tileSize"].defaultsValueLiteral == "48"

  test "a preference the planner cannot type or address is refused, naming it":
    const head = "    linux.gsettings bad:\n" &
      "      schema = \"org.gnome.desktop.interface\"\n" &
      "      key = \"color-scheme\"\n"
    for (label, attrs, expected) in [
      ("bare word", "      value = prefer-dark\n",
       "has `value = prefer-dark`, which is not a value of a supported type"),
      ("unknown attribute", "      value = \"x\"\n      type = \"s\"\n",
       "unknown attribute `type`"),
      ("relative path", "      path = \"org/x\"\n      value = \"x\"\n",
       "must begin and end with `/`")]:
      let path = preferenceProfile("refused", head & attrs)
      var message = ""
      try:
        discard parseProfileResources(loadProfile(path),
          SmokeDir / "prefs-home", "smoke-host")
      except EUnstructured as e:
        message = e.msg
      checkpoint label & ": " & message
      check expected in message
    let path = preferenceProfile("refused-default",
      "    macos.userDefault bad:\n      domain = \"com.apple.dock\"\n" &
      "      key = \"autohide\"\n      value = yes\n")
    var message = ""
    try:
      discard parseProfileResources(loadProfile(path),
        SmokeDir / "prefs-home", "smoke-host")
    except EUnstructured as e:
      message = e.msg
    checkpoint "user default bare word: " & message
    check "has `value = yes`, which is not a value of a supported type" in
      message

  test "a declared GSettings value is spelled for its key's schema type, or refused":
    # `gsettings range` tells the planner the key's type; the value is then
    # written as `gsettings get` prints that type (each spelling below is
    # what GLib 2.80 printed), so the key reads back exactly as recorded.
    proc spelled(literal, kind, rangePrintout: string): string =
      let typed = typedGsettingsLiteral(literal, kind,
        parseGsettingsRange(rangePrintout))
      if typed.refusal.len > 0: "refused: " & typed.refusal
      else: typed.literal
    for (t, expected) in [("i", "250"), ("u", "uint32 250"),
        ("n", "int16 250"), ("q", "uint16 250"), ("x", "int64 250"),
        ("t", "uint64 250"), ("y", "byte 0xfa"), ("d", "250.0")]:
      check spelled("250", "int", "type " & t) == expected
    check spelled("3000000000", "int", "type u") == "uint32 3000000000"
    check spelled("-5", "int", "type n") == "int16 -5"
    check spelled("5", "int", "type y") == "byte 0x05"
    check spelled("1.1000000000000001", "float", "type d") ==
      "1.1000000000000001"
    check spelled("'dark'", "string", "type s") == "'dark'"
    check spelled("true", "bool", "type b") == "true"
    check spelled("@as []", "strings", "type as") == "@as []"
    check spelled("'dark'", "string", "enum\n'light'\n'dark'\n") == "'dark'"
    check spelled("['beta', \"it's\"]", "strings",
      "flags\n\"it's\"\n'beta'\n") == "['beta', \"it's\"]"
    check spelled("100", "int", "range i 0 100") == "100"
    check spelled("2", "int", "range d 0.5 3.0") == "2.0"
    # What the key cannot take is refused, saying why.
    for (literal, kind, rangePrintout, expected) in [
        ("4294967296", "int", "type u", "4294967296 is outside the range " &
          "of an unsigned 32-bit integer (`u`), 0 to 4294967295"),
        ("2147483648", "int", "type i",
          "outside the range of a 32-bit integer (`i`)"),
        ("-1", "int", "type t", "-1 is outside the range"),
        ("256", "int", "type y", "outside the range of a byte (`y`)"),
        ("1.5", "float", "type u", "the schema gives the key the type " &
          "`u` (an unsigned 32-bit integer), but the profile declares a " &
          "decimal number"),
        ("'soon'", "string", "type u", "but the profile declares a string"),
        ("true", "bool", "type s", "but the profile declares a boolean"),
        ("['a']", "strings", "type s",
          "but the profile declares a list of strings"),
        ("1", "int", "type (ii)", "the type `(ii)`, which a home profile " &
          "cannot declare a value for"),
        ("1", "int", "type ai", "the type `ai`"),
        ("101", "int", "range i 0 100",
          "101 is outside the key's range, 0 to 100"),
        ("0.10000000000000001", "float", "range d 0.5 3.0",
          "is outside the key's range, 0.5 to 3.0"),
        ("'dim'", "string", "enum\n'light'\n'dark'",
          "'dim' is not one of the key's values: 'light', 'dark'"),
        ("['alpha', 'gamma']", "strings", "flags\n'alpha'\n'beta'",
          "'gamma' is not one of the key's flags: 'alpha', 'beta'"),
        ("1", "int", "", "did not say the key's type")]:
      let got = spelled(literal, kind, rangePrintout)
      checkpoint literal & " (" & kind & ") for `" & rangePrintout & "`: " &
        got
      check got.startsWith("refused: ")
      check expected in got
