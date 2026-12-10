## ``reproos-rebuild`` CLI — B2 P3.
##
## Subcommands:
##
##   * ``reproos-rebuild apply [--config PATH] [--state-dir DIR]
##     [--boot-dir DIR] [--runtime-dir DIR] [--yes]``
##     Parses ``/etc/reproos/configuration.nim`` (or the
##     ``--config`` override), plans, applies (with a confirmation
##     prompt unless ``--yes`` is passed), and reports the new
##     generation number.
##
##   * ``reproos-rebuild list [--state-dir DIR]``
##     Lists the recorded generations with their timestamps and
##     marks the currently-confirmed one.
##
##   * ``reproos-rebuild plan [--config PATH] [--state-dir DIR]``
##     Plans without applying — emits the diff against the most
##     recent recorded generation. Useful in CI gates.
##
##   * ``reproos-rebuild confirm [--state-dir DIR] [--boot-dir DIR]``
##     The ``reproos-confirm-generation.service`` systemd unit runs
##     this once a boot reaches ``multi-user.target``. It reads the
##     running generation from ``reproos.generation=<N>`` on the
##     kernel command line (``/proc/cmdline``; the
##     ``REPROOS_KERNEL_CMDLINE_FILE`` environment variable names
##     another file). If the staged-next generation is the one
##     running, it becomes ``current``. If another generation is
##     running (GRUB fell back to ``boot-prev``), the staged attempt
##     is recorded as failed, ``staged-next`` is cleared and the GRUB
##     default flips back to ``current``. The integration tests set
##     the variable to simulate a boot without a real reboot.
##
##   * ``reproos-rebuild grub [--state-dir DIR]``
##     Renders the ``/boot/grub/grub.cfg`` content for the recorded
##     generation set to stdout. The B2 milestone wires this as a
##     side-effect of ``apply``; the standalone subcommand is exposed
##     for the ``t_b2_grub_menu.sh`` gate.
##
## The CLI is intentionally minimal — B3 will extend it with
## ``switch`` / ``rollback`` / ``gc``. Exit codes:
##
##   * 0: success (or no-op apply).
##   * 1: parse error / structured DSL diagnostic.
##   * 2: usage error.
##   * 3: apply aborted by the operator at the confirmation prompt.
##   * 4: state-directory I/O error.
##   * 5: ``confirm`` cannot tell which generation is running.
##   * 6: another apply / rollback holds the state lock.

import std/[os, strutils, times]

import repro_system_apply
import repro_system_rollback

const ToolName = "reproos-rebuild"
const KernelCmdlineFileEnv = "REPROOS_KERNEL_CMDLINE_FILE"
const Version = "0.2.0"
const Usage = """
Usage: reproos-rebuild <subcommand> [options]

Subcommands:
  apply       Parse the configuration, plan, apply, record a new generation.
  plan        Plan only (no apply); emit the diff against the latest generation.
  list        List recorded generations with current/staged markers.
  confirm     Post-boot hook: promote the staged-next generation to current
              when it is the running one (reproos.generation=<N> on the
              kernel command line); otherwise mark the attempt failed.
  grub        Emit the grub.cfg content for the recorded generations.
  switch <N>  Switch to generation N (live where possible, otherwise
              stage-for-reboot).
  rollback    Roll back to the previous generation (--steps=K).
  gc          Drop generation manifests older than --older-than=<duration>.
  repair      Surface incomplete/malformed generations.
  watchdog    Boot-failure auto-rollback primitive (systemd-unit wiring).
  help        Show this help text.
  version     Show the version string.

Options (apply / plan):
  --config PATH         Path to configuration.nim. Default:
                        /etc/reproos/configuration.nim
  --state-dir DIR       Override state directory. Default:
                        /var/lib/reproos (Linux), %LOCALAPPDATA%\\reproos (Windows)
  --boot-dir DIR        Override the boot directory. Default: /boot
  --runtime-dir DIR     Override the runtime directory. Default: /run/reproos
  --yes                 Skip the confirmation prompt.
  --activation-ts SECS  Override the activation timestamp (seconds since epoch).
                        Tests use this to produce deterministic manifest bytes.
  --skip-realize        Do not write per-package placeholder files.
                        Tests use this to keep the on-disk tree small.

Options (switch / rollback):
  --steps K             Rollback step count (default 1).
  --dry-run             Report what would happen without touching disk.
  --force-reboot        Treat the switch as reboot-required.
  --skip-unit-restart   Skip systemctl daemon-reload + unit restarts
                        (for tests + non-systemd hosts).

Options (gc):
  --older-than DUR      Duration cutoff. Accepts s/m/h/d suffixes
                        (e.g. 30d, 12h, 90m, 3600s). 0 = drop everything
                        eligible.
  --dry-run             Report decisions without dropping anything.

Options (repair):
  --dry-run             Report partial/malformed/orphan-staged
                        generations without removing them.

Options (confirm):
  --boot-dir DIR        Boot directory whose grub.cfg is rewritten when the
                        staged generation did not boot. Default: /boot

Environment (confirm):
  REPROOS_KERNEL_CMDLINE_FILE
                        Read the running kernel command line from this file
                        instead of /proc/cmdline.

Options (watchdog):
  --deadline SECS       Watchdog budget (default 60).
  --dry-run             Report without flipping staged-next.
"""

type
  ParsedArgs = object
    sub: string
    configPath: string
    stateDir: string
    bootDir: string
    runtimeDir: string
    autoYes: bool
    activationTs: int64
    skipRealize: bool
    target: int                  ## subcommand-specific positional
                                  ## (``switch <N>``).
    steps: int                   ## ``rollback --steps``
    dryRun: bool
    forceReboot: bool
    skipUnitRestart: bool
    olderThan: string            ## raw ``--older-than`` value
    deadlineSeconds: int

proc parseArgs(): ParsedArgs =
  let args = commandLineParams()
  if args.len == 0:
    result.sub = ""
    return
  result.sub = args[0]
  result.activationTs = 0
  result.deadlineSeconds = 60
  var i = 1
  # ``switch <N>`` takes a positional generation number; consume it
  # before flag parsing.
  if result.sub == "switch" and i < args.len and not args[i].startsWith("--"):
    try:
      result.target = parseInt(args[i])
    except ValueError:
      stderr.writeLine "reproos-rebuild: switch expects an integer generation number"
      quit(2)
    inc i
  while i < args.len:
    let a = args[i]
    case a
    of "--config":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --config requires a path"
        quit(2)
      result.configPath = args[i]
    of "--state-dir":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --state-dir requires a path"
        quit(2)
      result.stateDir = args[i]
    of "--boot-dir":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --boot-dir requires a path"
        quit(2)
      result.bootDir = args[i]
    of "--runtime-dir":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --runtime-dir requires a path"
        quit(2)
      result.runtimeDir = args[i]
    of "--yes", "-y":
      result.autoYes = true
    of "--skip-realize":
      result.skipRealize = true
    of "--dry-run":
      result.dryRun = true
    of "--force-reboot":
      result.forceReboot = true
    of "--skip-unit-restart":
      result.skipUnitRestart = true
    of "--steps":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --steps requires an integer"
        quit(2)
      try:
        result.steps = parseInt(args[i])
      except ValueError:
        stderr.writeLine "reproos-rebuild: --steps must be an integer"
        quit(2)
    of "--older-than":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --older-than requires a duration"
        quit(2)
      result.olderThan = args[i]
    of "--deadline":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --deadline requires an integer"
        quit(2)
      try:
        result.deadlineSeconds = parseInt(args[i])
      except ValueError:
        stderr.writeLine "reproos-rebuild: --deadline must be an integer"
        quit(2)
    of "--activation-ts":
      inc i
      if i >= args.len:
        stderr.writeLine "reproos-rebuild: --activation-ts requires an integer"
        quit(2)
      try:
        result.activationTs = parseBiggestInt(args[i])
      except ValueError:
        stderr.writeLine "reproos-rebuild: --activation-ts must be an integer"
        quit(2)
    else:
      stderr.writeLine "reproos-rebuild: unknown option '" & a & "'"
      quit(2)
    inc i

proc defaultConfigPath(): string =
  when defined(windows):
    let lad = getEnv("LOCALAPPDATA")
    if lad.len > 0: lad / "reproos" / "configuration.nim"
    else: getHomeDir() / "reproos-state" / "configuration.nim"
  else:
    "/etc/reproos/configuration.nim"

proc resolveConfigPath(args: ParsedArgs): string =
  if args.configPath.len > 0:
    return args.configPath
  defaultConfigPath()

proc renderTransitionLine(t: SystemTransition): string =
  let sym = case t.kind
            of stAdded: "+"
            of stRemoved: "-"
            of stChanged: "~"
  var line = sym & " " & t.category & " " & t.key
  if t.detail.len > 0:
    line.add "    [" & t.detail & "]"
  line

proc renderDiff(d: SystemConfigDiff2): string =
  if d.transitions.len == 0:
    return "(no transitions)\n"
  var lines: seq[string]
  for t in d.transitions:
    lines.add renderTransitionLine(t)
  lines.join("\n") & "\n"

proc cmdApply(args: ParsedArgs): int =
  let cp = resolveConfigPath(args)
  let cfg = try:
    parseSystemConfigFile(cp)
  except ENoConfig as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 1
  except ESystemConfig as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 1
  var opts: ApplyOptions
  opts.stateDir = args.stateDir
  opts.bootDir = args.bootDir
  opts.runtimeDir = args.runtimeDir
  opts.activationTimestamp = args.activationTs
  opts.skipRealize = args.skipRealize
  # First plan and show the diff.
  var ctx = resolveApplyContext(cfg, opts)
  let desired = buildDesiredManifest(cfg, ctx)
  if manifestsAreEquivalent(ctx.previousManifest, desired):
    echo "no-op: generation " & $ctx.previousManifest.generationNumber &
      " already matches the desired configuration"
    return 0
  let diff = planTransitions(ctx.previousManifest, cfg)
  echo "Planned transitions:"
  echo renderDiff(diff)
  if not args.autoYes:
    stdout.write "Proceed? [y/N] "
    stdout.flushFile()
    let answer = try: readLine(stdin)
                 except EOFError: ""
    if answer.strip().toLowerAscii notin @["y", "yes"]:
      stderr.writeLine ToolName & ": aborted by operator"
      return 3
  # Apply + record. We re-run resolveApplyContext via planApplyRecord
  # because it also handles the no-op short-circuit consistently.
  let recorded = try:
    planApplyRecord(cfg, opts)
  except ESystemApplyBusy as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 6
  echo "Recorded generation " & $recorded.manifest.generationNumber
  echo "  manifest: " & recorded.manifestPath
  echo "  generation dir: " & recorded.generationDir
  echo "  staged-next flag: " & recorded.stagedNextPath
  # Best-effort GRUB regen — write to a sibling dir under the
  # configured boot-dir so test sandboxes see the menu produced. Real
  # ReproOS apply also wires the file into /boot/grub/grub.cfg.
  let bootDir = if opts.bootDir.len > 0: opts.bootDir
                else: recorded.generationDir / ".." / ".." / "boot"
  var grubCfgPath = bootDir / "grub" / "grub.cfg"
  try:
    # Resolve to an absolute path AFTER the parent dirs exist; on
    # Linux ``expandFilename`` calls ``realpath`` which raises OSError
    # when any path segment is missing. The B3 unit tests run inside
    # tmp dirs where ``bootDir`` is pre-created; on ReproOS first-apply
    # ``/var/lib/reproos/boot`` does not yet exist.
    let grubDir = bootDir / "grub"
    createDir(grubDir)
    let bootDirAbs = expandFilename(bootDir)
    grubCfgPath = bootDirAbs / "grub" / "grub.cfg"
    let inputs = enumerateGenerations(ctx.options.stateDir)
    writeFile(grubCfgPath,
      generateGrubMenu(inputs, recorded.manifest.generationNumber))
    echo "  grub.cfg: " & grubCfgPath
  except OSError as e:
    stderr.writeLine ToolName &
      ": warning: could not write grub.cfg at " & grubCfgPath &
      ": " & e.msg
  0

proc cmdPlan(args: ParsedArgs): int =
  let cp = resolveConfigPath(args)
  let cfg = try:
    parseSystemConfigFile(cp)
  except ENoConfig as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 1
  except ESystemConfig as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 1
  var opts: ApplyOptions
  opts.stateDir = args.stateDir
  opts.bootDir = args.bootDir
  opts.runtimeDir = args.runtimeDir
  let ctx = resolveApplyContext(cfg, opts)
  let desired = buildDesiredManifest(cfg, ctx)
  if manifestsAreEquivalent(ctx.previousManifest, desired):
    echo "no-op"
    return 0
  let diff = planTransitions(ctx.previousManifest, cfg)
  echo renderDiff(diff)
  0

proc cmdConfirm(args: ParsedArgs): int =
  var co: ConfirmBootOptions
  co.stateDir = args.stateDir
  co.bootDir = args.bootDir
  co.kernelCmdlinePath = getEnv(KernelCmdlineFileEnv)
  if co.kernelCmdlinePath.len == 0:
    co.kernelCmdlinePath = DefaultKernelCmdlinePath
  let outcome =
    try: confirmBoot(co)
    except ESystemApplyBusy as e:
      stderr.writeLine ToolName & ": " & e.msg
      return 6
  case outcome.kind
  of cbPromoted:
    echo "confirmed generation " & $outcome.stagedGeneration
    0
  of cbNoStaged:
    echo "no staged-next generation; current pointer unchanged"
    0
  of cbStagedDidNotBoot:
    echo "staged generation " & $outcome.stagedGeneration &
      " did not boot: generation " & $outcome.runningGeneration &
      " is running; the attempt is recorded as failed and cleared"
    echo "current stays generation " & $outcome.currentGeneration &
      "; GRUB default = generation " &
      $(if outcome.currentGeneration > 0: outcome.currentGeneration
        else: outcome.runningGeneration)
    0
  of cbRunningUnknown:
    stderr.writeLine ToolName & ": cannot tell which generation is " &
      "running: the kernel command line (" & co.kernelCmdlinePath &
      ") carries no single " & KernelCmdlineGenerationKey & "=<N>; " &
      "generation " & $outcome.stagedGeneration &
      " stays staged and current is unchanged"
    5

proc cmdGrub(args: ParsedArgs): int =
  let stateDir = if args.stateDir.len > 0: args.stateDir
                 else:
                   when defined(windows):
                     let lad = getEnv("LOCALAPPDATA")
                     if lad.len > 0: lad / "reproos"
                     else: getHomeDir() / "reproos-state"
                   else:
                     "/var/lib/reproos"
  let inputs = enumerateGenerations(stateDir)
  let current = readCurrentGeneration(stateDir)
  let target = if current > 0: current
               else:
                 var best = 0
                 for g in inputs:
                   if g.number > best: best = g.number
                 best
  stdout.write generateGrubMenu(inputs, target)
  0

proc resolveStateDirFor(args: ParsedArgs): string =
  if args.stateDir.len > 0: return args.stateDir
  when defined(windows):
    let lad = getEnv("LOCALAPPDATA")
    if lad.len > 0: lad / "reproos"
    else: getHomeDir() / "reproos-state"
  else:
    "/var/lib/reproos"

proc parseDuration(raw: string): Duration =
  ## Accept ``<int>[s|m|h|d]``. Bare integers are seconds. ``0`` is
  ## the trivial "everything older than now is eligible" cutoff.
  if raw.len == 0:
    return initDuration(seconds = 0)
  let lastIdx = raw.len - 1
  let suffix = raw[lastIdx]
  var multiplier = 1
  var numStr = raw
  case suffix
  of 's': numStr = raw[0 ..< lastIdx]
  of 'm':
    multiplier = 60
    numStr = raw[0 ..< lastIdx]
  of 'h':
    multiplier = 60 * 60
    numStr = raw[0 ..< lastIdx]
  of 'd':
    multiplier = 60 * 60 * 24
    numStr = raw[0 ..< lastIdx]
  else: discard
  let n = try: parseInt(numStr)
          except ValueError:
            stderr.writeLine ToolName &
              ": invalid duration '" & raw & "'"
            quit(2)
  initDuration(seconds = n * multiplier)

proc renderSwitchOutcome(r: SwitchResult) =
  echo "from generation: " & $r.fromGeneration
  echo "to generation:   " & $r.toGeneration
  echo "mode:            " & $r.mode
  if r.reasonForReboot.len > 0:
    echo "reboot reason:   " & r.reasonForReboot
  if r.unitsToReload.len > 0:
    echo "units differing: " & r.unitsToReload.join(", ")
  if r.unitsRestarted.len > 0:
    echo "units restarted: " & r.unitsRestarted.join(", ")
  if r.daemonReloadInvoked:
    echo "daemon-reload:   invoked"

proc cmdSwitch(args: ParsedArgs): int =
  if args.target <= 0:
    stderr.writeLine ToolName & ": switch <N> requires a positive generation number"
    return 2
  var so: SwitchOptions
  so.stateDir = args.stateDir
  so.bootDir = args.bootDir
  so.runtimeDir = args.runtimeDir
  so.dryRun = args.dryRun
  so.forceReboot = args.forceReboot
  so.skipUnitRestart = args.skipUnitRestart
  try:
    let outcome = switchGeneration(args.target, so)
    renderSwitchOutcome(outcome)
    return 0
  except EUnknownGeneration as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 5
  except ESystemApplyBusy as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 6

proc cmdRollback(args: ParsedArgs): int =
  var ro: RollbackOptions
  ro.stateDir = args.stateDir
  ro.bootDir = args.bootDir
  ro.runtimeDir = args.runtimeDir
  ro.steps = args.steps
  ro.dryRun = args.dryRun
  ro.skipUnitRestart = args.skipUnitRestart
  try:
    let outcome = rollbackGeneration(ro)
    renderSwitchOutcome(outcome.switch)
    return 0
  except ENoGenerationAvailable as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 5
  except ESystemApplyBusy as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 6

proc cmdGc(args: ParsedArgs): int =
  if args.olderThan.len == 0:
    stderr.writeLine ToolName & ": gc requires --older-than=<duration>"
    return 2
  var go: GcOptions
  go.stateDir = args.stateDir
  go.olderThan = parseDuration(args.olderThan)
  go.dryRun = args.dryRun
  go.keepCurrent = true
  go.keepStaged = true
  go.keepMostRecent = true
  try:
    let res = gcGenerations(go)
    echo "gc:"
    echo "  cutoff: " & args.olderThan
    echo "  dry-run: " & $args.dryRun
    for e in res.entries:
      let status = if e.dropped: "dropped" else: "kept"
      echo "  generation " & $e.number & ": " & status &
        " (" & $e.reason & ")"
    echo "summary: dropped=" & $res.droppedCount &
      " kept=" & $res.keptCount
    return 0
  except ESystemApplyBusy as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 6

proc cmdRepair(args: ParsedArgs): int =
  let stateDir = resolveStateDirFor(args)
  let res = repairPartialApply(stateDir, dryRun = args.dryRun)
  if res.findings.len == 0:
    echo "no incomplete or malformed generations found"
    return 0
  for f in res.findings:
    let status = if f.removed: "removed" else: "kept"
    echo " - " & $f.kind & " generation " & $f.generationNumber &
      "  (" & status & ")"
    echo "     path:   " & f.path
    if f.detail.len > 0:
      echo "     detail: " & f.detail
  echo "summary: removed=" & $res.removedCount &
    " surfaced=" & $res.findings.len
  0

proc cmdList(args: ParsedArgs): int =
  let stateDir = resolveStateDirFor(args)
  let summaries = listGenerations(stateDir)
  if summaries.len == 0:
    echo "(no generations recorded yet)"
    return 0
  for s in summaries:
    var marker = "  "
    case s.marker
    of gmCurrent: marker = " *"
    of gmStaged: marker = " >"
    of gmNone: marker = "  "
    let ts = if s.activationTimeIso.len > 0: s.activationTimeIso
             elif s.activationTimestamp != 0:
               try: fromUnix(s.activationTimestamp).utc.format(
                 "yyyy-MM-dd HH:mm:ss")
               except CatchableError: ""
             else: ""
    var line = " " & marker & " generation " & $s.number & "  " & ts
    if s.kernelName.len > 0: line.add "  kernel=" & s.kernelName
    line.add "  packages=" & $s.packageCount
    line.add " services=" & $s.serviceCount
    line.add " users=" & $s.userCount
    echo line
  echo ""
  echo "legend: * = current  > = staged-next"
  0

proc cmdWatchdog(args: ParsedArgs): int =
  var ao: AutoRollbackOptions
  ao.stateDir = args.stateDir
  ao.bootDir = args.bootDir
  ao.runtimeDir = args.runtimeDir
  ao.deadlineSeconds = if args.deadlineSeconds > 0: args.deadlineSeconds else: 60
  ao.dryRun = args.dryRun
  try:
    let outcome = bootFailureAutoRollback(ao)
    if outcome.triggered:
      echo "watchdog triggered: " & outcome.reason
      echo "from generation: " & $outcome.fromGeneration
      echo "to generation:   " & $outcome.toGeneration
    else:
      echo "watchdog quiet: " & outcome.reason
    return 0
  except ESystemApplyBusy as e:
    stderr.writeLine ToolName & ": " & e.msg
    return 6

proc dispatch(): int =
  let args = parseArgs()
  case args.sub
  of "", "help", "--help", "-h":
    echo Usage
    return 0
  of "version", "--version":
    echo ToolName & " " & Version
    return 0
  of "apply": return cmdApply(args)
  of "plan": return cmdPlan(args)
  of "list": return cmdList(args)
  of "confirm": return cmdConfirm(args)
  of "grub": return cmdGrub(args)
  of "switch": return cmdSwitch(args)
  of "rollback": return cmdRollback(args)
  of "gc": return cmdGc(args)
  of "repair": return cmdRepair(args)
  of "watchdog": return cmdWatchdog(args)
  else:
    stderr.writeLine ToolName & ": unknown subcommand '" & args.sub & "'"
    stderr.writeLine Usage
    return 2

when isMainModule:
  quit dispatch()
