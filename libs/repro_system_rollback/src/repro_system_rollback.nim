## Reprobuild system-scope rollback / switch / list / GC pipeline (B3).
##
## Public surface:
##
##   * ``switchGeneration`` — activate a specific generation. If the
##     transition requires kernel / initramfs / cmdline changes we
##     stage-for-reboot (the GRUB default is flipped + ``staged-next``
##     records the target); otherwise the switch is applied LIVE via
##     ``systemctl daemon-reload`` + targeted unit restarts (skipped
##     when ``--dry-run`` or under the test harness).
##   * ``rollbackGeneration`` — convenience for ``switchGeneration``
##     against the (current - steps) generation.
##   * ``listGenerations`` — surface every recorded generation with
##     timestamp + config hash + current/staged markers.
##   * ``gcGenerations`` — drop generation manifests older than a
##     duration AND not currently referenced (current / staged).
##   * ``confirmBootedGeneration`` — what the confirm unit runs once
##     ``multi-user.target`` is reached: promote the staged generation
##     if it is the one that booted, give it up if another one did.
##   * ``bootFailureAutoRollback`` — primitive the systemd watchdog
##     unit invokes when ``multi-user.target`` is not reached within
##     the deadline.
##
## All entry points take the system apply lock for the duration of
## their work (re-using the M62-style ``acquireApplyLock`` from
## ``repro_system_apply.locks``). The functions return structured
## results rather than printing — the CLI in
## ``apps/reproos-rebuild/reproos_rebuild.nim`` is responsible for
## operator output.

import std/[algorithm, os, strutils, times]

import repro_core/directory_listing
import repro_core/host_apply_lock
from repro_core/durable_replace import replaceFileDurably
from repro_core/paths import extendedPath

import repro_system_apply

# ---------------------------------------------------------------------------
# Result types.
# ---------------------------------------------------------------------------

type
  SwitchMode* = enum
    smLive = "live"               ## activated without reboot
    smStaged = "staged-for-reboot"
                                  ## staged via ``<state>/staged-next``;
                                  ## GRUB default points at the target
    smNoOp = "no-op"              ## the requested target is already
                                  ## ``current``

  SwitchOptions* = object
    stateDir*: string             ## "" -> defaultStateDir()
    bootDir*: string              ## "" -> defaultBootDir()
    runtimeDir*: string           ## "" -> defaultRuntimeDir()
    dryRun*: bool                 ## skip on-disk writes; report what
                                  ## the call would do
    forceReboot*: bool            ## treat the switch as reboot-required
                                  ## even when only systemd / package /
                                  ## user transitions are present
    skipUnitRestart*: bool        ## omit the systemctl daemon-reload
                                  ## + unit restart pass (tests + CI
                                  ## without systemd)
    lockTimeoutSeconds*: int      ## ``0`` -> ``DefaultLockTimeoutSeconds``

  SwitchResult* = object
    mode*: SwitchMode
    fromGeneration*: int
    toGeneration*: int
    reasonForReboot*: string      ## populated when ``mode == smStaged``
    unitsToReload*: seq[string]   ## services whose state differs
                                  ## between from + to generations
    unitsRestarted*: seq[string]  ## under live mode: which units the
                                  ## switch actually restarted (empty
                                  ## on dry-run / skipUnitRestart)
    daemonReloadInvoked*: bool

  RollbackOptions* = object
    stateDir*: string
    bootDir*: string
    runtimeDir*: string
    steps*: int                   ## ``0``/``1`` -> roll back by 1
    dryRun*: bool
    skipUnitRestart*: bool
    lockTimeoutSeconds*: int

  RollbackResult* = object
    switch*: SwitchResult

  GenerationMarker* = enum
    gmCurrent = "current"
    gmStaged = "staged"
    gmNone = "none"

  GenerationSummary* = object
    number*: int
    activationTimestamp*: int64
    activationTimeIso*: string
    kernelName*: string
    cmdlineParts*: seq[string]
    packageCount*: int
    userCount*: int
    serviceCount*: int
    mountCount*: int
    marker*: GenerationMarker
    didNotBoot*: bool             ## given up, because another
                                  ## generation booted instead
    sourceConfigPath*: string

  GcOptions* = object
    stateDir*: string
    olderThan*: Duration          ## relative to ``now``; generations
                                  ## whose activation predates the
                                  ## cutoff are eligible
    keepCurrent*: bool            ## default true: never drop the
                                  ## confirmed current generation
    keepStaged*: bool             ## default true: never drop a staged
                                  ## generation
    keepMostRecent*: bool         ## default true: defence in depth —
                                  ## never drop the single newest
                                  ## generation, even if it is older
                                  ## than the cutoff
    dryRun*: bool
    lockTimeoutSeconds*: int

  GcDropReason* = enum
    gdrOlderThanCutoff = "older-than-cutoff"
    gdrKeptCurrent = "kept-current"
    gdrKeptStaged = "kept-staged"
    gdrKeptMostRecent = "kept-most-recent"
    gdrKeptInsideCutoff = "kept-inside-cutoff"

  GcEntry* = object
    number*: int
    activationTimestamp*: int64
    dropped*: bool
    reason*: GcDropReason
    path*: string

  GcResult* = object
    entries*: seq[GcEntry]
    droppedCount*: int
    keptCount*: int

  ConfirmOptions* = object
    stateDir*: string
    bootDir*: string
    boot*: RunningBoot            ## what is running; see
                                  ## ``readRunningBoot``
    lockTimeoutSeconds*: int

  AutoRollbackOptions* = object
    stateDir*: string
    bootDir*: string
    runtimeDir*: string
    deadlineSeconds*: int         ## the watchdog budget; default 60
    dryRun*: bool

  AutoRollbackResult* = object
    triggered*: bool
    fromGeneration*: int
    toGeneration*: int
    reason*: string

# ---------------------------------------------------------------------------
# Internal helpers.
# ---------------------------------------------------------------------------

proc resolveStateDir(stateDir: string): string =
  if stateDir.len > 0: return stateDir
  when defined(windows):
    let lad = getEnv("LOCALAPPDATA")
    if lad.len > 0: lad / "reproos"
    else: getHomeDir() / "reproos-state"
  else:
    "/var/lib/reproos"

proc lockSeconds(s: int): int =
  if s > 0: s else: DefaultLockTimeoutSeconds

proc loadManifestForGen(stateDir: string; n: int):
    SystemConfigManifest =
  let mp = generationDirFor(stateDir, n) / ManifestFileName
  if not entryExists(extendedPath(mp)):
    return newEmptyManifest()
  let body = readFile(extendedPath(mp))
  parseManifest(body)

proc enumGenerationNumbers(stateDir: string): seq[int] =
  ## Every generation with a manifest, ascending. Raises ``OSError`` when
  ## that cannot be known (``generationNumbers``).
  for n in generationNumbers(stateDir):
    if entryExists(extendedPath(
        generationDirFor(stateDir, n) / ManifestFileName)):
      result.add n

proc readStagedNext(stateDir: string): int =
  let sp = stagedNextPathFor(stateDir)
  if not entryExists(extendedPath(sp)): return 0
  let raw = readFile(extendedPath(sp)).strip()
  try: parseInt(raw) except ValueError: 0

const DidNotBootFileName* = "did-not-boot"

proc didNotBootPathFor*(stateDir: string; number: int): string =
  ## ``<state>/generations/<N>/did-not-boot`` exists when generation N was
  ## given up because another generation booted instead. Staging or
  ## activating N removes it, and so does a confirm that finds N running
  ## while a generation is staged.
  generationDirFor(stateDir, number) / DidNotBootFileName

proc previewServiceState(s: ServiceState): string =
  s.unit & ":" & $s.state

proc differingServices(fromM, toM: SystemConfigManifest): seq[string] =
  var fromMap = newSeq[(string, string)]()
  var toMap = newSeq[(string, string)]()
  for s in fromM.services: fromMap.add (s.unit, $s.state)
  for s in toM.services: toMap.add (s.unit, $s.state)
  # Detect units that appear in to but with a different state, or
  # appear only in one side.
  for (u, st) in toMap:
    var matched = false
    for (u2, st2) in fromMap:
      if u2 == u:
        matched = true
        if st2 != st:
          result.add u
        break
    if not matched:
      result.add u
  for (u, _) in fromMap:
    var stillThere = false
    for (u2, _) in toMap:
      if u2 == u:
        stillThere = true
        break
    if not stillThere:
      result.add u
  result.sort()

proc kernelCmdlineChanged(fromM, toM: SystemConfigManifest): bool =
  fromM.kernelCmdline.parts != toM.kernelCmdline.parts

proc kernelChanged(fromM, toM: SystemConfigManifest): bool =
  fromM.kernel.name != toM.kernel.name

proc rebootReasonFor(fromM, toM: SystemConfigManifest): string =
  if kernelChanged(fromM, toM):
    return "kernel changed: " & fromM.kernel.name & " -> " & toM.kernel.name
  if kernelCmdlineChanged(fromM, toM):
    return "kernel cmdline changed"
  ""

# ---------------------------------------------------------------------------
# Regenerate the GRUB menu after switch / rollback. The pipeline owns
# the per-gen ``<state>/generations/<N>/boot/`` directory; the GRUB
# generator pulls each kernel + cmdline out of those.
# ---------------------------------------------------------------------------

proc grubDirFor(bootDir: string): string =
  let bootDirAbs = if bootDir.len > 0: bootDir
                   else:
                     when defined(windows):
                       let lad = getEnv("LOCALAPPDATA")
                       if lad.len > 0: lad / "reproos" / "boot"
                       else: getHomeDir() / "reproos-state" / "boot"
                     else:
                       "/boot"
  bootDirAbs / "grub"

proc refuseUnbootableMenu(stateDir: string) =
  ## Raise ``EUnbootableMenu`` if a menu of the recorded generations would
  ## have an entry that does not boot. ``switchGeneration`` and
  ## ``bootFailureAutoRollback`` call it before their first write, because
  ## the menu they replace may be one that boots. Giving a generation up in
  ## ``confirmBootedGeneration`` does not: the menu there already has these
  ## entries, and a refusal would keep the failed one as its default.
  ## Nor does a switch back to the current generation, which only drops
  ## what is staged.
  let entries = unbootableEntries(enumerateGenerations(stateDir))
  if entries.len > 0: raiseUnbootableMenu(entries)

proc everyEntryBoots(stateDir: string): bool =
  ## Whether a menu of the recorded generations would have only entries that
  ## boot; ``false`` as well when not all of them can be read.
  try: unbootableEntries(enumerateGenerations(stateDir)).len == 0
  except OSError, IOError: false

proc defaultMenuEntry(bootDir: string): string =
  ## The entry GRUB boots by default, or ``""`` when there is no menu.
  const Prefix = "set default=\""
  let path = grubDirFor(bootDir) / "grub.cfg"
  if not entryExists(extendedPath(path)): return ""
  for line in readFile(extendedPath(path)).splitLines:
    if line.startsWith(Prefix): return line[Prefix.len .. ^1].strip(chars = {'"'})

proc menuWithDefault(bootDir: string; generation: int): string =
  ## The menu that is there, with ``generation`` as its default and nothing
  ## else changed, or ``""`` when it has no entry for it.
  let path = extendedPath(grubDirFor(bootDir) / "grub.cfg")
  if defaultMenuEntry(bootDir).len == 0: return ""
  let menu = readFile(path)
  if "--id '" & generationEntryId(generation) & "'" notin menu: return ""
  var lines = menu.split('\n')
  for line in lines.mitems:
    if line.startsWith("set default=\""):
      line = "set default=\"" & generationEntryId(generation) & "\""
      break
  lines.join("\n")

proc menuFor(stateDir, bootDir: string; defaultGeneration: int): string =
  ## The menu that offers ``defaultGeneration``, to be made before the first
  ## write. When not every recorded generation can be read, it is the menu
  ## that is there with another default, so that giving a staged generation up
  ## does not depend on the others; raises when that has no such entry.
  try:
    result = generateGrubMenu(enumerateGenerations(stateDir),
      defaultGeneration)
  except OSError, IOError:
    let e = getCurrentException()
    let kept = menuWithDefault(bootDir, defaultGeneration)
    if kept.len == 0: raise (ref OSError)(msg: e.msg, parent: e)
    return kept
  if "--id '" & generationEntryId(defaultGeneration) & "'" notin result:
    raise newException(OSError, "the boot menu would have no entry for its " &
      "default, generation " & $defaultGeneration)

proc refuseUnlessMenuGoesBack(stateDir, bootDir: string; confirmed: int) =
  ## ``refuseUnbootableMenu`` for the watchdog: when not every generation can
  ## be read, the menu that is there will do if it has the confirmed one.
  try:
    refuseUnbootableMenu(stateDir)
  except OSError, IOError:
    if menuWithDefault(bootDir, confirmed).len == 0: raise

proc writeGrubMenu(bootDir, body: string) =
  let grubDir = grubDirFor(bootDir)
  if not dirExists(extendedPath(grubDir)):
    createDir(extendedPath(grubDir))
  # `confirm` runs unattended in a boot: an interruption must leave the old
  # menu or the new one.
  var menu = grubDir / "grub.cfg"
  if symlinkExists(extendedPath(menu)):   # GRUB may read its target directly
    menu = expandFilename(menu)
  replaceFileDurably(menu, body, keepMode = true)

# ---------------------------------------------------------------------------
# Live unit-restart pass. On Linux ``systemctl`` is available; on
# Windows / under tests we record the units we WOULD have touched and
# return without invoking ``systemctl``.
# ---------------------------------------------------------------------------

proc invokeSystemctl(args: openArray[string]; dryRun: bool): bool =
  when defined(windows):
    discard args
    discard dryRun
    return false
  else:
    if dryRun:
      return true
    var cmd = "systemctl"
    var found = ""
    try: found = findExe("systemctl") except OSError: discard
    if found.len == 0:
      return false
    var fullArgs = newSeq[string](args.len)
    for i, a in args: fullArgs[i] = a
    let exitCode = try:
      let cmdline = found & " " & fullArgs.join(" ")
      execShellCmd(cmdline)
    except OSError:
      return false
    return exitCode == 0

# ---------------------------------------------------------------------------
# Public: switchGeneration.
# ---------------------------------------------------------------------------

proc switchGeneration*(targetGen: int;
                      opts: SwitchOptions): SwitchResult =
  ## Activate generation ``targetGen``. Raises ``EUnbootableMenu``, and
  ## changes nothing, if the new GRUB menu would have an entry that does
  ## not boot; a dry run does the same. A switch to the current generation
  ## drops a staged one and is not refused.
  let stateDir = resolveStateDir(opts.stateDir)
  let lockTimeout = lockSeconds(opts.lockTimeoutSeconds)
  var hostLock = acquireHostApplyLock("repro system rollback (state " &
    stateDir & ")")
  defer: hostLock.release()
  var lock = acquireApplyLock(stateDir, lockTimeout)
  try:
    if targetGen <= 0 or not entryExists(extendedPath(
        generationDirFor(stateDir, targetGen) / ManifestFileName)):
      raiseUnknownGeneration(targetGen, enumGenerationNumbers(stateDir))
    let current = readCurrentGeneration(stateDir)
    result.fromGeneration = current
    result.toGeneration = targetGen
    if current == targetGen and readStagedNext(stateDir) == 0:
      result.mode = smNoOp
      return
    let fromManifest = if current > 0: loadManifestForGen(stateDir, current)
                       else: newEmptyManifest()
    let toManifest = loadManifestForGen(stateDir, targetGen)
    let units = differingServices(fromManifest, toManifest)
    result.unitsToReload = units
    let rebootReason = rebootReasonFor(fromManifest, toManifest)
    let mustReboot = opts.forceReboot or
      (current > 0 and rebootReason.len > 0)
    # Going back to ``current`` only drops what is staged. That works even
    # when nothing recorded boots, or no command could undo a staging. The
    # menu then stays as it is, unless it is the one that starts the staged
    # generation.
    let onlyDrops = current == targetGen and not mustReboot
    let writesMenu = not onlyDrops or
      defaultMenuEntry(opts.bootDir) ==
        generationEntryId(readStagedNext(stateDir)) or
      everyEntryBoots(stateDir)
    if not onlyDrops: refuseUnbootableMenu(stateDir)
    let menu = if writesMenu: menuFor(stateDir, opts.bootDir, targetGen)
               else: ""
    if not opts.dryRun:
      # A new try: what an earlier one did no longer counts.
      removeFile(extendedPath(didNotBootPathFor(stateDir, targetGen)))
    if mustReboot:
      result.mode = smStaged
      result.reasonForReboot = if rebootReason.len > 0: rebootReason
                               else: "reboot requested"
      if not opts.dryRun:
        # Stage the target via <state>/staged-next; the operator runs
        # ``reproos-rebuild confirm`` from the systemd unit on the next
        # boot to flip ``<state>/current``. We deliberately do NOT
        # touch the current pointer until confirmStagedGeneration runs.
        if not dirExists(extendedPath(stateDir)):
          createDir(extendedPath(stateDir))
        writeStagedNext(stateDir, targetGen)
        writeGrubMenu(opts.bootDir, menu)
      return
    # Live path: flip ``current`` immediately and run the
    # daemon-reload + unit-restart pass.
    if not opts.dryRun:
      let genDir = generationDirFor(stateDir, targetGen)
      rotateCurrentPointer(stateDir, genDir, targetGen)
      if writesMenu:
        writeGrubMenu(opts.bootDir, menu)
      # Last: while the flag is there, a second try finishes an interrupted
      # one. It also clears a stale flag that names the old target.
      let sp = stagedNextPathFor(stateDir)
      if fileExists(extendedPath(sp)):
        try: removeFile(extendedPath(sp)) except OSError: discard
    if not opts.skipUnitRestart and not opts.dryRun:
      if invokeSystemctl(["daemon-reload"], dryRun = false):
        result.daemonReloadInvoked = true
        for u in units:
          discard invokeSystemctl(["restart", u], dryRun = false)
          result.unitsRestarted.add u
    result.mode = smLive
  finally:
    releaseApplyLock(lock)

# ---------------------------------------------------------------------------
# Public: rollbackGeneration.
# ---------------------------------------------------------------------------

proc rollbackGeneration*(opts: RollbackOptions): RollbackResult =
  ## Roll back the active generation by ``opts.steps`` (default 1).
  ## Equivalent to ``switchGeneration(current - steps, ...)``.
  let stateDir = resolveStateDir(opts.stateDir)
  let steps = if opts.steps <= 0: 1 else: opts.steps
  let current = readCurrentGeneration(stateDir)
  if current == 0:
    raiseNoPreviousGeneration("no current generation pointer found")
  # We resolve the target by walking the recorded numbers in descending
  # order and skipping ``steps`` of them BELOW the current one. This
  # tolerates gaps in the generation number sequence (e.g. after a
  # gc(--older-than=0) sweep that removed older generations).
  let nums = enumGenerationNumbers(stateDir)
  if nums.len <= 1:
    raiseNoPreviousGeneration("only one generation is recorded")
  var below: seq[int]
  for n in nums:
    if n < current:
      below.add n
  if below.len == 0:
    raiseNoPreviousGeneration("no generation older than current")
  below.sort()
  let target = if steps - 1 >= below.len: below[0]
               else: below[below.len - steps]
  var so: SwitchOptions
  so.stateDir = opts.stateDir
  so.bootDir = opts.bootDir
  so.runtimeDir = opts.runtimeDir
  so.dryRun = opts.dryRun
  so.skipUnitRestart = opts.skipUnitRestart
  so.lockTimeoutSeconds = opts.lockTimeoutSeconds
  result.switch = switchGeneration(target, so)

# ---------------------------------------------------------------------------
# Public: listGenerations.
# ---------------------------------------------------------------------------

proc listGenerations*(stateDir: string): seq[GenerationSummary] =
  ## Return one ``GenerationSummary`` per recorded generation, ordered
  ## by generation number (ascending). Malformed manifests are
  ## silently skipped — call ``repairPartialApply`` first to surface
  ## them.
  let dir = resolveStateDir(stateDir)
  let current = readCurrentGeneration(dir)
  let staged = readStagedNext(dir)
  for n in enumGenerationNumbers(dir):
    let m = loadManifestForGen(dir, n)
    if m.isEmptyManifest: continue
    var summary = GenerationSummary(number: n,
      activationTimestamp: m.activationTimestamp,
      activationTimeIso: m.activationTimeIso,
      kernelName: m.kernel.name,
      cmdlineParts: m.kernelCmdline.parts,
      packageCount: m.packages.len,
      userCount: m.users.len,
      serviceCount: m.services.len,
      mountCount: m.mounts.len,
      sourceConfigPath: m.sourceConfigPath)
    summary.marker =
      if n == current: gmCurrent
      elif n == staged: gmStaged
      else: gmNone
    summary.didNotBoot =
      fileExists(extendedPath(didNotBootPathFor(dir, n)))
    result.add summary

# ---------------------------------------------------------------------------
# Public: gcGenerations.
# ---------------------------------------------------------------------------

proc removeGenerationDir(stateDir: string; n: int): tuple[ok: bool, path: string] =
  let path = generationDirFor(stateDir, n)
  if not dirExists(extendedPath(path)):
    return (false, path)
  try:
    removeDir(extendedPath(path))
    return (true, path)
  except OSError:
    return (false, path)

proc gcGenerations*(opts: GcOptions): GcResult =
  ## Drop every recorded generation older than ``opts.olderThan`` that
  ## is NOT marked ``current``, NOT marked ``staged``, AND NOT the
  ## single most-recent generation. Returns the per-generation
  ## decision so the CLI can echo the reasoning.
  ##
  ## ``opts.keepCurrent`` / ``opts.keepStaged`` / ``opts.keepMostRecent``
  ## are reserved for future "force-drop" overrides; for B3 we always
  ## treat them as ``true`` (defence in depth — the user requested
  ## ``--older-than=0`` should not be able to brick the box).
  ##
  ## Raises ``OSError`` or ``IOError``, and drops nothing, when one of the
  ## two pointers or a manifest cannot be read.
  let stateDir = resolveStateDir(opts.stateDir)
  let lockTimeout = lockSeconds(opts.lockTimeoutSeconds)
  var hostLock = acquireHostApplyLock("repro system rollback (state " &
    stateDir & ")")
  defer: hostLock.release()
  var lock = acquireApplyLock(stateDir, lockTimeout)
  try:
    let current = readCurrentGeneration(stateDir)
    let staged = readStagedNext(stateDir)
    let nums = enumGenerationNumbers(stateDir)
    if nums.len == 0: return
    let newest = nums[^1]
    let cutoff = getTime() - opts.olderThan
    let cutoffUnix = cutoff.toUnix
    # All of them before the first removal.
    var manifests: seq[SystemConfigManifest]
    for n in nums: manifests.add loadManifestForGen(stateDir, n)
    for i, n in nums:
      let m = manifests[i]
      var entry = GcEntry(number: n,
        activationTimestamp: m.activationTimestamp,
        path: generationDirFor(stateDir, n))
      if n == current:
        entry.reason = gdrKeptCurrent
        result.entries.add entry
        inc result.keptCount
        continue
      if n == staged:
        entry.reason = gdrKeptStaged
        result.entries.add entry
        inc result.keptCount
        continue
      if n == newest:
        entry.reason = gdrKeptMostRecent
        result.entries.add entry
        inc result.keptCount
        continue
      if m.activationTimestamp >= cutoffUnix:
        entry.reason = gdrKeptInsideCutoff
        result.entries.add entry
        inc result.keptCount
        continue
      entry.reason = gdrOlderThanCutoff
      if not opts.dryRun:
        let outcome = removeGenerationDir(stateDir, n)
        entry.dropped = outcome.ok
      else:
        entry.dropped = true
      if entry.dropped: inc result.droppedCount
      else: inc result.keptCount
      result.entries.add entry
  finally:
    releaseApplyLock(lock)

# ---------------------------------------------------------------------------
# Public: confirmBootedGeneration.
# ---------------------------------------------------------------------------

proc confirmBootedGeneration*(opts: ConfirmOptions): ConfirmResult =
  ## Settle the staged generation after a boot that reached
  ## ``multi-user.target``. The generation that booted is promoted. If
  ## another one booted although the menu had the staged one as its
  ## default, the staged one is given up: it is marked ``did-not-boot``,
  ## GRUB's default goes back to the confirmed generation, and
  ## ``staged-next`` is cleared. In every other case nothing changes.
  let stateDir = resolveStateDir(opts.stateDir)
  if not entryExists(extendedPath(stagedNextPathFor(stateDir))):
    return
  var hostLock = acquireHostApplyLock("repro system confirm (state " &
    stateDir & ")")
  defer: hostLock.release()
  var lock = acquireApplyLock(stateDir, lockSeconds(opts.lockTimeoutSeconds))
  try:
    if opts.boot.generation > 0:
      # It is running, so it did boot, whatever an interrupted give-up left.
      # The mark only informs: it must not keep the rest from being settled.
      try: removeFile(extendedPath(didNotBootPathFor(stateDir,
        opts.boot.generation)))
      except OSError: discard
    result = confirmStagedGeneration(stateDir, opts.boot)
    if result.kind != ckOtherGeneration: return
    let mark = didNotBootPathFor(stateDir, result.generationNumber)
    # With the mark there, an earlier confirm was interrupted after it had
    # decided this, and may have moved the default already.
    if not fileExists(extendedPath(mark)) and
       defaultMenuEntry(opts.bootDir) !=
         generationEntryId(result.generationNumber):
      result.kind = ckNotOffered
      return
    # Without a confirmed generation, the one that just booted is the best
    # known one.
    let confirmed = readCurrentGeneration(stateDir)
    let menu = menuFor(stateDir, opts.bootDir,
      if confirmed > 0: confirmed else: result.bootedGeneration)
    # The generation that failed may be one that cannot be written to.
    try: writeFile(extendedPath(mark),
      "generation " & $result.bootedGeneration & " booted instead\n")
    except OSError, IOError: discard
    writeGrubMenu(opts.bootDir, menu)
    # Last: after an interruption the next boot finishes the step.
    removeFile(extendedPath(stagedNextPathFor(stateDir)))
  finally:
    releaseApplyLock(lock)

# ---------------------------------------------------------------------------
# Public: bootFailureAutoRollback.
# ---------------------------------------------------------------------------

proc bootFailureAutoRollback*(opts: AutoRollbackOptions): AutoRollbackResult =
  ## Invoked by the ``reproos-boot-once-watchdog`` systemd unit when
  ## ``multi-user.target`` is not reached within the budget. The
  ## staged generation (if any) is rolled back: ``<state>/staged-next``
  ## is cleared, the GRUB menu's default flips back to the previously
  ## confirmed ``current`` generation. A subsequent reboot loads the
  ## previous kernel. Raises ``EUnbootableMenu`` like ``switchGeneration``,
  ## and then the generation stays staged.
  let stateDir = resolveStateDir(opts.stateDir)
  let staged = readStagedNext(stateDir)
  if staged == 0:
    result.reason = "no staged generation; nothing to roll back"
    return
  let current = readCurrentGeneration(stateDir)
  result.fromGeneration = staged
  result.toGeneration = current
  if opts.dryRun:
    refuseUnlessMenuGoesBack(stateDir, opts.bootDir, current)
    result.triggered = true
    result.reason = "dry-run: would clear staged-next " & $staged
    return
  var hostLock = acquireHostApplyLock("repro system rollback (state " &
    stateDir & ")")
  defer: hostLock.release()
  var lock = acquireApplyLock(stateDir, DefaultLockTimeoutSeconds)
  try:
    refuseUnlessMenuGoesBack(stateDir, opts.bootDir, current)
    var menu = ""
    if current > 0:
      menu = menuFor(stateDir, opts.bootDir, current)
    else:
      let nums = enumGenerationNumbers(stateDir)
      if nums.len > 0: menu = menuFor(stateDir, opts.bootDir, nums[^1])
    if menu.len > 0: writeGrubMenu(opts.bootDir, menu)
    # Last: while the flag is there, a second run finishes the step.
    let sp = stagedNextPathFor(stateDir)
    if fileExists(extendedPath(sp)):
      try: removeFile(extendedPath(sp)) except OSError: discard
    result.triggered = true
    result.reason = "watchdog fired after " & $opts.deadlineSeconds &
      "s without multi-user.target; staged generation " & $staged &
      " disabled, GRUB default = generation " & $current
  finally:
    releaseApplyLock(lock)
