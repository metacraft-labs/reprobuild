## B3 P1 + P2 unit tests for ``repro_system_rollback``.
##
## Drives the rollback / switch / list / gc / repair primitives against
## temporary state directories. The pipeline+grub regression tests in
## ``libs/repro_system_apply/tests/t_b2_pipeline.nim`` cover the apply
## side; this suite covers what B3 adds on top.

import std/[os, strutils, times, unittest]

import repro_system_apply
import repro_system_rollback

const SampleConfigPath =
  currentSourcePath.parentDir.parentDir.parentDir.parentDir /
    "recipes" / "reproos-sample-config" / "configuration.nim"

proc freshStateDir(label: string): string =
  let base = getTempDir() / "reproos-b3-tests" / label
  removeDir(base)
  createDir(base)
  base

proc writeTmpConfig(dir, body: string): string =
  createDir(dir)
  let p = dir / "configuration.nim"
  writeFile(p, body)
  p

const KernelChangedConfigBody = """
system reproosSampleConfig:
  kernel = reproosKernelHardened

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    disable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
"""

const ServiceOnlyConfigBody = """
system reproosSampleConfig:
  kernel = reproosKernel

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    enable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
"""

proc applyConfig(state: string; configBody: string; ts: int64): int =
  let cfgPath = if configBody.len == 0: SampleConfigPath
                else: writeTmpConfig(state / "cfg-" & $ts, configBody)
  let cfg = parseSystemConfigFile(cfgPath)
  var opts: ApplyOptions
  opts.stateDir = state
  opts.bootDir = state / "boot"
  opts.runtimeDir = state / "run"
  opts.activationTimestamp = ts
  let rec = planApplyRecord(cfg, opts)
  rec.manifest.generationNumber

suite "B3 P1: listGenerations":

  test "lists every recorded generation with current/staged markers":
    let state = freshStateDir("list-basic")
    let n1 = applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    let n2 = applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    check n1 == 1
    check n2 == 2
    let summaries = listGenerations(state)
    check summaries.len == 2
    check summaries[0].number == 1
    check summaries[1].number == 2
    check summaries[0].marker == gmCurrent
    check summaries[1].marker == gmStaged

suite "B3 P1: switchGeneration (live)":

  test "service-only diff is applied live, current pointer flips":
    let state = freshStateDir("switch-live")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard confirmStagedGeneration(state)
    # Now switch from 2 back to 1 — only service state differs.
    var so: SwitchOptions
    so.stateDir = state
    so.bootDir = state / "boot"
    so.skipUnitRestart = true
    let outcome = switchGeneration(1, so)
    check outcome.mode == smLive
    check outcome.toGeneration == 1
    check outcome.fromGeneration == 2
    check readCurrentGeneration(state) == 1
    check outcome.unitsToReload.len > 0

suite "B3 P1: switchGeneration (staged-for-reboot)":

  test "kernel change requires reboot; staged-next records target":
    let state = freshStateDir("switch-reboot")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, KernelChangedConfigBody, 1_700_001_000)
    discard confirmStagedGeneration(state)
    # Switch back to gen 1 — kernel reverts; reboot required.
    var so: SwitchOptions
    so.stateDir = state
    so.bootDir = state / "boot"
    so.skipUnitRestart = true
    let outcome = switchGeneration(1, so)
    check outcome.mode == smStaged
    check outcome.toGeneration == 1
    check "kernel" in outcome.reasonForReboot
    # Current pointer must NOT have moved yet.
    check readCurrentGeneration(state) == 2
    # Staged-next must reference the target.
    let staged = readFile(stagedNextPathFor(state)).strip()
    check staged == "1"

suite "B3 P1: rollbackGeneration":

  test "default rollback flips to immediately previous generation":
    let state = freshStateDir("rollback-1step")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard confirmStagedGeneration(state)
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot"
    ro.skipUnitRestart = true
    let outcome = rollbackGeneration(ro)
    check outcome.switch.toGeneration == 1
    check outcome.switch.fromGeneration == 2

  test "rollback fails when only one generation is recorded":
    let state = freshStateDir("rollback-noprev")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot"
    ro.skipUnitRestart = true
    expect ENoGenerationAvailable:
      discard rollbackGeneration(ro)

suite "B3 P1: gcGenerations":

  test "gc --older-than=0 drops every non-current/non-staged generation":
    let state = freshStateDir("gc-zero")
    # 3 generations, each ~1000 s apart.
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, KernelChangedConfigBody, 1_700_002_000)
    discard confirmStagedGeneration(state)
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(seconds = 0)
    let res = gcGenerations(go)
    check res.entries.len == 3
    # Gen 1 + Gen 2 should be eligible (older than now); but Gen 3 is
    # current AND most-recent, so kept. Gen 2 is not current/staged,
    # so dropped. Gen 1 same.
    var dropped: seq[int]
    for e in res.entries:
      if e.dropped: dropped.add e.number
    check 1 in dropped
    check 2 in dropped
    check 3 notin dropped
    check not dirExists(state / "generations" / "1")
    check not dirExists(state / "generations" / "2")
    check dirExists(state / "generations" / "3")

  test "gc keeps the staged-next generation":
    let state = freshStateDir("gc-staged")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    # Generation 2 is now staged-next (no confirm).
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(seconds = 0)
    let res = gcGenerations(go)
    # Gen 1 = current = kept; Gen 2 = staged + most-recent = kept.
    var kept: seq[int]
    for e in res.entries:
      if not e.dropped: kept.add e.number
    check 1 in kept
    check 2 in kept

suite "B3 P2: risk fixes":

  test "risk #1: concurrent acquireApplyLock blocks the second caller":
    let state = freshStateDir("lock-concurrent")
    var lock1 = acquireApplyLock(state)
    var raised = false
    try:
      var lock2 = acquireApplyLock(state, timeoutSeconds = 1)
      releaseApplyLock(lock2)
    except ESystemApplyBusy:
      raised = true
    releaseApplyLock(lock1)
    check raised

  test "risk #4: repairPartialApply drops half-written directories":
    let state = freshStateDir("repair-partial")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    # Simulate a crash mid-apply: create generations/2/ with no
    # manifest.txt + a dangling 'boot/' sub-tree.
    let bad = state / "generations" / "2"
    createDir(bad / "boot")
    writeFile(bad / "boot" / "vmlinuz", "fake")
    let res = repairPartialApply(state)
    check res.removedCount >= 1
    check not dirExists(bad)
    var sawPartial = false
    for f in res.findings:
      if f.kind == rrkPartial: sawPartial = true
    check sawPartial

  test "risk #4: applyTransitions is idempotent after repair":
    let state = freshStateDir("repair-recovery")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    # Crash a future gen 2.
    let bad = state / "generations" / "2"
    createDir(bad)
    # Now re-apply a non-trivial change — pipeline must repair first,
    # then record generation 2 cleanly.
    let g2 = applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    check g2 == 2
    check fileExists(state / "generations" / "2" / "manifest.txt")

  test "risk #5: repair surfaces orphan staged-next":
    let state = freshStateDir("repair-orphan-staged")
    discard applyConfig(state, "", 1_700_000_000)
    # staged-next points at gen 1 (not yet confirmed). Manually delete
    # the gen directory to simulate the orphan.
    removeDir(state / "generations" / "1")
    let res = repairPartialApply(state)
    var sawOrphan = false
    for f in res.findings:
      if f.kind == rrkOrphanStaged: sawOrphan = true
    check sawOrphan
    check not fileExists(stagedNextPathFor(state))

  test "risk #6: single-gen grub menu omits boot-prev":
    let state = freshStateDir("grub-single-gen")
    discard applyConfig(state, "", 1_700_000_000)
    let inputs = enumerateGenerations(state)
    let menu = generateGrubMenu(inputs, 1)
    check "set fallback=" notin menu
    check "reproos-boot-prev" notin menu

  test "risk #7: two-gen grub menu emits set fallback":
    let state = freshStateDir("grub-two-gen")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    let inputs = enumerateGenerations(state)
    let menu = generateGrubMenu(inputs, 2)
    check "set fallback=\"reproos-boot-prev\"" in menu

suite "B3 P1: bootFailureAutoRollback":

  test "clears staged-next and flips GRUB default back to current":
    let state = freshStateDir("auto-rollback")
    discard applyConfig(state, "", 1_700_000_000)
    discard confirmStagedGeneration(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    check readCurrentGeneration(state) == 1
    check readFile(stagedNextPathFor(state)).strip == "2"
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot"
    ao.deadlineSeconds = 60
    let outcome = bootFailureAutoRollback(ao)
    check outcome.triggered
    check outcome.fromGeneration == 2
    check outcome.toGeneration == 1
    check not fileExists(stagedNextPathFor(state))
    # GRUB menu's default flipped back to gen 1.
    let grub = readFile(state / "boot" / "grub" / "grub.cfg")
    check "set default=\"reproos-gen-1\"" in grub

# ---------------------------------------------------------------------------
# Contract tests added from a mutation pass over ``repro_system_rollback``
# (docs/mutation-registers/2026-12-10-system-rollback.md). Each case pins
# one promise of the module's public surface: which generation becomes
# current or staged, what lands in GRUB and in ``staged-next``, which units
# are reloaded, what ``--dry-run`` leaves alone, and what ``gc`` keeps.
# ---------------------------------------------------------------------------

const CmdlineChangedConfigBody = """
system reproosSampleConfig:
  kernel = reproosKernel

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
    "quiet",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    disable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
"""

const KernelAndCmdlineChangedConfigBody = """
system reproosSampleConfig:
  kernel = reproosKernelHardened

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
    "quiet",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "serial-getty@ttyS0.service"
    disable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
"""

# Drops ``serial-getty@ttyS0.service`` and adds ``systemd-timesyncd.service``
# relative to the sample configuration; nothing else differs.
const UnitsAddedAndRemovedConfigBody = """
system reproosSampleConfig:
  kernel = reproosKernel

  kernel_cmdline = [
    "console=ttyS0,115200n8",
    "init=/sbin/init",
    "rw",
  ]

  packages = [
    coreutils,
    bash,
    systemd,
    package(apt, "vim", snapshot = "debian/bookworm/20260601T000000Z"),
  ]

  users:
    user "root":
      shell = bash
      password_hash = "$y$j9T$rootpw"
    user "ada":
      shell = bash
      groups = ["wheel", "video", "audio"]
      home_dir = "/home/ada"

  services:
    enable "systemd-networkd.service"
    enable "systemd-timesyncd.service"
    disable "systemd-resolved.service"

  mounts:
    mount "/", source = "LABEL=reproos-root", fstype = "ext4", options = "ro,relatime"
    mount "/boot", source = "LABEL=reproos-boot", fstype = "vfat", options = "umask=0077"
"""

proc applyConfirmed(state, configBody: string; ts: int64): int =
  result = applyConfig(state, configBody, ts)
  discard confirmStagedGeneration(state)

proc switchOpts(state, bootDir: string): SwitchOptions =
  result.stateDir = state
  result.bootDir = bootDir
  result.skipUnitRestart = true

proc grubDefault(bootDir: string): string =
  ## The ``set default=...`` line of ``<bootDir>/grub/grub.cfg``.
  for line in readFile(bootDir / "grub" / "grub.cfg").splitLines:
    if line.startsWith("set default="): return line
  ""

suite "B3 contract: switchGeneration":

  test "switching to the current generation is a no-op that writes nothing":
    let state = freshStateDir("c-switch-noop")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    let boot = state / "boot-switch"
    let outcome = switchGeneration(2, switchOpts(state, boot))
    check outcome.mode == smNoOp
    check outcome.fromGeneration == 2
    check outcome.toGeneration == 2
    check outcome.unitsToReload.len == 0
    check readCurrentGeneration(state) == 2
    check not fileExists(boot / "grub" / "grub.cfg")

  test "re-selecting current while another generation is staged discards the staged one":
    let state = freshStateDir("c-switch-unstage")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    check readFile(stagedNextPathFor(state)).strip == "2"
    let boot = state / "boot-switch"
    let outcome = switchGeneration(1, switchOpts(state, boot))
    check outcome.mode == smLive
    check readCurrentGeneration(state) == 1
    check not fileExists(stagedNextPathFor(state))
    check grubDefault(boot) == "set default=\"reproos-gen-1\""
    let summaries = listGenerations(state)
    check summaries[0].marker == gmCurrent
    check summaries[1].marker == gmNone

  test "an unrecorded generation number is refused with the known ones":
    let state = freshStateDir("c-switch-unknown")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    var refused = false
    try:
      discard switchGeneration(7, switchOpts(state, state / "boot"))
    except EUnknownGeneration as e:
      refused = true
      check e.generationNumber == 7
      check e.known == @[1, 2]
    check refused
    check readCurrentGeneration(state) == 2

  test "a generation directory without a manifest is not a switch target":
    let state = freshStateDir("c-switch-partial")
    discard applyConfirmed(state, "", 1_700_000_000)
    createDir(state / "generations" / "6")
    expect EUnknownGeneration:
      discard switchGeneration(6, switchOpts(state, state / "boot"))
    check readCurrentGeneration(state) == 1
    check not fileExists(stagedNextPathFor(state))

  test "a live switch reloads exactly the units whose state differs":
    let state = freshStateDir("c-switch-units-state")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    let outcome = switchGeneration(1, switchOpts(state, state / "boot"))
    check outcome.mode == smLive
    check outcome.unitsToReload == @["systemd-resolved.service"]

  test "a live switch reloads units present in only one of the two generations":
    let state = freshStateDir("c-switch-units-added")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, UnitsAddedAndRemovedConfigBody, 1_700_001_000)
    let outcome = switchGeneration(1, switchOpts(state, state / "boot"))
    check outcome.mode == smLive
    check "serial-getty@ttyS0.service" in outcome.unitsToReload
    check "systemd-timesyncd.service" in outcome.unitsToReload
    check "systemd-networkd.service" notin outcome.unitsToReload
    check "systemd-resolved.service" notin outcome.unitsToReload

  test "a live switch writes the GRUB menu into bootDir with the target as default":
    let state = freshStateDir("c-switch-live-grub")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard applyConfirmed(state, "", 1_700_002_000)
    let boot = state / "boot-elsewhere"
    let outcome = switchGeneration(2, switchOpts(state, boot))
    check outcome.mode == smLive
    check readCurrentGeneration(state) == 2
    check grubDefault(boot) == "set default=\"reproos-gen-2\""

  test "a staged switch points GRUB at the target and leaves current alone":
    let state = freshStateDir("c-switch-staged-grub")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, KernelChangedConfigBody, 1_700_001_000)
    discard applyConfirmed(state, "", 1_700_002_000)
    let boot = state / "boot-elsewhere"
    let outcome = switchGeneration(2, switchOpts(state, boot))
    check outcome.mode == smStaged
    check readCurrentGeneration(state) == 3
    check readFile(stagedNextPathFor(state)).strip == "2"
    check grubDefault(boot) == "set default=\"reproos-gen-2\""

  test "a kernel command-line change alone is staged for reboot":
    let state = freshStateDir("c-switch-cmdline")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, CmdlineChangedConfigBody, 1_700_001_000)
    let outcome = switchGeneration(1, switchOpts(state, state / "boot"))
    check outcome.mode == smStaged
    check "cmdline" in outcome.reasonForReboot
    check readCurrentGeneration(state) == 2
    check readFile(stagedNextPathFor(state)).strip == "1"

  test "the reboot reason names the kernel transition, from current to target":
    let state = freshStateDir("c-switch-kernel-reason")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, KernelAndCmdlineChangedConfigBody, 1_700_001_000)
    let summaries = listGenerations(state)
    let targetKernel = summaries[0].kernelName
    let currentKernel = summaries[1].kernelName
    check targetKernel != currentKernel
    let outcome = switchGeneration(1, switchOpts(state, state / "boot"))
    check outcome.mode == smStaged
    check outcome.reasonForReboot ==
      "kernel changed: " & currentKernel & " -> " & targetKernel

  test "forceReboot stages a switch that could have been live":
    let state = freshStateDir("c-switch-force")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    var so = switchOpts(state, state / "boot")
    so.forceReboot = true
    let outcome = switchGeneration(1, so)
    check outcome.mode == smStaged
    check outcome.reasonForReboot == "reboot requested"
    check readCurrentGeneration(state) == 2
    check readFile(stagedNextPathFor(state)).strip == "1"

  test "with no confirmed generation the first switch is live, whatever the kernel":
    let state = freshStateDir("c-switch-first")
    discard applyConfig(state, "", 1_700_000_000)
    check readCurrentGeneration(state) == 0
    let outcome = switchGeneration(1, switchOpts(state, state / "boot"))
    check outcome.mode == smLive
    check outcome.fromGeneration == 0
    check readCurrentGeneration(state) == 1
    check not fileExists(stagedNextPathFor(state))

  test "a dry-run staged switch writes neither staged-next nor GRUB":
    let state = freshStateDir("c-switch-dry-staged")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, KernelChangedConfigBody, 1_700_001_000)
    let boot = state / "boot-dry"
    var so = switchOpts(state, boot)
    so.dryRun = true
    let outcome = switchGeneration(1, so)
    check outcome.mode == smStaged
    check "kernel" in outcome.reasonForReboot
    check not fileExists(stagedNextPathFor(state))
    check not fileExists(boot / "grub" / "grub.cfg")
    check readCurrentGeneration(state) == 2

  test "a dry-run live switch reports the units but moves nothing":
    let state = freshStateDir("c-switch-dry-live")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    let boot = state / "boot-dry"
    var so = switchOpts(state, boot)
    so.dryRun = true
    let outcome = switchGeneration(1, so)
    check outcome.mode == smLive
    check outcome.unitsToReload == @["systemd-resolved.service"]
    check not outcome.daemonReloadInvoked
    check outcome.unitsRestarted.len == 0
    check readCurrentGeneration(state) == 2
    check not fileExists(boot / "grub" / "grub.cfg")

  test "an unparsable staged-next means nothing is staged":
    let state = freshStateDir("c-staged-garbage")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    writeFile(stagedNextPathFor(state), "not-a-number\n")
    let summaries = listGenerations(state)
    check summaries[0].marker == gmNone
    check summaries[1].marker == gmCurrent
    check switchGeneration(2, switchOpts(state, state / "boot")).mode == smNoOp
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot"
    check not bootFailureAutoRollback(ao).triggered


proc droppedNumbers(res: GcResult): seq[int] =
  for e in res.entries:
    if e.dropped: result.add e.number

proc entryFor(res: GcResult; n: int): GcEntry =
  for e in res.entries:
    if e.number == n: return e
  raise newException(KeyError, "no gc entry for generation " & $n)

suite "B3 contract: rollbackGeneration":

  proc threeGenerations(label: string): string =
    result = freshStateDir(label)
    discard applyConfirmed(result, "", 1_700_000_000)
    discard applyConfirmed(result, ServiceOnlyConfigBody, 1_700_001_000)
    discard applyConfirmed(result, "", 1_700_002_000)

  test "--steps=2 goes back two generations":
    let state = threeGenerations("c-rollback-steps2")
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot"
    ro.skipUnitRestart = true
    ro.steps = 2
    let outcome = rollbackGeneration(ro)
    check outcome.switch.fromGeneration == 3
    check outcome.switch.toGeneration == 1
    check readCurrentGeneration(state) == 1

  test "steps beyond the recorded history stop at the oldest generation":
    for steps in [3, 10]:
      let state = threeGenerations("c-rollback-clamp-" & $steps)
      var ro: RollbackOptions
      ro.stateDir = state
      ro.bootDir = state / "boot"
      ro.skipUnitRestart = true
      ro.steps = steps
      let outcome = rollbackGeneration(ro)
      check outcome.switch.toGeneration == 1
      check readCurrentGeneration(state) == 1

  test "rolling back from the oldest generation is refused":
    let state = freshStateDir("c-rollback-oldest")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard switchGeneration(1, switchOpts(state, state / "boot"))
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot"
    ro.skipUnitRestart = true
    expect ENoGenerationAvailable:
      discard rollbackGeneration(ro)
    check readCurrentGeneration(state) == 1

  test "a dry-run rollback reports the target and moves nothing":
    let state = threeGenerations("c-rollback-dry")
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot-dry"
    ro.skipUnitRestart = true
    ro.dryRun = true
    let outcome = rollbackGeneration(ro)
    check outcome.switch.toGeneration == 2
    check readCurrentGeneration(state) == 3
    check not fileExists(state / "boot-dry" / "grub" / "grub.cfg")

  test "rollback writes the GRUB menu into the bootDir it was given":
    let state = threeGenerations("c-rollback-bootdir")
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot-elsewhere"
    ro.skipUnitRestart = true
    let outcome = rollbackGeneration(ro)
    check outcome.switch.toGeneration == 2
    check grubDefault(state / "boot-elsewhere") ==
      "set default=\"reproos-gen-2\""

suite "B3 contract: listGenerations":

  test "a summary carries what the generation's manifest records":
    let state = freshStateDir("c-list-fields")
    let cfgPath = writeTmpConfig(state / "cfg", KernelChangedConfigBody)
    var opts: ApplyOptions
    opts.stateDir = state
    opts.bootDir = state / "boot"
    opts.runtimeDir = state / "run"
    opts.activationTimestamp = 1_700_000_000
    discard planApplyRecord(parseSystemConfigFile(cfgPath), opts)
    let manifestPath = state / "generations" / "1" / "manifest.txt"
    let m = parseManifest(readFile(manifestPath))
    let summaries = listGenerations(state)
    check summaries.len == 1
    let s = summaries[0]
    check s.number == 1
    check s.activationTimestamp == 1_700_000_000
    check s.activationTimeIso == "2023-11-14T22:13:20Z"
    check s.kernelName.len > 0
    check s.kernelName == m.kernel.name
    check s.cmdlineParts == @["console=ttyS0,115200n8", "init=/sbin/init", "rw"]
    check s.packageCount == 4
    check s.userCount == 2
    check s.serviceCount == 3
    check s.mountCount == 2
    check s.sourceConfigPath.len > 0
    check s.sourceConfigPath == m.sourceConfigPath

  test "generations are listed in ascending numeric order past nine":
    let state = freshStateDir("c-list-order")
    for i in 0 ..< 12:
      discard applyConfirmed(state,
        (if i mod 2 == 0: "" else: ServiceOnlyConfigBody),
        1_700_000_000 + int64(i) * 1000)
    var numbers: seq[int]
    for s in listGenerations(state): numbers.add s.number
    check numbers == @[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]

  test "a generation whose manifest is malformed is not listed":
    let state = freshStateDir("c-list-malformed")
    discard applyConfirmed(state, "", 1_700_000_000)
    createDir(state / "generations" / "5")
    writeFile(state / "generations" / "5" / "manifest.txt", "not a manifest\n")
    let summaries = listGenerations(state)
    check summaries.len == 1
    check summaries[0].number == 1

suite "B3 contract: gcGenerations":

  test "gc over an empty state directory decides nothing":
    let state = freshStateDir("c-gc-empty")
    var go: GcOptions
    go.stateDir = state
    let res = gcGenerations(go)
    check res.entries.len == 0
    check res.droppedCount == 0
    check res.keptCount == 0

  test "gc keeps current and the newest generation, and says why for each":
    let state = freshStateDir("c-gc-reasons")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard applyConfirmed(state, "", 1_700_002_000)
    discard switchGeneration(1, switchOpts(state, state / "boot"))
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(seconds = 0)
    let res = gcGenerations(go)
    check res.entries.len == 3
    check res.droppedCount == 1
    check res.keptCount == 2
    check entryFor(res, 1).reason == gdrKeptCurrent
    check entryFor(res, 2).reason == gdrOlderThanCutoff
    check entryFor(res, 2).dropped
    check entryFor(res, 2).path == generationDirFor(state, 2)
    check entryFor(res, 3).reason == gdrKeptMostRecent
    check droppedNumbers(res) == @[2]
    check dirExists(state / "generations" / "1")
    check not dirExists(state / "generations" / "2")
    check dirExists(state / "generations" / "3")

  test "gc keeps a staged generation that is not the newest":
    let state = freshStateDir("c-gc-staged-middle")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard applyConfirmed(state, "", 1_700_002_000)
    var so = switchOpts(state, state / "boot")
    so.forceReboot = true
    discard switchGeneration(2, so)
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(seconds = 0)
    let res = gcGenerations(go)
    check entryFor(res, 1).reason == gdrOlderThanCutoff
    check entryFor(res, 2).reason == gdrKeptStaged
    check entryFor(res, 3).reason == gdrKeptCurrent
    check droppedNumbers(res) == @[1]
    check dirExists(state / "generations" / "2")

  test "gc keeps generations activated inside the cutoff":
    let state = freshStateDir("c-gc-cutoff")
    let now = getTime().toUnix
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, now - 120)
    discard applyConfirmed(state, "", now - 60)
    discard switchGeneration(1, switchOpts(state, state / "boot"))
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(hours = 1)
    let res = gcGenerations(go)
    check entryFor(res, 2).reason == gdrKeptInsideCutoff
    check not entryFor(res, 2).dropped
    check droppedNumbers(res).len == 0
    check dirExists(state / "generations" / "2")

  test "a dry-run gc reports the drops and deletes nothing":
    let state = freshStateDir("c-gc-dry")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard applyConfirmed(state, "", 1_700_002_000)
    var go: GcOptions
    go.stateDir = state
    go.olderThan = initDuration(seconds = 0)
    go.dryRun = true
    let res = gcGenerations(go)
    check droppedNumbers(res) == @[1, 2]
    check res.droppedCount == 2
    check dirExists(state / "generations" / "1")
    check dirExists(state / "generations" / "2")

suite "B3 contract: bootFailureAutoRollback":

  test "with nothing staged the watchdog changes nothing":
    let state = freshStateDir("c-watchdog-idle")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot-watchdog"
    let outcome = bootFailureAutoRollback(ao)
    check not outcome.triggered
    check not fileExists(state / "boot-watchdog" / "grub" / "grub.cfg")
    check readCurrentGeneration(state) == 2

  test "a dry-run watchdog reports the rollback and keeps staged-next":
    let state = freshStateDir("c-watchdog-dry")
    discard applyConfirmed(state, "", 1_700_000_000)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot-watchdog"
    ao.dryRun = true
    let outcome = bootFailureAutoRollback(ao)
    check outcome.triggered
    check outcome.fromGeneration == 2
    check outcome.toGeneration == 1
    check readFile(stagedNextPathFor(state)).strip == "2"
    check not fileExists(state / "boot-watchdog" / "grub" / "grub.cfg")

  test "with no confirmed generation the GRUB default stays on a recorded one":
    let state = freshStateDir("c-watchdog-unconfirmed")
    discard applyConfig(state, "", 1_700_000_000)
    check readCurrentGeneration(state) == 0
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot-watchdog"
    let outcome = bootFailureAutoRollback(ao)
    check outcome.triggered
    check not fileExists(stagedNextPathFor(state))
    check grubDefault(state / "boot-watchdog") ==
      "set default=\"reproos-gen-1\""
