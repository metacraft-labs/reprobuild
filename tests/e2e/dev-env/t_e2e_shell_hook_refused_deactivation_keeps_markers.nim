## A refused ``repro dev-env deactivate`` leaves the shell hook's markers in
## place, and the hook does not activate another project over the
## environment that is still applied.
##
## ``repro dev-env deactivate`` exits 3 when it will not undo an activation
## (the activation-script seal did not match): it prints a no-op script and
## leaves the environment as it is. The hooks used to drop
## ``__REPRO_PROJECT_ROOT``, ``__REPRO_APPLIED`` and
## ``__REPRO_ACTIVE_MANIFEST`` all the same. The next project then activated
## on top of the previous one: its rollback manifest recorded the previous
## project's values as the pre-activation state, and the previous manifest,
## the only record of how to undo the first activation, was forgotten.
##
## Each test renders the hook template for its shell, runs it in that real
## shell, and points it at a stand-in ``repro`` (a POSIX ``sh`` script) that
## logs every call and answers it with the bytes the real formatters
## produce: ``formatExportPlan`` for an activation, ``formatDeactivate`` for
## an accepted deactivation, and ``emitNoOpScript`` with exit 3 for a
## refused one. The stand-in only decides which answer the hook gets; what
## the hook does with it is the template running in the shell. The
## accepted-deactivation cases pin the other side: leaving a project still
## clears the markers and the next project still activates.
##
## zsh and fish are part of the dev shell (flake.nix) on every host and
## PowerShell on Linux, so a missing one fails the test there rather than
## skipping it. On Windows the stand-in cannot run, so the cases skip.

from repro_core/process_streams import drainStream
import std/[os, osproc, sequtils, strtabs, strutils, tables, tempfiles,
    unittest]

import repro_cli_support/dev_env_shell_export
import repro_cli_support/dev_env_rollback_manifest
import repro_cli_support/dev_env_shell_hook_templates
import repro_test_support/reasoned_skip

type
  HookShell = enum
    hsBash, hsZsh, hsFish, hsPwsh

  HookCase = object
    root: string        ## the case directory, also ``$HOME`` (bounds the walk)
    projectA: string
    projectB: string
    outside: string
    stub: string        ## the stand-in ``repro``
    answers: string     ## ``<verb>-<key>.out`` / ``.rc`` per expected call
    callsLog: string
    manifestA: string
    manifestB: string

  Scenario = object
    exitCode: int
    stdout: string
    stderr: string
    calls: string       ## the stand-in's call log, ``__STEP_<tag>__`` marked

const
  Watched = ["__REPRO_PROJECT_ROOT", "__REPRO_APPLIED",
             "__REPRO_ACTIVE_MANIFEST", "FIXTURE_MODE"]
  Unset = "<unset>"
  RefusedExitCode = 3

proc shQuote(value: string): string =
  "'" & value.replace("'", "'\\''") & "'"

proc fishQuote(value: string): string =
  "'" & value.replace("\\", "\\\\").replace("'", "\\'") & "'"

proc pwshQuote(value: string): string =
  "'" & value.replace("'", "''") & "'"

proc exeName(shell: HookShell): string =
  case shell
  of hsBash: "bash"
  of hsZsh: "zsh"
  of hsFish: "fish"
  of hsPwsh: "pwsh"

proc requiredHere(shell: HookShell): bool =
  ## Whether the dev shell provides ``shell`` on this host (flake.nix).
  case shell
  of hsBash, hsZsh, hsFish: true
  of hsPwsh: defined(linux)

proc findShell(shell: HookShell): string =
  ## The shell's path, or "" when it is absent and this host's dev shell
  ## does not provide it.
  result = findExe(shell.exeName)
  doAssert result.len > 0 or not shell.requiredHere,
    shell.exeName & " must be on PATH (it is part of the dev shell, flake.nix)"

proc dialect(shell: HookShell): ShellKind =
  ## The dialect the hook asks ``repro`` for. The zsh hook shares the bash
  ## body, which asks for bash.
  case shell
  of hsBash, hsZsh: skBash
  of hsFish: skFish
  of hsPwsh: skPwsh

proc planFor(mode, manifest, key: string): ExportPlan =
  result = @[ExportOp(kind: opSet, name: "FIXTURE_MODE", value: mode)]
  result.appendReproActiveManifestMarker(manifest)
  result.appendReproAppliedMarker(key)

proc writeAnswer(c: HookCase; name, output: string; code: int) =
  writeFile(c.answers / name & ".out", output)
  writeFile(c.answers / name & ".rc", $code)

proc prepareCase(shell: HookShell; refused: bool): HookCase =
  result.root = expandFilename(createTempDir("repro-hook-refused-", ""))
  result.projectA = result.root / "project-a"
  result.projectB = result.root / "project-b"
  result.outside = result.root / "outside"
  result.answers = result.root / "answers"
  result.stub = result.root / "bin" / "repro"
  result.callsLog = result.root / "calls.log"
  result.manifestA = result.root / "manifests" / "a.rollback.json"
  result.manifestB = result.root / "manifests" / "b.rollback.json"
  for dir in [result.projectA, result.projectB, result.outside,
              result.answers, result.root / "bin"]:
    createDir(dir)
  writeFile(result.projectA / "reprobuild.nim", "")
  writeFile(result.projectB / "reprobuild.nim", "")
  writeFile(result.callsLog, "")
  writeFile(result.stub,
    "#!/bin/sh\n" &
    "# Stand-in repro: log the call, print the canned answer for it.\n" &
    "printf '%s\\n' \"$*\" >> " & shQuote(result.callsLog) & "\n" &
    "key=''\n" &
    "case \"$2\" in\n" &
    "  export)\n" &
    "    prev=''\n" &
    "    for arg in \"$@\"; do\n" &
    "      if [ \"$prev\" = --project-root ]; then key=$(basename \"$arg\"); fi\n" &
    "      prev=$arg\n" &
    "    done ;;\n" &
    "  deactivate) key=$(basename \"$3\") ;;\n" &
    "esac\n" &
    "answer=" & shQuote(result.answers) & "/\"$2-$key\"\n" &
    "if [ ! -f \"$answer.rc\" ]; then\n" &
    "  echo \"stand-in repro: no answer for: $*\" >&2\n" &
    "  exit 1\n" &
    "fi\n" &
    "cat \"$answer.out\"\n" &
    "exit \"$(cat \"$answer.rc\")\"\n")
  setFilePermissions(result.stub, {fpUserRead, fpUserWrite, fpUserExec})

  let kind = shell.dialect
  let planA = planFor("a", result.manifestA, "key-a")
  let planB = planFor("b", result.manifestB, "key-b")
  result.writeAnswer("export-project-a", formatExportPlan(planA, kind), 0)
  result.writeAnswer("export-project-b", formatExportPlan(planB, kind), 0)
  let deactivateA = "deactivate-" & extractFilename(result.manifestA)
  if refused:
    result.writeAnswer(deactivateA, emitNoOpScript(kind), RefusedExitCode)
  else:
    # FIXTURE_MODE was not set before the activation, so the rollback
    # unsets it, and the markers with it.
    let manifest = buildRollbackManifest(planA, initPreActivationEnv(),
      "key-a", formatExportPlan(planA, kind), kind)
    result.writeAnswer(deactivateA, formatDeactivate(manifest, kind), 0)

proc driverScript(c: HookCase; shell: HookShell; hookPath: string): string =
  ## Enter project A, leave it, enter project B, return to A; after each
  ## step print the watched variables as the environment holds them. Each
  ## step is marked on stderr and in the call log, so both can be read per
  ## step.
  let steps = [("a", c.projectA), ("out", c.outside), ("b", c.projectB),
               ("back", c.projectA)]
  case shell
  of hsBash, hsZsh:
    result = ". " & shQuote(hookPath) & "\n" &
      "snap() {\n" &
      "  printf '__BEGIN_%s__\\n' \"$1\"\n" &
      "  for v in " & Watched.join(" ") & "; do\n" &
      "    if printenv \"$v\" > /dev/null; then\n" &
      "      printf '%s=%s\\n' \"$v\" \"$(printenv \"$v\")\"\n" &
      "    else\n" &
      "      printf '%s=" & Unset & "\\n' \"$v\"\n" &
      "    fi\n" &
      "  done\n" &
      "  printf '__END_%s__\\n' \"$1\"\n" &
      "}\n" &
      "step() {\n" &
      "  printf '__STEP_%s__\\n' \"$1\" >&2\n" &
      "  printf '__STEP_%s__\\n' \"$1\" >> " & shQuote(c.callsLog) & "\n" &
      "  cd \"$2\" || exit 9\n" &
      "  __repro_shell_hook\n" &
      "  snap \"$1\"\n" &
      "}\n"
    for (tag, dir) in steps:
      result.add("step " & tag & " " & shQuote(dir) & "\n")
    result.add("exit 0\n")
  of hsFish:
    result = "source " & fishQuote(hookPath) & "\n" &
      "function snap\n" &
      "  printf '__BEGIN_%s__\\n' $argv[1]\n" &
      "  for v in " & Watched.join(" ") & "\n" &
      "    if printenv $v > /dev/null\n" &
      "      printf '%s=%s\\n' $v (printenv $v)\n" &
      "    else\n" &
      "      printf '%s=" & Unset & "\\n' $v\n" &
      "    end\n" &
      "  end\n" &
      "  printf '__END_%s__\\n' $argv[1]\n" &
      "end\n" &
      "function step\n" &
      "  printf '__STEP_%s__\\n' $argv[1] >&2\n" &
      "  printf '__STEP_%s__\\n' $argv[1] >> " & fishQuote(c.callsLog) & "\n" &
      "  cd $argv[2]; or exit 9\n" &
      "  __repro_shell_hook\n" &
      "  snap $argv[1]\n" &
      "end\n"
    for (tag, dir) in steps:
      result.add("step " & tag & " " & fishQuote(dir) & "\n")
    result.add("exit 0\n")
  of hsPwsh:
    result = ". " & pwshQuote(hookPath) & "\n" &
      "function Snap([string]$tag) {\n" &
      "  \"__BEGIN_${tag}__\"\n" &
      "  foreach ($v in @(" &
        Watched.mapIt(pwshQuote(it)).join(", ") & ")) {\n" &
      "    $val = [Environment]::GetEnvironmentVariable($v)\n" &
      "    if ($null -eq $val) { \"$v=" & Unset & "\" } else { \"$v=$val\" }\n" &
      "  }\n" &
      "  \"__END_${tag}__\"\n" &
      "}\n" &
      "function Step([string]$tag, [string]$dir) {\n" &
      "  [Console]::Error.WriteLine(\"__STEP_${tag}__\")\n" &
      "  Add-Content -LiteralPath " & pwshQuote(c.callsLog) &
        " -Value \"__STEP_${tag}__\"\n" &
      "  Set-Location -LiteralPath $dir\n" &
      "  __Repro-ShellHook\n" &
      "  Snap $tag\n" &
      "}\n"
    for (tag, dir) in steps:
      result.add("Step " & pwshQuote(tag) & " " & pwshQuote(dir) & "\n")
    result.add("exit 0\n")

proc childEnv(c: HookCase): StringTableRef =
  ## The test process's environment without any hook state, with ``$HOME``
  ## at the case directory so the hook's upward walk stops there.
  result = newStringTable(modeCaseSensitive)
  for name, value in envPairs():
    if name.startsWith("__REPRO_") or name in ["FIXTURE_MODE",
        "PROMPT_COMMAND", "ZDOTDIR"]:
      continue
    result[name] = value
  result["HOME"] = c.root
  result["XDG_CONFIG_HOME"] = c.root / "xdg-config"
  result["XDG_DATA_HOME"] = c.root / "xdg-data"
  result["XDG_CACHE_HOME"] = c.root / "xdg-cache"
  result["POWERSHELL_TELEMETRY_OPTOUT"] = "1"
  result["POWERSHELL_UPDATECHECK"] = "Off"
  result["LANG"] = "C"

proc runScenario(shell: HookShell; exe: string; refused: bool): (HookCase,
    Scenario) =
  let c = prepareCase(shell, refused)
  let hook =
    case shell
    of hsBash: renderBashHook(c.stub)
    of hsZsh: renderZshHook(c.stub)
    of hsFish: renderFishHook(c.stub)
    of hsPwsh: renderPwshHook(c.stub)
  let ext = if shell == hsPwsh: ".ps1" else: "." & shell.exeName
  let hookPath = c.root / "hook" & ext
  let driverPath = c.root / "driver" & ext
  writeFile(hookPath, hook)
  writeFile(driverPath, c.driverScript(shell, hookPath))
  let args =
    case shell
    of hsBash: @["--noprofile", "--norc", driverPath]
    of hsZsh: @["-f", driverPath]
    of hsFish: @["--no-config", driverPath]
    of hsPwsh: @["-NoProfile", "-NonInteractive", "-File", driverPath]
  var process = startProcess(exe, workingDir = c.root, args = args,
    env = c.childEnv(), options = {})
  var run: Scenario
  run.stdout = drainStream(process.outputStream)
  run.stderr = drainStream(process.errorStream)
  run.exitCode = process.waitForExit()
  process.close()
  run.calls = readFile(c.callsLog)
  (c, run)

proc snapshot(run: Scenario; tag: string): Table[string, string] =
  ## The watched variables as the shell held them after step ``tag``.
  let beginMarker = "__BEGIN_" & tag & "__"
  let endMarker = "__END_" & tag & "__"
  let s = run.stdout.find(beginMarker)
  let e = run.stdout.find(endMarker)
  doAssert s >= 0 and e > s, "no snapshot " & tag & " in stdout:\n" &
    run.stdout & "\nstderr:\n" & run.stderr
  for line in run.stdout[s + beginMarker.len ..< e].splitLines():
    let eq = line.find('=')
    if eq > 0:
      result[line[0 ..< eq].strip()] = line[eq + 1 .. ^1].strip()

proc during(text, tag: string): string =
  ## The part of ``text`` (stderr or the call log) written during step
  ## ``tag``: from its ``__STEP_<tag>__`` marker to the next one.
  let marker = "__STEP_" & tag & "__"
  let s = text.find(marker)
  doAssert s >= 0, "no " & marker & " in:\n" & text
  let rest = text[s + marker.len .. ^1]
  let e = rest.find("__STEP_")
  if e >= 0: rest[0 ..< e] else: rest

proc exportsOf(calls, root: string): int =
  ## How many ``dev-env export`` calls activated ``root``.
  for line in calls.splitLines():
    if line.startsWith("dev-env export ") and
        line.contains("--project-root " & root & " "):
      inc result

proc deactivationsOf(calls, manifest: string): int =
  for line in calls.splitLines():
    if line.startsWith("dev-env deactivate " & manifest & " "):
      inc result

template checkActiveA(snap: Table[string, string]; c: HookCase) =
  check snap.getOrDefault("__REPRO_PROJECT_ROOT") == c.projectA
  check snap.getOrDefault("__REPRO_ACTIVE_MANIFEST") == c.manifestA
  check snap.getOrDefault("__REPRO_APPLIED") == "key-a"
  check snap.getOrDefault("FIXTURE_MODE") == "a"

template checkRefusedScenario(shell: HookShell) =
  let exe = findShell(shell)
  if exe.len == 0:
    skip(shell.exeName & " is not on PATH, and this host's dev shell " &
      "does not provide it")
  else:
    let (c, run) = runScenario(shell, exe, refused = true)
    defer:
      try: removeDir(c.root)
      except CatchableError: discard
    if run.exitCode != 0:
      echo "stdout:\n", run.stdout, "\nstderr:\n", run.stderr
    check run.exitCode == 0
    # Entering A activates it.
    checkActiveA(run.snapshot("a"), c)
    # Leaving A: deactivate is asked and refuses. Nothing was undone, so
    # the markers still describe A's environment and name its manifest.
    check deactivationsOf(run.calls.during("out"), c.manifestA) >= 1
    checkActiveA(run.snapshot("out"), c)
    # Entering B while A's environment is still applied: no activation,
    # A's markers and values untouched, and the hook says why and what to
    # do about it.
    check exportsOf(run.calls, c.projectB) == 0
    checkActiveA(run.snapshot("b"), c)
    let blocked = run.stderr.during("b")
    check blocked.contains("repro: " & c.projectB & " not activated")
    check blocked.contains("the environment of " & c.projectA &
      " is still applied")
    check blocked.contains("open a new terminal")
    # Back in A, the environment and the markers agree again: the hook
    # spawns nothing and says nothing.
    check run.calls.during("back").strip().len == 0
    check not run.stderr.during("back").contains("not activated")
    checkActiveA(run.snapshot("back"), c)

template checkAcceptedScenario(shell: HookShell) =
  let exe = findShell(shell)
  if exe.len == 0:
    skip(shell.exeName & " is not on PATH, and this host's dev shell " &
      "does not provide it")
  else:
    let (c, run) = runScenario(shell, exe, refused = false)
    defer:
      try: removeDir(c.root)
      except CatchableError: discard
    if run.exitCode != 0:
      echo "stdout:\n", run.stdout, "\nstderr:\n", run.stderr
    check run.exitCode == 0
    checkActiveA(run.snapshot("a"), c)
    # Leaving A: the deactivation is accepted and undoes everything.
    check deactivationsOf(run.calls.during("out"), c.manifestA) == 1
    let left = run.snapshot("out")
    for name in Watched:
      check left.getOrDefault(name) == Unset
    # Entering B activates it.
    check exportsOf(run.calls.during("b"), c.projectB) == 1
    let entered = run.snapshot("b")
    check entered.getOrDefault("__REPRO_PROJECT_ROOT") == c.projectB
    check entered.getOrDefault("__REPRO_ACTIVE_MANIFEST") == c.manifestB
    check entered.getOrDefault("__REPRO_APPLIED") == "key-b"
    check entered.getOrDefault("FIXTURE_MODE") == "b"
    check not run.stderr.contains("not activated")

const StandInIsPosixSh = "the stand-in repro these cases run is a POSIX sh script"

suite "e2e_shell_hook_refused_deactivation_keeps_markers":
  test "bash_refused_deactivation_keeps_markers_and_blocks_activation":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkRefusedScenario(hsBash)

  test "bash_accepted_deactivation_clears_markers_and_activates_next":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkAcceptedScenario(hsBash)

  test "zsh_refused_deactivation_keeps_markers_and_blocks_activation":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkRefusedScenario(hsZsh)

  test "zsh_accepted_deactivation_clears_markers_and_activates_next":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkAcceptedScenario(hsZsh)

  test "fish_refused_deactivation_keeps_markers_and_blocks_activation":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkRefusedScenario(hsFish)

  test "fish_accepted_deactivation_clears_markers_and_activates_next":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkAcceptedScenario(hsFish)

  test "pwsh_refused_deactivation_keeps_markers_and_blocks_activation":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkRefusedScenario(hsPwsh)

  test "pwsh_accepted_deactivation_clears_markers_and_activates_next":
    when defined(windows): skip(StandInIsPosixSh)
    else: checkAcceptedScenario(hsPwsh)
