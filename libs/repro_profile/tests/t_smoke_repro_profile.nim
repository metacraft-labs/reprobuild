## M83 Phase A smoke tests for the `repro_profile` macro library.
## Covers the types, the JSON round-trip, the resource constructors,
## the predicate combinators, and the string helpers (`unindent`,
## `interpolate`). The integration test under `tests/e2e/m83/`
## exercises the full profile-shape macros against real `home.nim`
## fixtures compiled via `nim c -r`.

import std/[tables, unittest]
from std/strutils as su import nil

import repro_profile
import repro_profile/predicates
from repro_profile/strings as profileStrings import nil
from repro_home_intent/predicate as intentPredicate import nil

# ---------------------------------------------------------------------
# JSON encode / decode round-trip.
# ---------------------------------------------------------------------

suite "ProfileIntent JSON round-trip":

  test "empty profile round-trips":
    var p: ProfileIntent
    p.name = "empty"
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.name == "empty"
    check p2.activities.len == 0
    check p2.configOverrides.len == 0
    check p2.hosts.len == 0
    check p2.resources.len == 0

  test "profile with activities + packages round-trips":
    var p: ProfileIntent
    p.name = "with-acts"
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekPackageRef, pkgName: "neovim"),
      ActivityElement(kind: aekPackageRef, pkgName: "tmux"),
    ])
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.name == "with-acts"
    check p2.activities.len == 1
    check p2.activities[0].name == "default"
    check p2.activities[0].body.len == 2
    check p2.activities[0].body[0].kind == aekPackageRef
    check p2.activities[0].body[0].pkgName == "neovim"

  test "when-guard activity element round-trips":
    var p: ProfileIntent
    p.name = "guarded"
    p.activities.add ActivityIntent(name: "default", body: @[
      ActivityElement(kind: aekWhenGuard,
        predicate: PredicateExpr(expr: "windows"),
        guardedBody: @[ActivityElement(kind: aekPackageRef,
          pkgName: "windows-terminal")])
    ])
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.activities[0].body[0].kind == aekWhenGuard
    check p2.activities[0].body[0].predicate.expr == "windows"
    check p2.activities[0].body[0].guardedBody.len == 1
    check p2.activities[0].body[0].guardedBody[0].pkgName ==
      "windows-terminal"

  test "config overrides of all four kinds round-trip":
    var p: ProfileIntent
    p.name = "cfg"
    p.configOverrides.add ConfigOverride(pkg: "git", key: "userName",
      value: strValue("Zahary"))
    p.configOverrides.add ConfigOverride(pkg: "git", key: "depth",
      value: intValue(50))
    p.configOverrides.add ConfigOverride(pkg: "tmux", key: "mouse",
      value: boolValue(true))
    p.configOverrides.add ConfigOverride(pkg: "neovim", key: "theme",
      value: exprValue("if windows: \"dark\" else: \"light\""))
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.configOverrides.len == 4
    check p2.configOverrides[0].value.kind == cvkString
    check p2.configOverrides[0].value.s == "Zahary"
    check p2.configOverrides[1].value.kind == cvkInt
    check p2.configOverrides[1].value.i == 50
    check p2.configOverrides[2].value.kind == cvkBool
    check p2.configOverrides[2].value.b == true
    check p2.configOverrides[3].value.kind == cvkExpr

  test "hosts table round-trips with sorted key order":
    var p: ProfileIntent
    p.name = "hh"
    p.hosts["zeta"] = @["develop"]
    p.hosts["alpha"] = @["default", "develop"]
    let js = emitProfileIntentJson(p)
    # encoder sorts host keys lexicographically
    check su.find(js, "\"alpha\"") < su.find(js, "\"zeta\"")
    let p2 = parseProfileIntentJson(js)
    check p2.hosts["alpha"] == @["default", "develop"]
    check p2.hosts["zeta"] == @["develop"]

  test "resources with mixed field kinds round-trip":
    var p: ProfileIntent
    p.name = "res"
    var fields = initTable[string, FieldValue]()
    fields["name"] = strField("PATH")
    fields["contribute"] = listField(@["/usr/local/bin", "/opt/bin"])
    fields["isPathList"] = boolField(true)
    fields["priority"] = intField(10)
    fields["fallback"] = exprField("if windows: \".\" else: \"\"")
    p.resources.add ResourceIntent(kind: "env.systemVariable",
      address: "env.systemVariable:PATH",
      fields: fields,
      dependsOn: @[ResourceAddress(kind: "fs.userFile",
        name: "~/.profile")])
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.resources.len == 1
    check p2.resources[0].kind == "env.systemVariable"
    check p2.resources[0].address == "env.systemVariable:PATH"
    check p2.resources[0].fields["name"].s == "PATH"
    check p2.resources[0].fields["contribute"].items.len == 2
    check p2.resources[0].fields["isPathList"].b == true
    check p2.resources[0].fields["priority"].i == 10
    check p2.resources[0].fields["fallback"].kind == fvkExpr
    check p2.resources[0].dependsOn.len == 1
    check p2.resources[0].dependsOn[0].kind == "fs.userFile"
    check p2.resources[0].dependsOn[0].name == "~/.profile"

  test "json output is deterministic across runs":
    var p: ProfileIntent
    p.name = "det"
    p.hosts["b"] = @["x"]
    p.hosts["a"] = @["y"]
    let j1 = emitProfileIntentJson(p)
    let j2 = emitProfileIntentJson(p)
    check j1 == j2

  test "json escapes special characters":
    var p: ProfileIntent
    p.name = "esc\"\\\nname"
    let js = emitProfileIntentJson(p)
    let p2 = parseProfileIntentJson(js)
    check p2.name == "esc\"\\\nname"

# ---------------------------------------------------------------------
# Resource constructor templates.
# ---------------------------------------------------------------------

suite "Resource constructors":

  test "envUserPath produces env.userPath kind + fields":
    var target: seq[ResourceIntent] = @[]
    envUserPath(target, entries = "/opt/bin")
    check target.len == 1
    check target[0].kind == "env.userPath"
    check target[0].fields["entries"].s == "/opt/bin"
    check target[0].address == "env.userPath:/opt/bin"

  test "envUserVariable with auto-address":
    var target: seq[ResourceIntent] = @[]
    envUserVariable(target, name = "EDITOR", value = "nvim")
    check target.len == 1
    check target[0].kind == "env.userVariable"
    check target[0].address == "env.userVariable:EDITOR"
    check target[0].fields["name"].s == "EDITOR"
    check target[0].fields["value"].s == "nvim"
    check target[0].fields["valueKind"].s == "string"

  test "fsManagedBlock with explicit address overrides auto-address":
    var target: seq[ResourceIntent] = @[]
    fsManagedBlock(target,
      hostFile = "~/.bashrc", blockId = "repro-managed",
      content = "export FOO=bar",
      address = "fs.managedBlock:bashrc-foo")
    check target.len == 1
    check target[0].address == "fs.managedBlock:bashrc-foo"
    check target[0].fields["blockId"].s == "repro-managed"

  test "shellIntegration":
    var target: seq[ResourceIntent] = @[]
    shellIntegration(target,
      hostFile = "~/.zshrc", blockId = "starship",
      content = "eval $(starship init zsh)")
    check target[0].kind == "shell.integration"

  test "windowsRegistryValueHKCU records kind symbol":
    var target: seq[ResourceIntent] = @[]
    windowsRegistryValueHKCU(target,
      key = "Software\\MyApp",
      name = "Foo",
      kind = dword,
      value = "1")
    check target[0].kind == "windows.registryValueHKCU"
    check target[0].fields["kind"].s == "dword"
    check target[0].fields["value"].s == "1"

  test "windowsStartup":
    var target: seq[ResourceIntent] = @[]
    windowsStartup(target, name = "myapp", command = "C:\\app.exe")
    check target[0].kind == "windows.startup"
    check target[0].fields["command"].s == "C:\\app.exe"

  test "fsUserFile with executable default false":
    var target: seq[ResourceIntent] = @[]
    fsUserFile(target, hostFile = "~/bin/run.sh", content = "echo hi")
    check target[0].kind == "fs.userFile"
    check target[0].fields["mode"].s == "0644"
    check target[0].fields["executable"].b == false

  test "fsUserFile with executable = true":
    var target: seq[ResourceIntent] = @[]
    fsUserFile(target, hostFile = "~/bin/run.sh", content = "echo hi",
      mode = "0755", executable = true)
    check target[0].fields["executable"].b == true
    check target[0].fields["mode"].s == "0755"

  test "windowsOptionalFeature":
    var target: seq[ResourceIntent] = @[]
    windowsOptionalFeature(target, name = "Microsoft-Hyper-V")
    check target[0].kind == "windows.optionalFeature"
    check target[0].fields["enabled"].b == true

  test "windowsCapability":
    var target: seq[ResourceIntent] = @[]
    windowsCapability(target, name = "OpenSSH.Server~~~~0.0.1.0")
    check target[0].kind == "windows.capability"
    check target[0].fields["installed"].b == true

  test "windowsService records start type + state symbols":
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "OpenSSHd",
      startType = Automatic, state = Running)
    check target[0].kind == "windows.service"
    check target[0].fields["startType"].s == "Automatic"
    check target[0].fields["state"].s == "Running"

  test "windowsService Phase B: bare call omits the four new fields":
    # Sentinel test: a stanza that DOESN'T set the Phase B fields
    # produces an intent IDENTICAL to today's. A regression that emits
    # an empty `displayName = ""` (or any of the other three) would
    # break the back-compat invariant.
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running)
    check "displayName" notin target[0].fields
    check "binPath" notin target[0].fields
    check "recoveryActions" notin target[0].fields
    check "recoveryResetSeconds" notin target[0].fields
    # The exact three-field shape stays the same.
    check target[0].fields.len == 3

  test "windowsService Phase B: displayName carries through":
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running,
      displayName = "OpenSSH SSH Server")
    check target[0].fields["displayName"].s == "OpenSSH SSH Server"
    # Only the displayName field is emitted; the other three Phase B
    # fields stay absent (default = "leave unmanaged").
    check "binPath" notin target[0].fields
    check "recoveryActions" notin target[0].fields
    check "recoveryResetSeconds" notin target[0].fields

  test "windowsService Phase B: binPath carries through":
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running,
      binPath = "C:\\Windows\\System32\\OpenSSH\\sshd.exe")
    check target[0].fields["binPath"].s ==
      "C:\\Windows\\System32\\OpenSSH\\sshd.exe"
    check "displayName" notin target[0].fields
    check "recoveryActions" notin target[0].fields
    check "recoveryResetSeconds" notin target[0].fields

  test "windowsService Phase B: recoveryActions encode as action:delay tokens":
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running,
      recoveryActions = @[
        (action: wsraRestart, delayMs: 5000),
        (action: wsraRestart, delayMs: 10000),
        (action: wsraReboot, delayMs: 60000)],
      recoveryResetSeconds = 86400)
    let tokens = target[0].fields["recoveryActions"].items
    check tokens.len == 3
    check tokens[0] == "restart:5000"
    check tokens[1] == "restart:10000"
    check tokens[2] == "reboot:60000"
    check target[0].fields["recoveryResetSeconds"].i == 86400

  test "windowsService Phase B: all four recovery action variants round-trip":
    # Closed-set vocabulary check: every WindowsServiceRecoveryAction
    # enum variant must encode to a known lower-case token AND decode
    # back to the same enum value. A regression here would silently
    # collapse one variant to another's wire form.
    for variant in [wsraNone, wsraRestart, wsraRunCommand, wsraReboot]:
      let tok = recoveryActionToken(variant)
      check isKnownRecoveryActionToken(tok)
      check recoveryActionFromToken(tok) == variant
    # The four canonical tokens are the closed set.
    check recoveryActionToken(wsraNone) == "none"
    check recoveryActionToken(wsraRestart) == "restart"
    check recoveryActionToken(wsraRunCommand) == "runcommand"
    check recoveryActionToken(wsraReboot) == "reboot"

  test "windowsService Phase B: decodeWindowsServiceRecovery rejects malformed":
    # Both the empty action half and the negative-delay half must
    # raise — the decoder is the front-end's closed-set guard.
    expect ValueError:
      discard decodeWindowsServiceRecovery("")
    expect ValueError:
      discard decodeWindowsServiceRecovery("restart")           # no `:`
    expect ValueError:
      discard decodeWindowsServiceRecovery("restart:")          # empty delay
    expect ValueError:
      discard decodeWindowsServiceRecovery(":5000")             # empty action
    expect ValueError:
      discard decodeWindowsServiceRecovery("Restart:5000")      # case-sensitive
    expect ValueError:
      discard decodeWindowsServiceRecovery("nope:5000")         # unknown action
    expect ValueError:
      discard decodeWindowsServiceRecovery("restart:nope")      # non-int
    expect ValueError:
      discard decodeWindowsServiceRecovery("restart:-1")        # negative
    # Positive case (sanity check the same decoder accepts canonical).
    let ok = decodeWindowsServiceRecovery("runcommand:7500")
    check ok.action == wsraRunCommand
    check ok.delayMs == 7500

  test "windowsService Phase B: recoveryResetSeconds = 0 omitted":
    # `0` is the "no reset" sentinel; the template MUST NOT emit the
    # field when it stays at default, matching the back-compat
    # invariant on a profile that doesn't manage the reset window.
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running,
      recoveryResetSeconds = 0)
    check "recoveryResetSeconds" notin target[0].fields

  test "windowsService Phase B: empty recoveryActions seq omitted":
    var target: seq[ResourceIntent] = @[]
    windowsService(target, name = "sshd",
      startType = Automatic, state = Running,
      recoveryActions = @[])
    check "recoveryActions" notin target[0].fields

  test "windowsService Phase B: all four fields together":
    var target: seq[ResourceIntent] = @[]
    windowsService(target,
      name = "actions.runner.metacraft-labs.windows-runner-001",
      startType = Automatic, state = Running,
      displayName = "GitHub Actions Runner (windows-runner-001)",
      binPath = "C:\\actions-runner\\bin\\Runner.Listener.exe",
      recoveryActions = @[
        (action: wsraRestart, delayMs: 5000),
        (action: wsraRestart, delayMs: 10000),
        (action: wsraRunCommand, delayMs: 30000)],
      recoveryResetSeconds = 86400,
      address = "actionsRunnerService")
    check target[0].address == "actionsRunnerService"
    check target[0].fields["displayName"].s ==
      "GitHub Actions Runner (windows-runner-001)"
    check target[0].fields["binPath"].s ==
      "C:\\actions-runner\\bin\\Runner.Listener.exe"
    check target[0].fields["recoveryActions"].items.len == 3
    check target[0].fields["recoveryActions"].items[2] == "runcommand:30000"
    check target[0].fields["recoveryResetSeconds"].i == 86400

  # -----------------------------------------------------------------
  # Windows-System-Resources Phase C: windows.scheduledTask template
  # -----------------------------------------------------------------

  test "windowsScheduledTask onBoot variant: defaults + canonical token":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\WindowsRunner-Env",
      executable = "C:\\actions-runner\\bin\\Runner.Listener.exe",
      schedule = scheduleOnBoot(delaySeconds = 30),
      address = "wstOnBoot")
    check target.len == 1
    check target[0].kind == "windows.scheduledTask"
    check target[0].address == "wstOnBoot"
    check target[0].fields["taskName"].s ==
      "\\Reprobuild\\WindowsRunner-Env"
    check target[0].fields["executable"].s ==
      "C:\\actions-runner\\bin\\Runner.Listener.exe"
    # Default principal SYSTEM; `runWithHighestPrivileges` left at the
    # `none(bool)` sentinel so the template does NOT push the field
    # into the intent map. The text parser and the adapter
    # independently apply the principal-dependent default (`true` for
    # SYSTEM) downstream — exercised end-to-end further below.
    check target[0].fields["runAsUser"].s == "SYSTEM"
    check "runWithHighestPrivileges" notin target[0].fields
    check target[0].fields["enabled"].b == true
    let sched = target[0].fields["schedule"].items
    check sched.len == 1
    check sched[0] == "onBoot:30"
    # Optional fields omitted when at defaults.
    check "arguments" notin target[0].fields
    check "workingDirectory" notin target[0].fields

  test "windowsScheduledTask onLogon variant carries forUser":
    var target: seq[ResourceIntent] = @[]
    # `some(false)` is the explicit-override form: even though the
    # principal-dependent default would already be `false` for a non-
    # SYSTEM principal, passing `some(false)` proves the template emits
    # the field verbatim when the operator opts in.
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\OnLogonHook",
      executable = "C:\\bin\\hook.exe",
      schedule = scheduleOnLogon(forUser = "DOMAIN\\runner"),
      runAsUser = "DOMAIN\\runner",
      runWithHighestPrivileges = some(false))
    check target[0].fields["schedule"].items[0] ==
      "onLogon:DOMAIN\\runner"
    check target[0].fields["runAsUser"].s == "DOMAIN\\runner"
    check target[0].fields["runWithHighestPrivileges"].b == false

  test "windowsScheduledTask onLogon with empty forUser is allowed":
    # Any-user logon trigger.
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\AnyUserLogon",
      executable = "C:\\bin\\anyone.exe",
      schedule = scheduleOnLogon())
    check target[0].fields["schedule"].items[0] == "onLogon:"

  test "windowsScheduledTask once variant carries ISO-8601 stamp":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\OneShot",
      executable = "C:\\bin\\once.exe",
      schedule = scheduleOnce(runAt = "2030-01-01T08:00:00Z"))
    check target[0].fields["schedule"].items[0] ==
      "once:2030-01-01T08:00:00Z"

  test "windowsScheduledTask daily variant carries HH:MM":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\DailyJob",
      executable = "C:\\bin\\daily.exe",
      schedule = scheduleDaily(timeOfDay = "08:30"))
    check target[0].fields["schedule"].items[0] == "daily:08:30"

  test "windowsScheduledTask interval variant: required everyMinutes + optional startAt":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Heartbeat",
      executable = "C:\\bin\\hb.exe",
      schedule = scheduleInterval(everyMinutes = 15,
        startAt = "2030-01-01T00:00:00Z"))
    check target[0].fields["schedule"].items[0] ==
      "interval:15:2030-01-01T00:00:00Z"
    # Empty startAt is legitimate (interval triggers can start
    # immediately).
    var target2: seq[ResourceIntent] = @[]
    windowsScheduledTask(target2,
      taskName = "\\Heartbeat2",
      executable = "C:\\bin\\hb.exe",
      schedule = scheduleInterval(everyMinutes = 5))
    check target2[0].fields["schedule"].items[0] == "interval:5:"

  test "windowsScheduledTask: arguments + workingDirectory emit only when set":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\WithArgs",
      executable = "C:\\bin\\app.exe",
      schedule = scheduleOnBoot(),
      arguments = @["--unattended", "--config", "C:\\config.toml"],
      workingDirectory = "C:\\actions-runner")
    check target[0].fields["arguments"].items.len == 3
    check target[0].fields["arguments"].items[0] == "--unattended"
    check target[0].fields["arguments"].items[1] == "--config"
    check target[0].fields["arguments"].items[2] == "C:\\config.toml"
    check target[0].fields["workingDirectory"].s ==
      "C:\\actions-runner"

  test "windowsScheduledTask address default = windows.scheduledTask:<taskName>":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\Foo",
      executable = "C:\\bin\\foo.exe",
      schedule = scheduleOnBoot())
    check target[0].address ==
      "windows.scheduledTask:\\Reprobuild\\Foo"

  test "windowsScheduledTask: empty taskName rejected at template":
    expect ValueError:
      var target: seq[ResourceIntent] = @[]
      windowsScheduledTask(target,
        taskName = "",
        executable = "C:\\bin\\foo.exe",
        schedule = scheduleOnBoot())

  test "windowsScheduledTask: empty executable rejected at template":
    expect ValueError:
      var target: seq[ResourceIntent] = @[]
      windowsScheduledTask(target,
        taskName = "\\Foo",
        executable = "",
        schedule = scheduleOnBoot())

  # -----------------------------------------------------------------
  # Spec §1.3 schema: `runWithHighestPrivileges` is sentinel-aware.
  # The template's parameter is `Option[bool]`; when the operator
  # leaves it at the `none(bool)` sentinel, the template does NOT
  # emit the field — the text parser and the adapter each apply the
  # principal-dependent default (`true` for SYSTEM, `false`
  # otherwise) independently. The three tests below pin the three
  # corners of that two-axis rule at the template surface; the
  # adapter-side end-to-end paths are pinned in
  # `t_smoke_repro_infra.nim`.
  # -----------------------------------------------------------------

  test "windowsScheduledTask: LOCAL_SERVICE without explicit highest-privileges omits the field (default-false applies downstream)":
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\LocalSvcTask",
      executable = "C:\\bin\\svc.exe",
      schedule = scheduleOnBoot(),
      runAsUser = "LOCAL_SERVICE")
    check target.len == 1
    check target[0].fields["runAsUser"].s == "LOCAL_SERVICE"
    # Field MUST be absent so the downstream principal-dependent
    # default (`false` for a non-SYSTEM principal) applies — the
    # template no longer pre-bakes `true` into the intent.
    check "runWithHighestPrivileges" notin target[0].fields

  test "windowsScheduledTask: SYSTEM without explicit highest-privileges omits the field (default-true applies downstream)":
    # Back-compat sentinel — a bare SYSTEM stanza still ends up with
    # `wstRunWithHighestPrivileges = true` at the apply layer, but the
    # intent map does NOT carry the field; the principal-dependent
    # default fires in the parser and the adapter.
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\SysTask",
      executable = "C:\\bin\\sys.exe",
      schedule = scheduleOnBoot(),
      runAsUser = "SYSTEM")
    check target.len == 1
    check target[0].fields["runAsUser"].s == "SYSTEM"
    check "runWithHighestPrivileges" notin target[0].fields

  test "windowsScheduledTask: SYSTEM with explicit some(false) emits the field verbatim (operator override is captured)":
    # When the operator explicitly disables highest-privileges on the
    # SYSTEM principal the template MUST capture the override in the
    # intent map — otherwise the principal-default would silently flip
    # it back to `true` downstream. This proves the sentinel layer
    # discriminates "explicit some(false)" from "unset".
    var target: seq[ResourceIntent] = @[]
    windowsScheduledTask(target,
      taskName = "\\Reprobuild\\SysOverrideTask",
      executable = "C:\\bin\\sys.exe",
      schedule = scheduleOnBoot(),
      runAsUser = "SYSTEM",
      runWithHighestPrivileges = some(false))
    check target.len == 1
    check target[0].fields["runAsUser"].s == "SYSTEM"
    check "runWithHighestPrivileges" in target[0].fields
    check target[0].fields["runWithHighestPrivileges"].b == false

  test "scheduleOnBoot rejects negative delay":
    expect ValueError:
      discard scheduleOnBoot(delaySeconds = -1)

  test "scheduleOnce rejects malformed ISO-8601":
    expect ValueError:
      discard scheduleOnce(runAt = "not-a-date")
    expect ValueError:
      discard scheduleOnce(runAt = "")
    # Conservative: a stray space in the charset is refused.
    expect ValueError:
      discard scheduleOnce(runAt = "2030-01-01 08:00:00")

  test "scheduleDaily rejects malformed HH:MM":
    expect ValueError:
      discard scheduleDaily(timeOfDay = "25:00")
    expect ValueError:
      discard scheduleDaily(timeOfDay = "08:60")
    expect ValueError:
      discard scheduleDaily(timeOfDay = "8:30")           # missing leading 0
    expect ValueError:
      discard scheduleDaily(timeOfDay = "0830")           # no colon
    expect ValueError:
      discard scheduleDaily(timeOfDay = "")

  test "scheduleInterval rejects non-positive everyMinutes + malformed startAt":
    expect ValueError:
      discard scheduleInterval(everyMinutes = 0)
    expect ValueError:
      discard scheduleInterval(everyMinutes = -5)
    expect ValueError:
      discard scheduleInterval(everyMinutes = 5,
        startAt = "bad-stamp")

  test "ScheduleSpec: all five kinds round-trip via encode/decode":
    # Closed-set vocabulary check: every ScheduleKind variant must
    # encode to a canonical wire token AND decode back to the same
    # spec via structural equality.
    let cases = @[
      ScheduleSpec(kind: sskOnBoot, delaySeconds: 0),
      ScheduleSpec(kind: sskOnBoot, delaySeconds: 60),
      ScheduleSpec(kind: sskOnLogon, forUser: ""),
      ScheduleSpec(kind: sskOnLogon, forUser: "DOMAIN\\runner"),
      ScheduleSpec(kind: sskOnce, runAt: "2030-01-01T08:00:00Z"),
      ScheduleSpec(kind: sskDaily, timeOfDay: "00:00"),
      ScheduleSpec(kind: sskDaily, timeOfDay: "23:59"),
      ScheduleSpec(kind: sskInterval, everyMinutes: 5,
        startAt: ""),
      ScheduleSpec(kind: sskInterval, everyMinutes: 60,
        startAt: "2030-01-01T00:00:00Z")]
    for s in cases:
      let token = encodeScheduleSpec(s)
      let round = decodeScheduleSpec(token)
      check round == s

  test "decodeScheduleSpec rejects every malformed shape":
    # The decoder is the front-end's closed-set guard. Every refusal
    # path must raise ValueError so a downstream surface that calls it
    # gets a fail-closed signal.
    expect ValueError:
      discard decodeScheduleSpec("")                       # empty
    expect ValueError:
      discard decodeScheduleSpec("onBoot")                 # no separator
    expect ValueError:
      discard decodeScheduleSpec(":30")                    # empty kind
    expect ValueError:
      discard decodeScheduleSpec("unknown:30")             # unknown kind
    expect ValueError:
      discard decodeScheduleSpec("ONBOOT:30")              # case-sensitive
    expect ValueError:
      discard decodeScheduleSpec("onBoot:abc")             # non-int
    expect ValueError:
      discard decodeScheduleSpec("onBoot:-5")              # negative
    expect ValueError:
      discard decodeScheduleSpec("once:not-iso")           # bad iso
    expect ValueError:
      discard decodeScheduleSpec("once:")                  # empty iso
    expect ValueError:
      discard decodeScheduleSpec("daily:8:30")             # wrong shape
    expect ValueError:
      discard decodeScheduleSpec("daily:25:00")            # invalid hour
    expect ValueError:
      discard decodeScheduleSpec("interval:0:")            # non-positive
    expect ValueError:
      discard decodeScheduleSpec("interval:abc:")          # non-int
    expect ValueError:
      discard decodeScheduleSpec("interval:5")             # missing startAt sep
    expect ValueError:
      discard decodeScheduleSpec("interval:5:bad")         # bad startAt

  test "isKnownScheduleKindToken: closed set":
    for tok in ["onBoot", "onLogon", "once", "daily", "interval"]:
      check isKnownScheduleKindToken(tok)
    for bad in ["", "OnBoot", "onboot", "weekly", "monthly", "rest"]:
      check not isKnownScheduleKindToken(bad)

  test "windowsFirewallRule records firewall rule fields":
    var target: seq[ResourceIntent] = @[]
    windowsFirewallRule(target,
      name = "OpenSSH-Server-In-TCP",
      protocol = "TCP",
      direction = "Inbound",
      action = "Allow",
      displayName = "OpenSSH Server (sshd)",
      localPort = "22",
      enabled = true,
      address = "opensshFirewallRule")
    check target.len == 1
    check target[0].kind == "windows.firewallRule"
    check target[0].address == "opensshFirewallRule"
    check target[0].fields["name"].s == "OpenSSH-Server-In-TCP"
    check target[0].fields["displayName"].s == "OpenSSH Server (sshd)"
    check target[0].fields["protocol"].s == "TCP"
    check target[0].fields["direction"].s == "Inbound"
    check target[0].fields["action"].s == "Allow"
    check target[0].fields["localPort"].s == "22"
    check target[0].fields["enabled"].b == true

  test "windowsFirewallRule defaults displayName / localPort / enabled":
    var target: seq[ResourceIntent] = @[]
    windowsFirewallRule(target,
      name = "Bare-Rule",
      protocol = "UDP",
      direction = "Outbound",
      action = "Block")
    check target.len == 1
    check target[0].fields["displayName"].s == ""
    check target[0].fields["localPort"].s == "Any"
    check target[0].fields["enabled"].b == true

  test "windowsAcl records ACL fields":
    var target: seq[ResourceIntent] = @[]
    windowsAcl(target,
      path = "C:\\Users\\Zahary\\.ssh",
      accessControlEntries = @[
        "BUILTIN\\Administrators:(OI)(CI)(F)",
        "NT AUTHORITY\\SYSTEM:(OI)(CI)(F)",
        "Zahary:(OI)(CI)(F)"],
      owner = "BUILTIN\\Administrators",
      inheritanceMode = "disabled-replace",
      address = "userSshDirectoryAcl")
    check target.len == 1
    check target[0].kind == "windows.acl"
    check target[0].address == "userSshDirectoryAcl"
    check target[0].fields["path"].s == "C:\\Users\\Zahary\\.ssh"
    check target[0].fields["owner"].s == "BUILTIN\\Administrators"
    check target[0].fields["inheritanceMode"].s == "disabled-replace"
    check target[0].fields["accessControlEntries"].items.len == 3
    check target[0].fields["accessControlEntries"].items[2] ==
      "Zahary:(OI)(CI)(F)"

  test "windowsAcl defaults owner / inheritanceMode":
    var target: seq[ResourceIntent] = @[]
    windowsAcl(target,
      path = "C:\\foo",
      accessControlEntries = @["Users:(F)"])
    check target.len == 1
    check target[0].fields["owner"].s == ""
    check target[0].fields["inheritanceMode"].s == "enabled"

  test "osTimezone records the IANA tz under the tz field":
    var target: seq[ResourceIntent] = @[]
    osTimezone(target,
      tz = "Europe/Sofia",
      address = "userTimezone")
    check target.len == 1
    check target[0].kind == "os.timezone"
    check target[0].address == "userTimezone"
    check target[0].fields["tz"].s == "Europe/Sofia"

  test "osTimezone auto-addresses from the tz value when address is empty":
    var target: seq[ResourceIntent] = @[]
    osTimezone(target, tz = "America/Los_Angeles")
    check target.len == 1
    check target[0].address == "os.timezone:America/Los_Angeles"

  test "osHostname records the hostname under the hostname field":
    var target: seq[ResourceIntent] = @[]
    osHostname(target,
      hostname = "MyDevBox",
      address = "userHostname")
    check target.len == 1
    check target[0].kind == "os.hostname"
    check target[0].address == "userHostname"
    check target[0].fields["hostname"].s == "MyDevBox"

  test "osHostname auto-addresses from the hostname value when address is empty":
    var target: seq[ResourceIntent] = @[]
    osHostname(target, hostname = "MyDevBox")
    check target.len == 1
    check target[0].address == "os.hostname:MyDevBox"

  test "vscodeExtension records the extensions list and removeUnknown flag":
    var target: seq[ResourceIntent] = @[]
    vscodeExtension(target,
      extensions = @["vscodevim.vim", "ms-python.python"],
      removeUnknown = false,
      address = "vscodeExtensions")
    check target.len == 1
    check target[0].kind == "vscode.extension"
    check target[0].address == "vscodeExtensions"
    check target[0].fields["extensions"].items == @[
      "vscodevim.vim", "ms-python.python"]
    check target[0].fields["removeUnknown"].b == false

  test "vscodeExtension defaults removeUnknown to false":
    var target: seq[ResourceIntent] = @[]
    vscodeExtension(target,
      extensions = @["vscodevim.vim"])
    check target.len == 1
    check target[0].fields["removeUnknown"].b == false

  test "linuxSysctl records key / value / filename":
    var target: seq[ResourceIntent] = @[]
    linuxSysctl(target,
      key = "kernel.perf_event_paranoid",
      value = "1",
      filename = "10-perf.conf",
      address = "tune-perf")
    check target.len == 1
    check target[0].kind == "linux.sysctl"
    check target[0].address == "tune-perf"
    check target[0].fields["key"].s == "kernel.perf_event_paranoid"
    check target[0].fields["value"].s == "1"
    check target[0].fields["filename"].s == "10-perf.conf"

  test "linuxSysctl auto-addresses from the key when address is empty":
    var target: seq[ResourceIntent] = @[]
    linuxSysctl(target,
      key = "kernel.perf_event_paranoid",
      value = "1")
    check target.len == 1
    check target[0].address == "linux.sysctl:kernel.perf_event_paranoid"
    check target[0].fields["filename"].s == ""

  test "linuxUdevRule records name / content":
    var target: seq[ResourceIntent] = @[]
    linuxUdevRule(target,
      name = "99-my.rules",
      content = "KERNEL==\"event*\", MODE=\"0666\"\n",
      address = "my-udev-rule")
    check target.len == 1
    check target[0].kind == "linux.udevRule"
    check target[0].address == "my-udev-rule"
    check target[0].fields["name"].s == "99-my.rules"
    check target[0].fields["content"].s ==
      "KERNEL==\"event*\", MODE=\"0666\"\n"

  test "linuxUdevRule auto-addresses from the name when address is empty":
    var target: seq[ResourceIntent] = @[]
    linuxUdevRule(target,
      name = "99-my.rules",
      content = "x")
    check target.len == 1
    check target[0].address == "linux.udevRule:99-my.rules"

  test "linuxPolkitRule records name / content":
    var target: seq[ResourceIntent] = @[]
    linuxPolkitRule(target,
      name = "50-wheel.rules",
      content = "polkit.addRule(function() { return null; });\n",
      address = "wheel-admin")
    check target.len == 1
    check target[0].kind == "linux.polkitRule"
    check target[0].address == "wheel-admin"
    check target[0].fields["name"].s == "50-wheel.rules"
    check target[0].fields["content"].s ==
      "polkit.addRule(function() { return null; });\n"

  test "linuxPolkitRule auto-addresses from the name when address is empty":
    var target: seq[ResourceIntent] = @[]
    linuxPolkitRule(target,
      name = "50-my.rules",
      content = "x")
    check target.len == 1
    check target[0].address == "linux.polkitRule:50-my.rules"

  test "linuxTmpfilesRule records name / content / applyNow":
    var target: seq[ResourceIntent] = @[]
    linuxTmpfilesRule(target,
      name = "repro-cache.conf",
      content = "d /var/cache/repro 0755 root root - -\n",
      applyNow = false,
      address = "repro-cache")
    check target.len == 1
    check target[0].kind == "linux.tmpfilesRule"
    check target[0].address == "repro-cache"
    check target[0].fields["name"].s == "repro-cache.conf"
    check target[0].fields["content"].s ==
      "d /var/cache/repro 0755 root root - -\n"
    check target[0].fields["applyNow"].b == false

  test "linuxTmpfilesRule defaults applyNow to true and auto-addresses":
    var target: seq[ResourceIntent] = @[]
    linuxTmpfilesRule(target,
      name = "x.conf",
      content = "d /run/x 0755 root root - -")
    check target.len == 1
    check target[0].fields["applyNow"].b == true
    check target[0].address == "linux.tmpfilesRule:x.conf"

  test "linuxSudoersRule records name / content":
    var target: seq[ResourceIntent] = @[]
    linuxSudoersRule(target,
      name = "wheel-extra",
      content = "%wheel ALL=(ALL) NOPASSWD: /usr/bin/systemctl\n",
      address = "wheel-extra")
    check target.len == 1
    check target[0].kind == "linux.sudoersRule"
    check target[0].address == "wheel-extra"
    check target[0].fields["name"].s == "wheel-extra"
    check target[0].fields["content"].s ==
      "%wheel ALL=(ALL) NOPASSWD: /usr/bin/systemctl\n"

  test "linuxSudoersRule auto-addresses from the name when address is empty":
    var target: seq[ResourceIntent] = @[]
    linuxSudoersRule(target,
      name = "wheel-extra",
      content = "x")
    check target.len == 1
    check target[0].address == "linux.sudoersRule:wheel-extra"

  test "passwdGroup records name / gid / members":
    var target: seq[ResourceIntent] = @[]
    passwdGroup(target,
      name = "docker",
      gid = "998",
      members = @["alice", "bob"],
      address = "docker")
    check target.len == 1
    check target[0].kind == "passwd.group"
    check target[0].address == "docker"
    check target[0].fields["name"].s == "docker"
    check target[0].fields["gid"].s == "998"
    check target[0].fields["members"].items == @["alice", "bob"]

  test "passwdGroup auto-addresses from the name when address is empty":
    var target: seq[ResourceIntent] = @[]
    passwdGroup(target,
      name = "developers")
    check target.len == 1
    check target[0].address == "passwd.group:developers"
    # The optional `gid` / `members` fields are omitted entirely when
    # the caller left them at the defaults, keeping the intent minimal.
    check "gid" notin target[0].fields
    check "members" notin target[0].fields

  test "linuxNixDaemonSetting records key / value / filename":
    var target: seq[ResourceIntent] = @[]
    linuxNixDaemonSetting(target,
      key = "experimental-features",
      value = "nix-command flakes",
      filename = "10-flakes.conf",
      address = "ef")
    check target.len == 1
    check target[0].kind == "linux.nixDaemonSetting"
    check target[0].address == "ef"
    check target[0].fields["key"].s == "experimental-features"
    check target[0].fields["value"].s == "nix-command flakes"
    check target[0].fields["filename"].s == "10-flakes.conf"

  test "linuxNixDaemonSetting auto-addresses from the key when address empty":
    var target: seq[ResourceIntent] = @[]
    linuxNixDaemonSetting(target,
      key = "experimental-features",
      value = "nix-command")
    check target.len == 1
    check target[0].address ==
      "linux.nixDaemonSetting:experimental-features"

  test "systemdSystemTimer records name / content / enabled / state":
    var target: seq[ResourceIntent] = @[]
    systemdSystemTimer(target,
      name = "zfs-scrub.timer",
      content = "[Unit]\n[Timer]\nOnCalendar=weekly\n",
      enabled = true,
      state = "Running",
      address = "zfs-scrub.timer")
    check target.len == 1
    check target[0].kind == "systemd.systemTimer"
    check target[0].address == "zfs-scrub.timer"
    check target[0].fields["name"].s == "zfs-scrub.timer"
    check target[0].fields["enabled"].b == true
    check target[0].fields["state"].s == "Running"

  test "systemdSystemTimer auto-addresses from the name when address empty":
    var target: seq[ResourceIntent] = @[]
    systemdSystemTimer(target,
      name = "zfs-scrub.timer",
      content = "x")
    check target.len == 1
    check target[0].address == "systemd.systemTimer:zfs-scrub.timer"

  test "linuxFirewallRule records chain / name / protocol / port / action":
    var target: seq[ResourceIntent] = @[]
    linuxFirewallRule(target,
      chain = "inet filter input",
      name = "openssh",
      protocol = "tcp",
      action = "accept",
      direction = "inbound",
      localPort = "22",
      address = "openssh")
    check target.len == 1
    check target[0].kind == "linux.firewallRule"
    check target[0].address == "openssh"
    check target[0].fields["chain"].s == "inet filter input"
    check target[0].fields["name"].s == "openssh"
    check target[0].fields["protocol"].s == "tcp"
    check target[0].fields["direction"].s == "inbound"
    check target[0].fields["localPort"].s == "22"
    check target[0].fields["action"].s == "accept"

  test "linuxFirewallRule auto-addresses from the name when address empty":
    var target: seq[ResourceIntent] = @[]
    linuxFirewallRule(target,
      chain = "inet filter input",
      name = "openssh",
      protocol = "tcp",
      action = "accept",
      localPort = "22")
    check target.len == 1
    check target[0].address == "linux.firewallRule:openssh"

  test "windowsRegistryValueHKLM":
    var target: seq[ResourceIntent] = @[]
    windowsRegistryValueHKLM(target,
      key = "SYSTEM\\CurrentControlSet",
      name = "Foo",
      kind = string,
      value = "bar")
    check target[0].kind == "windows.registryValueHKLM"

  test "windowsVsInstaller":
    var target: seq[ResourceIntent] = @[]
    windowsVsInstaller(target,
      workloads = @["Microsoft.VisualStudio.Workload.NativeDesktop"],
      version = "17")
    check target[0].kind == "windows.vsInstaller"
    check target[0].fields["workloads"].items.len == 1

  test "macosSystemDefault":
    var target: seq[ResourceIntent] = @[]
    macosSystemDefault(target,
      domain = "NSGlobalDomain",
      key = "ApplePressAndHoldEnabled",
      value = "false",
      kind = bool)
    check target[0].kind == "macos.systemDefault"
    # Internal field name aligns with the adapter (adapter_system.nim
    # reads "type") + the text-format emitter (emits `type = "..."`).
    # The user-facing constructor parameter remains `kind`.
    check target[0].fields["type"].s == "bool"

  test "macosSystemDefault: dotted-attribute key passes through verbatim":
    ## Regression for Dotfiles-Migration-Completion N3. Nix attribute paths
    ## like `NSGlobalDomain."com.apple.swipescrolldirection"` lower to a
    ## bare string `key`; the period is just a character, no escapes
    ## required. Confirms the field-store preserves the dotted form so
    ## downstream `defaults write NSGlobalDomain com.apple.swipescrolldirection`
    ## receives the exact bytes the author wrote.
    var target: seq[ResourceIntent] = @[]
    macosSystemDefault(target,
      domain = "NSGlobalDomain",
      key = "com.apple.swipescrolldirection",
      value = "false",
      kind = bool)
    check target[0].kind == "macos.systemDefault"
    check target[0].fields["domain"].s == "NSGlobalDomain"
    check target[0].fields["key"].s == "com.apple.swipescrolldirection"
    check target[0].fields["value"].s == "false"
    check target[0].fields["type"].s == "bool"
    # Auto-address must also preserve the dotted key without mangling.
    check target[0].address ==
      "macos.systemDefault:NSGlobalDomain:com.apple.swipescrolldirection"

  test "systemdSystemUnit":
    var target: seq[ResourceIntent] = @[]
    systemdSystemUnit(target, name = "myunit.service",
      content = "[Unit]\nDescription=test",
      enabled = true)
    check target[0].kind == "systemd.systemUnit"
    check target[0].fields["enabled"].b == true

  test "launchdSystemDaemon":
    var target: seq[ResourceIntent] = @[]
    launchdSystemDaemon(target, label = "com.example.myd",
      programArgs = @["/usr/local/bin/myd", "--foreground"])
    check target[0].kind == "launchd.systemDaemon"
    check target[0].fields["programArgs"].items.len == 2

  test "M83 step 4b: systemdUserUnit records every field":
    var target: seq[ResourceIntent] = @[]
    systemdUserUnit(target,
      name = "gpg-agent.service",
      content = "[Unit]\nDescription=gpg-agent\n[Service]\nExecStart=/usr/bin/gpg-agent --daemon\n",
      enabled = true,
      state = "Running")
    check target.len == 1
    check target[0].kind == "systemd.userUnit"
    check target[0].address == "systemd.userUnit:gpg-agent.service"
    check target[0].fields["name"].s == "gpg-agent.service"
    check target[0].fields["enabled"].b == true
    check target[0].fields["state"].s == "Running"

  test "M83 step 4b: systemdUserUnit defaults state=Running, enabled=true":
    var target: seq[ResourceIntent] = @[]
    systemdUserUnit(target, name = "x.service", content = "[Unit]\n")
    check target[0].fields["enabled"].b == true
    check target[0].fields["state"].s == "Running"

  test "M83 step 4b: systemdUserUnit honours explicit address":
    var target: seq[ResourceIntent] = @[]
    systemdUserUnit(target,
      name = "x.service",
      content = "",
      address = "gpg-agent-user-service")
    check target[0].address == "gpg-agent-user-service"

  test "M83 step 4b: launchdUserAgent records every field":
    var target: seq[ResourceIntent] = @[]
    launchdUserAgent(target,
      label = "org.hammerspoon.Hammerspoon",
      programArgs = @["/Applications/Hammerspoon.app/Contents/MacOS/Hammerspoon"],
      runAtLoad = true,
      keepAlive = true)
    check target.len == 1
    check target[0].kind == "launchd.userAgent"
    check target[0].address ==
      "launchd.userAgent:org.hammerspoon.Hammerspoon"
    check target[0].fields["label"].s == "org.hammerspoon.Hammerspoon"
    check target[0].fields["programArgs"].items.len == 1
    check target[0].fields["runAtLoad"].b == true
    check target[0].fields["keepAlive"].b == true

  test "M83 step 4b: launchdUserAgent defaults runAtLoad=true, keepAlive=false":
    var target: seq[ResourceIntent] = @[]
    launchdUserAgent(target,
      label = "com.example.transient",
      programArgs = @["/bin/true"])
    check target[0].fields["runAtLoad"].b == true
    check target[0].fields["keepAlive"].b == false

  test "M83 step 4b: launchdUserAgent dependsOn parses into ResourceAddress":
    var target: seq[ResourceIntent] = @[]
    launchdUserAgent(target,
      label = "com.example.x",
      programArgs = @["/bin/true"],
      dependsOn = @["fs.userFile:~/.config/foo"])
    check target[0].dependsOn.len == 1
    check target[0].dependsOn[0].kind == "fs.userFile"
    check target[0].dependsOn[0].name == "~/.config/foo"

  test "M83 step 7: linuxDconfKey records key + value":
    var target: seq[ResourceIntent] = @[]
    linuxDconfKey(target,
      key = "/org/gnome/desktop/interface/color-scheme",
      value = "'prefer-dark'")
    check target.len == 1
    check target[0].kind == "linux.dconfKey"
    check target[0].address ==
      "linux.dconfKey:/org/gnome/desktop/interface/color-scheme"
    check target[0].fields["key"].s ==
      "/org/gnome/desktop/interface/color-scheme"
    check target[0].fields["value"].s == "'prefer-dark'"

  test "M83 step 7: linuxDconfKey honours explicit address":
    var target: seq[ResourceIntent] = @[]
    linuxDconfKey(target,
      key = "/org/gnome/desktop/interface/color-scheme",
      value = "'prefer-dark'",
      address = "gnome-color-scheme")
    check target[0].address == "gnome-color-scheme"

  test "M83 step 7: linuxDconfKey dependsOn parses into ResourceAddress":
    var target: seq[ResourceIntent] = @[]
    linuxDconfKey(target,
      key = "/org/gnome/desktop/interface/color-scheme",
      value = "'prefer-dark'",
      dependsOn = @["env.userVariable:GTK_THEME"])
    check target[0].dependsOn.len == 1
    check target[0].dependsOn[0].kind == "env.userVariable"
    check target[0].dependsOn[0].name == "GTK_THEME"

  test "M83 step 7: linuxKdeConfigKey records every field":
    var target: seq[ResourceIntent] = @[]
    linuxKdeConfigKey(target,
      file = "kdeglobals",
      group = "General",
      key = "ColorScheme",
      value = "BreezeDark")
    check target.len == 1
    check target[0].kind == "linux.kdeConfigKey"
    check target[0].address ==
      "linux.kdeConfigKey:kdeglobals:General:ColorScheme"
    check target[0].fields["file"].s == "kdeglobals"
    check target[0].fields["group"].s == "General"
    check target[0].fields["key"].s == "ColorScheme"
    check target[0].fields["value"].s == "BreezeDark"
    check target[0].fields["kdeVersion"].i == 6

  test "M83 step 7: linuxKdeConfigKey defaults kdeVersion=6":
    var target: seq[ResourceIntent] = @[]
    linuxKdeConfigKey(target,
      file = "kdeglobals", group = "General",
      key = "K", value = "v")
    check target[0].fields["kdeVersion"].i == 6

  test "M83 step 7: linuxKdeConfigKey honours kdeVersion=5":
    var target: seq[ResourceIntent] = @[]
    linuxKdeConfigKey(target,
      file = "kdeglobals", group = "General",
      key = "K", value = "v",
      kdeVersion = 5)
    check target[0].fields["kdeVersion"].i == 5

  test "M83 step 7: linuxKdeConfigKey honours explicit address":
    var target: seq[ResourceIntent] = @[]
    linuxKdeConfigKey(target,
      file = "kdeglobals", group = "General",
      key = "K", value = "v",
      address = "kde-color-scheme")
    check target[0].address == "kde-color-scheme"

  test "M83 step 7: linuxKdeConfigKey dependsOn parses into ResourceAddress":
    var target: seq[ResourceIntent] = @[]
    linuxKdeConfigKey(target,
      file = "kdeglobals", group = "General",
      key = "K", value = "v",
      dependsOn = @["linux.dconfKey:/org/gnome/x"])
    check target[0].dependsOn.len == 1
    check target[0].dependsOn[0].kind == "linux.dconfKey"
    check target[0].dependsOn[0].name == "/org/gnome/x"

  test "linuxGsettings records the value with the type it was given":
    var target: seq[ResourceIntent] = @[]
    linuxGsettings(target, schema = "org.gnome.desktop.interface",
      key = "color-scheme", value = "prefer-dark")
    linuxGsettings(target, schema = "org.gnome.desktop.interface",
      key = "clock-show-seconds", value = true)
    linuxGsettings(target, schema = "org.gnome.desktop.peripherals.keyboard",
      key = "delay", value = 250)
    linuxGsettings(target, schema = "org.gnome.desktop.interface",
      key = "text-scaling-factor", value = 1.25)
    linuxGsettings(target, schema = "org.gnome.shell",
      key = "favorite-apps", value = @["firefox.desktop", "a \"b\".desktop"])
    linuxGsettings(target,
      schema = "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding",
      path = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/",
      key = "binding", value = "<Ctrl><Alt>t",
      dependsOn = @["linux.dconfKey:/org/gnome/x"])
    check target.len == 6
    check target[0].kind == "linux.gsettings"
    check target[0].address ==
      "linux.gsettings:org.gnome.desktop.interface:color-scheme"
    check target[0].fields["schema"].s == "org.gnome.desktop.interface"
    check target[0].fields["key"].s == "color-scheme"
    check target[0].fields["value"].kind == fvkString
    check target[0].fields["value"].s == "prefer-dark"
    check "path" notin target[0].fields
    check target[1].fields["value"].kind == fvkBool
    check target[1].fields["value"].b == true
    check target[2].fields["value"].kind == fvkInt
    check target[2].fields["value"].i == 250
    # No float or ordered-list kind in `FieldValue`: both travel as the
    # literal the home planner reads back.
    check target[3].fields["value"].kind == fvkExpr
    check target[3].fields["value"].expr == "1.25"
    check target[4].fields["value"].kind == fvkExpr
    check target[4].fields["value"].expr ==
      "[\"firefox.desktop\", \"a \\\"b\\\".desktop\"]"
    # A relocatable schema's path is part of the identity.
    check target[5].fields["path"].s ==
      "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/"
    check target[5].address == "linux.gsettings:" &
      "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding:" &
      "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/custom0/:" &
      "binding"
    check target[5].dependsOn.len == 1
    check target[5].dependsOn[0].kind == "linux.dconfKey"

  test "macosUserDefault records the value's type and the restart target":
    var target: seq[ResourceIntent] = @[]
    macosUserDefault(target, domain = "com.apple.dock", key = "autohide",
      value = true, restartTarget = "Dock")
    macosUserDefault(target, domain = "NSGlobalDomain",
      key = "AppleInterfaceStyle", value = "Dark")
    macosUserDefault(target, domain = "com.apple.dock", key = "tilesize",
      value = 48, address = "dockTileSize")
    check target.len == 3
    check target[0].kind == "macos.userDefault"
    check target[0].address == "macos.userDefault:com.apple.dock:autohide"
    check target[0].fields["domain"].s == "com.apple.dock"
    check target[0].fields["key"].s == "autohide"
    check target[0].fields["value"].kind == fvkBool
    check target[0].fields["value"].b == true
    check target[0].fields["restartTarget"].s == "Dock"
    check target[1].fields["value"].kind == fvkString
    check target[1].fields["value"].s == "Dark"
    check "restartTarget" notin target[1].fields
    check target[2].address == "dockTileSize"
    check target[2].fields["value"].kind == fvkInt
    check target[2].fields["value"].i == 48

  test "fsSystemFile":
    var target: seq[ResourceIntent] = @[]
    fsSystemFile(target, path = "/etc/hosts.d/local",
      content = "127.0.0.1 dev")
    check target[0].kind == "fs.systemFile"
    # `mode`, `group` and `form` are emitted only when declared: an
    # undeclared mode keeps the replaced file's bits (else 0644) and
    # leaves the intent as it was before the fields existed.
    check "mode" notin target[0].fields
    check "group" notin target[0].fields
    check "form" notin target[0].fields
    # The three external-source fields stay absent in the inline-
    # content shape: this is the backward-compat guarantee.
    check "sourceUrl" notin target[0].fields
    check "sha256" notin target[0].fields
    check "sourceLocal" notin target[0].fields

  test "fsSystemFile sourceUrl + sha256":
    var target: seq[ResourceIntent] = @[]
    fsSystemFile(target,
      path = "C:\\actions-runner-cache\\actions-runner-win-x64.zip",
      sourceUrl = "https://github.com/actions/runner/releases/download/" &
                  "v2.335.1/actions-runner-win-x64-2.335.1.zip",
      sha256 = "0123456789abcdef0123456789abcdef" &
               "0123456789abcdef0123456789abcdef",
      address = "actionsRunnerZip")
    check target.len == 1
    check target[0].kind == "fs.systemFile"
    check su.startsWith(target[0].fields["sourceUrl"].s, "https://")
    check target[0].fields["sha256"].s.len == 64
    check "sourceLocal" notin target[0].fields
    # `content` is still emitted (carries the empty string — the
    # template always pushes the inline-content field for stable
    # codec shape); the load-bearing fact is that it is empty.
    check target[0].fields["content"].s == ""

  test "fsSystemFile sourceLocal":
    var target: seq[ResourceIntent] = @[]
    fsSystemFile(target,
      path = "/etc/myapp/config.toml",
      sourceLocal = "/home/zah/profiles/myapp.toml",
      address = "myappConfig")
    check target.len == 1
    check target[0].fields["sourceLocal"].s == "/home/zah/profiles/myapp.toml"
    check "sourceUrl" notin target[0].fields
    check "sha256" notin target[0].fields
    check target[0].fields["content"].s == ""

  test "fsSystemFile rejects both content and sourceUrl":
    var target: seq[ResourceIntent] = @[]
    expect ValueError:
      fsSystemFile(target,
        path = "/etc/myapp/config.toml",
        content = "x = 1",
        sourceUrl = "https://example.com/c.toml",
        sha256 = "0123456789abcdef0123456789abcdef" &
                 "0123456789abcdef0123456789abcdef")
    check target.len == 0

  test "fsSystemFile rejects both content and sourceLocal":
    var target: seq[ResourceIntent] = @[]
    expect ValueError:
      fsSystemFile(target,
        path = "/etc/myapp/config.toml",
        content = "x = 1",
        sourceLocal = "/home/zah/profiles/myapp.toml")
    check target.len == 0

  test "fsSystemFile rejects sourceUrl without sha256":
    var target: seq[ResourceIntent] = @[]
    expect ValueError:
      fsSystemFile(target,
        path = "/etc/myapp/config.toml",
        sourceUrl = "https://example.com/c.toml")
    check target.len == 0

  test "fsSystemFile rejects sha256 without sourceUrl":
    var target: seq[ResourceIntent] = @[]
    expect ValueError:
      fsSystemFile(target,
        path = "/etc/myapp/config.toml",
        sha256 = "0123456789abcdef0123456789abcdef" &
                 "0123456789abcdef0123456789abcdef")
    check target.len == 0

  test "fsSystemDirectory without acl":
    var target: seq[ResourceIntent] = @[]
    fsSystemDirectory(target, path = "/etc/myapp.d",
      address = "myappDir")
    check target.len == 1
    check target[0].kind == "fs.systemDirectory"
    check target[0].fields["path"].s == "/etc/myapp.d"
    check "aclEntries" notin target[0].fields
    check "aclOwner" notin target[0].fields
    check "aclInheritance" notin target[0].fields
    check target[0].address == "myappDir"

  test "fsSystemDirectory with inline ntfsAcl":
    var target: seq[ResourceIntent] = @[]
    fsSystemDirectory(target,
      path = "C:\\actions-runner-tokens",
      acl = ntfsAcl(
        owner = "SYSTEM",
        entries = [
          aclEntry(principal = "SYSTEM", rights = FullControl,
                   `type` = Allow),
          aclEntry(principal = "BUILTIN\\Administrators",
                   rights = FullControl, `type` = Allow),
          aclEntry(principal = "NetworkService",
                   rights = ReadAndExecute, `type` = Allow)
        ],
        inheritance = ProtectedClearInherited),
      address = "runnerTokenDir")
    check target.len == 1
    check target[0].kind == "fs.systemDirectory"
    check target[0].fields["path"].s == "C:\\actions-runner-tokens"
    check target[0].fields["aclOwner"].s == "SYSTEM"
    check target[0].fields["aclInheritance"].s ==
      "protected-clear-inherited"
    check target[0].fields["aclEntries"].items.len == 3
    check target[0].fields["aclEntries"].items[0] == "SYSTEM:(F)"
    check target[0].fields["aclEntries"].items[1] ==
      "BUILTIN\\Administrators:(F)"
    check target[0].fields["aclEntries"].items[2] ==
      "NetworkService:(RX)"
    check target[0].address == "runnerTokenDir"

  test "aclEntry deny direction":
    # The driver pivots on the leading `D,` marker in the ACE spec.
    let e = aclEntry(principal = "Guests", rights = Write,
                     `type` = Deny)
    check e == "Guests:(D,W)"

  test "fsSystemDirectory with deny ACE rides through the field table":
    # Windows-System-Resources Phase D: profile-side coverage of the
    # Deny direction. The ACE string in `aclEntries` carries the
    # `:(D,...)` marker the driver's pure splitter pivots on.
    var target: seq[ResourceIntent] = @[]
    fsSystemDirectory(target,
      path = "C:\\actions-runner-tokens",
      acl = ntfsAcl(
        owner = "SYSTEM",
        entries = [
          aclEntry(principal = "SYSTEM", rights = FullControl),
          aclEntry(principal = "Guests", rights = Write,
                   `type` = Deny)],
        inheritance = DisabledReplace),
      address = "runnerTokenDirDeny")
    check target.len == 1
    check target[0].fields["aclOwner"].s == "SYSTEM"
    check target[0].fields["aclInheritance"].s == "disabled-replace"
    check target[0].fields["aclEntries"].items.len == 2
    check target[0].fields["aclEntries"].items[0] == "SYSTEM:(F)"
    check target[0].fields["aclEntries"].items[1] == "Guests:(D,W)"

  test "fsSystemDirectory inheritance closed set exercises every variant":
    # Windows-System-Resources Phase D: defence-in-depth — the
    # template lowers each `AclInheritance` enum value to the exact
    # string vocabulary the codec validator + the driver's
    # `renderIcaclsInheritanceCommandArgs` switch on.
    for (inheritance, expected) in @[
      (Enabled, "enabled"),
      (DisabledReplace, "disabled-replace"),
      (DisabledConvert, "disabled-convert"),
      (ProtectedClearInherited, "protected-clear-inherited")]:
      var target: seq[ResourceIntent] = @[]
      fsSystemDirectory(target,
        path = "C:\\actions-runner-tokens",
        acl = ntfsAcl(
          owner = "SYSTEM",
          entries = [aclEntry(principal = "SYSTEM",
                              rights = FullControl)],
          inheritance = inheritance),
        address = "runnerTokenDirInh-" & $inheritance)
      check target.len == 1
      check target[0].fields["aclInheritance"].s == expected

  test "fsSystemDirectory omits acl fields when acl.present == false":
    # Back-compat assertion: a profile that uses the default acl
    # parameter MUST NOT emit `aclOwner` / `aclEntries` /
    # `aclInheritance` fields. The codec's back-compat sentinel
    # depends on this — see the t_smoke_repro_infra round-trip.
    var target: seq[ResourceIntent] = @[]
    fsSystemDirectory(target, path = "/etc/myapp.d",
      address = "myappBare")
    check target.len == 1
    check "aclOwner" notin target[0].fields
    check "aclEntries" notin target[0].fields
    check "aclInheritance" notin target[0].fields

  test "ntfsAcl owner can be empty (leave ownership unchanged)":
    # Production profiles can declare an ACL whose owner is unset —
    # the driver skips the `takeown` + `icacls /setowner` calls and
    # only applies the entries / inheritance. The template still
    # emits an empty-string `aclOwner` field so the codec's
    # `aclPresent` sentinel reflects "operator declared an ACL".
    var target: seq[ResourceIntent] = @[]
    fsSystemDirectory(target,
      path = "C:\\actions-runner-tokens",
      acl = ntfsAcl(
        entries = [aclEntry(principal = "SYSTEM",
                            rights = FullControl)],
        inheritance = DisabledReplace),
      address = "runnerTokenDirNoOwner")
    check target[0].fields["aclOwner"].s == ""
    check target[0].fields["aclInheritance"].s == "disabled-replace"
    check target[0].fields["aclEntries"].items.len == 1

  test "envSystemVariable with isPathList":
    var target: seq[ResourceIntent] = @[]
    envSystemVariable(target, name = "PATH",
      contribute = @["/usr/local/bin", "/opt/bin"],
      isPathList = true)
    check target[0].kind == "env.systemVariable"
    check target[0].fields["isPathList"].b == true
    check target[0].fields["contribute"].items.len == 2

  test "passwdUser with extras":
    var target: seq[ResourceIntent] = @[]
    passwdUser(target, name = "zahary", shell = "/usr/bin/zsh",
      extraGroups = @["wheel", "docker"])
    check target[0].kind == "passwd.user"
    check target[0].fields["shell"].s == "/usr/bin/zsh"
    check target[0].fields["extraGroups"].items == @["wheel", "docker"]

  test "dependsOn entries parse into ResourceAddress":
    var target: seq[ResourceIntent] = @[]
    fsUserFile(target,
      hostFile = "~/.gitconfig", content = "x",
      dependsOn = @["fs.userFile:~/.git-credentials",
        "env.userVariable:GIT_EDITOR"])
    check target[0].dependsOn.len == 2
    check target[0].dependsOn[0].kind == "fs.userFile"
    check target[0].dependsOn[0].name == "~/.git-credentials"
    check target[0].dependsOn[1].kind == "env.userVariable"
    check target[0].dependsOn[1].name == "GIT_EDITOR"

# ---------------------------------------------------------------------
# Predicates.
# ---------------------------------------------------------------------

suite "Predicate combinators":

  test "single ident":
    check windows().expr == "windows"
    check macos().expr == "macos"
    check linux().expr == "linux"
    check arm64().expr == "arm64"

  test "and is commutative-canonical":
    check (windows() and arm64()).expr == "arm64 and windows"
    check (arm64() and windows()).expr == "arm64 and windows"

  test "or is commutative-canonical":
    let p1 = windows() or macos()
    let p2 = macos() or windows()
    check p1.expr == p2.expr
    check p1.expr == "macos or windows"

  test "not wraps composite in parens":
    let p = `not`(windows() or macos())
    check p.expr == "not (macos or windows)"

  test "not on a bare ident does not wrap":
    let p = `not`(windows())
    check p.expr == "not windows"

  test "and chain flattens + sorts":
    let p = (linux() and arm64()) and x86_64()
    check p.expr == "arm64 and linux and x86_64"

  test "host equality":
    let p = host() == "dev-laptop"
    check p.expr == "host == \"dev-laptop\""

  test "host inequality":
    let p = host() != "ci"
    check p.expr == "host != \"ci\""

  test "host in list":
    let p = host() in @["a", "b"]
    check p.expr == "host in [\"a\", \"b\"]"

  test "raw predicate escape hatch":
    let p = predicate("user-defined-pred")
    check p.expr == "user-defined-pred"

  test "every combinator has an evaluator, and headless() is gone":
    # reprobuild-pm issue
    # 2026-10-13-headless-predicate-template-has-no-evaluator: the
    # combinators offered `headless()`, which the grammar does not
    # evaluate, so a profile using it compiled and failed at plan time.
    # The combinators are now generated from the grammar's own list.
    check not compiles(headless())
    check not compiles(predicates.headless())
    # The grammar evaluates every combinator's output without a
    # user-predicate evaluator (no `nil` callback raise), on every
    # platform/arch a host can report.
    let combinators = [windows(), macos(), linux(), bsd(), wsl(), nixos(),
      x86_64(), arm64(), arm32()]
    var names: seq[string]
    for c in combinators:
      names.add c.expr
    check names == @(intentPredicate.StandardPlatformIdents) &
      @(intentPredicate.StandardArchIdents)
    for c in combinators:
      let ast = intentPredicate.parsePredicate("home.nim", c.expr)
      var holdsSomewhere = false
      for platform in intentPredicate.StandardPlatformIdents:
        for arch in intentPredicate.StandardArchIdents:
          # `nixos` is a stated fact, never defaulted: state it here, or
          # evaluating `nixos()` raises EFactNotStated.
          let ctx = intentPredicate.HostContext(platform: platform,
            arch: arch, host: "h", isWsl: platform == "wsl",
            isNixos: platform == "nixos", nixosStated: true)
          if intentPredicate.predicateHolds(ast, ctx):
            holdsSomewhere = true
      check holdsSomewhere
    # The raw escape hatch still reaches the user-predicate path, which is
    # where `headless` used to land.
    expect CatchableError:
      let raw = intentPredicate.parsePredicate("home.nim", "headless")
      discard intentPredicate.predicateHolds(raw,
        intentPredicate.HostContext(platform: "linux", arch: "x86_64"))

# ---------------------------------------------------------------------
# unindent + interpolate.
# ---------------------------------------------------------------------

suite "string helpers":

  test "unindent single-line no-op":
    check profileStrings.unindent("hello") == "hello"

  test "unindent strips common 4-space indent":
    let src = "    line a\n    line b\n    line c"
    check profileStrings.unindent(src) == "line a\nline b\nline c"

  test "unindent uses minimum non-blank indent":
    let src = "    a\n  b\n      c"
    check profileStrings.unindent(src) == "  a\nb\n    c"

  test "unindent drops leading + trailing blank lines":
    let src = "\n\n    foo\n    bar\n\n"
    check profileStrings.unindent(src) == "foo\nbar"

  test "unindent: blank lines inside content become empty lines":
    let src = "    line a\n\n    line b"
    check profileStrings.unindent(src) == "line a\n\nline b"

  test "interpolate replaces ${var}":
    var vars = initTable[string, string]()
    vars["name"] = "world"
    check interpolate("hello ${name}!", vars) == "hello world!"

  test "interpolate handles multiple markers":
    var vars = initTable[string, string]()
    vars["a"] = "foo"
    vars["b"] = "bar"
    check interpolate("${a}-${b}-${a}", vars) == "foo-bar-foo"

  test "interpolate missing var raises KeyError":
    var vars = initTable[string, string]()
    expect KeyError:
      discard interpolate("hello ${missing}", vars)

  test "interpolate no markers passes through":
    var vars = initTable[string, string]()
    check interpolate("plain text", vars) == "plain text"

  test "interpolate $$ literal escape":
    var vars = initTable[string, string]()
    check interpolate("cost: $$5", vars) == "cost: $5"

# ---------------------------------------------------------------------
# parseResourceAddress.
# ---------------------------------------------------------------------

suite "ResourceAddress parsing":

  test "kind:name":
    let a = parseResourceAddress("fs.userFile:~/.gitconfig")
    check a.kind == "fs.userFile"
    check a.name == "~/.gitconfig"

  test "kind only":
    let a = parseResourceAddress("windows.optionalFeature")
    check a.kind == "windows.optionalFeature"
    check a.name == ""

  test "empty":
    let a = parseResourceAddress("")
    check a.kind == ""
    check a.name == ""

  test "stringify round-trips":
    let a = ResourceAddress(kind: "k", name: "n")
    check $a == "k:n"
    let a2 = ResourceAddress(kind: "k", name: "")
    check $a2 == "k"
