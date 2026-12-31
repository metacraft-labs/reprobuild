## B3 P1 + P2 unit tests for ``repro_system_rollback``.
##
## Drives the rollback / switch / list / gc / repair primitives against
## temporary state directories. The pipeline+grub regression tests in
## ``libs/repro_system_apply/tests/t_b2_pipeline.nim`` cover the apply
## side; this suite covers what B3 adds on top.

import std/[algorithm, os, strutils, times, unittest]

import repro_system_apply
import repro_system_rollback
import repro_test_support/reasoned_skip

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

proc plantBootFiles(rec: GenerationManifest) =
  ## Put the least that counts as a kernel and an initramfs where `apply`
  ## records placeholders.
  writeFile(rec.kernelPath, repeat('\0', 0x1FE) & "\x55\xAA..HdrS")
  writeFile(rec.initrdPath, "070701")

proc applyConfig(state: string; configBody: string; ts: int64;
                 bootable = true): int =
  let cfgPath = if configBody.len == 0: SampleConfigPath
                else: writeTmpConfig(state / "cfg-" & $ts, configBody)
  let cfg = parseSystemConfigFile(cfgPath)
  var opts: ApplyOptions
  opts.stateDir = state
  opts.bootDir = state / "boot"
  opts.runtimeDir = state / "run"
  opts.activationTimestamp = ts
  let rec = planApplyRecord(cfg, opts)
  if bootable: plantBootFiles(rec)
  rec.manifest.generationNumber

proc bootStaged(state: string): ConfirmResult =
  ## What a later boot of the staged generation does.
  let staged = stagedNextPathFor(state)
  let n = if fileExists(staged): parseInt(readFile(staged).strip()) else: 0
  confirmStagedGeneration(state, RunningBoot(generation: n, bootId: "a later boot"))

suite "B3 P1: listGenerations":

  test "lists every recorded generation with current/staged markers":
    let state = freshStateDir("list-basic")
    let n1 = applyConfig(state, "", 1_700_000_000)
    discard bootStaged(state)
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
    discard bootStaged(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard bootStaged(state)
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
    discard bootStaged(state)
    discard applyConfig(state, KernelChangedConfigBody, 1_700_001_000)
    discard bootStaged(state)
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
    discard bootStaged(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard bootStaged(state)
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
    discard bootStaged(state)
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
    discard bootStaged(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    discard bootStaged(state)
    discard applyConfig(state, KernelChangedConfigBody, 1_700_002_000)
    discard bootStaged(state)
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
    discard bootStaged(state)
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
    discard bootStaged(state)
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
    discard bootStaged(state)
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
    discard bootStaged(state)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    let inputs = enumerateGenerations(state)
    let menu = generateGrubMenu(inputs, 2)
    check "set fallback=\"reproos-boot-prev\"" in menu

suite "B3 P1: bootFailureAutoRollback":

  test "clears staged-next and flips GRUB default back to current":
    let state = freshStateDir("auto-rollback")
    discard applyConfig(state, "", 1_700_000_000)
    discard bootStaged(state)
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
  discard bootStaged(state)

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

proc withInstallerMenu(label: string; bootable: openArray[bool]): string =
  ## Generations 1 and 2 confirmed, 3 staged, each with the boot files it
  ## is said to have, and the menu of an installer in ``boot``.
  result = freshStateDir(label)
  for i, real in bootable:
    discard applyConfig(result,
      (if i mod 2 == 0: "" else: ServiceOnlyConfigBody),
      1_700_000_000 + int64(i) * 1000, real)
    if i < 2: discard bootStaged(result)
  writeFile(didNotBootPathFor(result, 1), "")
  createDir(result / "boot" / "grub")
  writeFile(result / "boot" / "grub" / "grub.cfg", "the installer's menu\n")

proc filesOf(state: string): seq[(string, string)] =
  ## Every file with its content, but for the locks.
  for path in walkDirRec(state, relative = true):
    if not path.startsWith("locks"):
      result.add (path, readFile(state / path))
  result.add ("current", $readCurrentGeneration(state))
  result.sort()

suite "B3 contract: a menu that does not boot":

  test "a switch is refused before anything changes":
    let state = withInstallerMenu("c-refuse-switch", [false, false, false])
    let before = filesOf(state)
    for reboot in [false, true]:
      var so = switchOpts(state, state / "boot")
      so.forceReboot = reboot
      expect EUnbootableMenu:
        discard switchGeneration(1, so)
      check filesOf(state) == before

  test "going back to current drops what is staged and keeps the menu":
    # Nothing recorded boots, so the installer's menu must stay. The flag
    # must still go, or no command could undo a staging.
    let state = withInstallerMenu("c-refuse-drop", [false, false, false])
    var so = switchOpts(state, state / "boot")
    so.forceReboot = true
    expect EUnbootableMenu:
      discard switchGeneration(2, so)
    check readFile(stagedNextPathFor(state)).strip == "3"
    so.forceReboot = false
    check switchGeneration(2, so).toGeneration == 2
    check not fileExists(stagedNextPathFor(state))
    check readCurrentGeneration(state) == 2
    check readFile(state / "boot" / "grub" / "grub.cfg") ==
      "the installer's menu\n"

  test "going back to current takes the staged generation out of the default":
    # The menu has these entries already; only its default changes.
    let state = withInstallerMenu("c-refuse-drop-default", [false, false, false])
    writeFile(state / "boot" / "grub" / "grub.cfg",
      generateGrubMenu(enumerateGenerations(state), 3))
    check switchGeneration(2, switchOpts(state, state / "boot")).toGeneration == 2
    check not fileExists(stagedNextPathFor(state))
    check grubDefault(state / "boot") == "set default=\"reproos-gen-2\""

  test "a switch that cannot list the generations changes nothing":
    let state = withInstallerMenu("c-refuse-unlisted", [true, true, true])
    let root = generationsRoot(state)
    let menu = readFile(state / "boot" / "grub" / "grub.cfg")
    let staged = readFile(stagedNextPathFor(state))
    # Mode 0300: the names cannot be listed, what is there opens by name.
    setFilePermissions(root, {fpUserWrite, fpUserExec})
    var listed = false
    for _ in walkDir(root): listed = true
    if listed:                                  # root, or Windows
      setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
      skip("this account can list a directory without the right to")
    else:
      var watchdog: AutoRollbackOptions
      watchdog.stateDir = state
      watchdog.bootDir = state / "boot"
      try:
        expect OSError:
          discard switchGeneration(1, switchOpts(state, state / "boot"))
        expect OSError:
          discard bootFailureAutoRollback(watchdog)
      finally:
        setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
      check readFile(state / "boot" / "grub" / "grub.cfg") == menu
      check readFile(stagedNextPathFor(state)) == staged
      check readCurrentGeneration(state) == 2

  test "a generation that cannot be read does not hold a staged one in place":
    # Generation 1, which is another one, or 3, the staged one, is closed.
    # The menu keeps its entries and goes back to generation 2.
    for (confirming, shut) in [(false, 1), (true, 1), (false, 3), (true, 3)]:
      let state = withInstallerMenu("c-give-up-" & $confirming & $shut,
        [true, true, true])
      let menu = state / "boot" / "grub" / "grub.cfg"
      writeFile(menu, generateGrubMenu(enumerateGenerations(state), 3))
      let closed = generationDirFor(state, shut)
      setFilePermissions(closed, {})
      if fileExists(closed / ManifestFileName):   # root, or Windows
        setFilePermissions(closed, {fpUserRead, fpUserWrite, fpUserExec})
        skip("this account can read a directory without the right to")
        break
      try:
        if confirming:
          let r = confirmBootedGeneration(ConfirmOptions(stateDir: state,
            bootDir: state / "boot",
            boot: RunningBoot(generation: 2, bootId: "a later boot"),
            lockTimeoutSeconds: 1))
          check r.kind == ckOtherGeneration
        else:
          discard switchGeneration(2, switchOpts(state, state / "boot"))
      finally:
        setFilePermissions(closed, {fpUserRead, fpUserWrite, fpUserExec})
      check grubDefault(state / "boot") == "set default=\"reproos-gen-2\""
      check "--id 'reproos-gen-" & $shut & "'" in readFile(menu)
      check not fileExists(stagedNextPathFor(state))

  test "gc drops nothing when a manifest cannot be read":
    let state = withInstallerMenu("c-gc-unread", [true, true, true])
    let closed = generationDirFor(state, 3) / ManifestFileName
    let was = getFilePermissions(closed)
    setFilePermissions(closed, {})
    var file: File
    if open(file, closed):                      # root, or Windows
      close(file)
      setFilePermissions(closed, was)
      skip("this account can read a file without the right to")
    else:
      var go: GcOptions
      go.stateDir = state
      go.olderThan = initDuration(seconds = 0)
      try:
        expect IOError:
          discard gcGenerations(go)
      finally:
        setFilePermissions(closed, was)
      check dirExists(generationDirFor(state, 1))
      # Control: readable again, the oldest one goes.
      discard gcGenerations(go)
      check not dirExists(generationDirFor(state, 1))

  test "a drop that cannot write the menu keeps the generation staged":
    # Without the flag a second try would find nothing to do, and GRUB
    # would still start the staged generation.
    let state = withInstallerMenu("c-refuse-drop-failed", [false, false, false])
    let folder = state / "boot" / "grub"
    writeFile(folder / "grub.cfg",
      generateGrubMenu(enumerateGenerations(state), 3))
    setFilePermissions(folder, {fpUserRead, fpUserExec})
    defer: setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})
    var file: File
    if open(file, folder / "probe", fmWrite):   # root, or Windows
      close(file)
      skip("this account can write to a read-only folder")
    else:
      expect IOError:
        discard switchGeneration(2, switchOpts(state, state / "boot"))
      check fileExists(stagedNextPathFor(state))

  test "a dry-run switch is refused as well":
    let state = withInstallerMenu("c-refuse-dry-switch", [false, false, false])
    var so = switchOpts(state, state / "boot")
    so.dryRun = true
    expect EUnbootableMenu:
      discard switchGeneration(1, so)

  test "a rollback is refused before anything changes":
    let state = withInstallerMenu("c-refuse-rollback", [false, false, false])
    let before = filesOf(state)
    var ro: RollbackOptions
    ro.stateDir = state
    ro.bootDir = state / "boot"
    ro.skipUnitRestart = true
    expect EUnbootableMenu:
      discard rollbackGeneration(ro)
    check filesOf(state) == before

  test "a watchdog is refused and the generation stays staged":
    let state = withInstallerMenu("c-refuse-watchdog", [false, false, false])
    let before = filesOf(state)
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot"
    expect EUnbootableMenu:
      discard bootFailureAutoRollback(ao)
    check filesOf(state) == before

  test "a dry-run watchdog is refused as well":
    let state = withInstallerMenu("c-refuse-dry-watchdog", [false, false, false])
    var ao: AutoRollbackOptions
    ao.stateDir = state
    ao.bootDir = state / "boot"
    ao.dryRun = true
    expect EUnbootableMenu:
      discard bootFailureAutoRollback(ao)

  test "an entry that is not the target counts, and the refusal names it":
    let state = withInstallerMenu("c-refuse-other", [false, true, true])
    var refusal = ""
    try: discard switchGeneration(3, switchOpts(state, state / "boot"))
    except EUnbootableMenu as e: refusal = e.msg
    let boot = "generation 1: " & generationDirFor(state, 1) / "boot"
    check (boot / "vmlinuz is not a Linux kernel") in refusal
    check (boot / "initrd.img is not an initramfs") in refusal
    check "generation 2" notin refusal
    check "build the configuration with a real kernel and initramfs" in refusal
    check "Keep the boot menu you have" in refusal

  test "a generation without a kernel is refused":
    let state = withInstallerMenu("c-refuse-missing", [true, true, true])
    removeFile(generationDirFor(state, 2) / "boot" / "vmlinuz")
    var refusal = ""
    try: discard switchGeneration(3, switchOpts(state, state / "boot"))
    except EUnbootableMenu as e: refusal = e.msg
    check "vmlinuz cannot be read" in refusal
    check "build the configuration with a real kernel and initramfs" in refusal
    check "Every recorded generation needs them, the current one too" in refusal

  test "with real boot files the installer's menu is replaced":
    let state = withInstallerMenu("c-refuse-control", [true, true, true])
    check switchGeneration(3, switchOpts(state, state / "boot")).toGeneration == 3
    check grubDefault(state / "boot") == "set default=\"reproos-gen-3\""

  test "a boot of the fallback entry gives up a generation without a kernel":
    # The menu has these entries already: a refusal would only keep the
    # failed one as its default.
    let state = withInstallerMenu("c-refuse-confirm", [true, true, false])
    writeFile(state / "boot" / "grub" / "grub.cfg",
      generateGrubMenu(enumerateGenerations(state), 3))
    let r = confirmBootedGeneration(ConfirmOptions(stateDir: state,
      bootDir: state / "boot",
      boot: RunningBoot(generation: 2, bootId: "a later boot"),
      lockTimeoutSeconds: 1))
    check r.kind == ckOtherGeneration
    check grubDefault(state / "boot") == "set default=\"reproos-gen-2\""

proc confirmAs(state, bootDir: string; generation: int;
               bootId = "a later boot"): ConfirmResult =
  confirmBootedGeneration(ConfirmOptions(stateDir: state, bootDir: bootDir,
    boot: RunningBoot(generation: generation, bootId: bootId),
    lockTimeoutSeconds: 1))

proc namedByEntry(state, entryId: string; staged: int): int =
  ## The generation a boot of menu entry ``entryId`` names on its kernel
  ## command line.
  let menu = generateGrubMenu(enumerateGenerations(state), staged)
  let entry = menu[menu.find("--id '" & entryId & "'") .. ^1]
  for line in entry.splitLines:
    if line.strip.startsWith("linux "): return generationFromCmdline(line)

proc offer(state: string; generation: int) =
  ## Write the boot menu with ``generation`` as its default.
  createDir(state / "boot-confirm" / "grub")
  writeFile(state / "boot-confirm" / "grub" / "grub.cfg",
    generateGrubMenu(enumerateGenerations(state), generation))

proc stagedSecond(label: string): string =
  ## Generation 1 confirmed, generation 2 staged and offered by the menu.
  result = freshStateDir(label)
  discard applyConfirmed(result, "", 1_700_000_000)
  discard applyConfig(result, ServiceOnlyConfigBody, 1_700_001_000)
  offer(result, 2)

proc stagedNumber(state: string): string =
  if fileExists(stagedNextPathFor(state)):
    readFile(stagedNextPathFor(state)).strip
  else: "nothing"

suite "B3 contract: confirmBootedGeneration":

  test "a boot of the staged generation confirms it":
    let state = stagedSecond("c-confirm-boot")
    let r = confirmAs(state, state / "boot-confirm",
      namedByEntry(state, "reproos-gen-2", 2))
    check r.kind == ckPromoted
    check r.generationNumber == 2
    check readCurrentGeneration(state) == 2
    check stagedNumber(state) == "nothing"
    check not listGenerations(state)[1].didNotBoot

  test "a boot of the fallback entry gives the staged generation up":
    let state = stagedSecond("c-confirm-fallback")
    let r = confirmAs(state, state / "boot-confirm",
      namedByEntry(state, "reproos-boot-prev", 2))
    check r.kind == ckOtherGeneration
    check r.bootedGeneration == 1
    check readCurrentGeneration(state) == 1
    check stagedNumber(state) == "nothing"
    let listed = listGenerations(state)
    check listed[1].didNotBoot
    check not listed[0].didNotBoot
    check grubDefault(state / "boot-confirm") == "set default=\"reproos-gen-1\""

  test "a boot that names no generation settles nothing":
    let state = stagedSecond("c-confirm-unnamed")
    check confirmAs(state, state / "boot-confirm", 0).kind == ckUnknownBoot
    check readCurrentGeneration(state) == 1
    check stagedNumber(state) == "2"
    check not listGenerations(state)[1].didNotBoot

  test "a confirm before any reboot settles nothing":
    let state = stagedSecond("c-confirm-same-boot")
    writeStagedNext(state, 2, "this boot")
    for running in [1, 2]:
      let r = confirmAs(state, state / "boot-confirm", running, "this boot")
      check r.kind == ckNotRebooted
      check readCurrentGeneration(state) == 1
      check stagedNumber(state) == "2"

  test "without a record of the staging boot nothing is given up":
    let state = stagedSecond("c-confirm-no-record")
    removeFile(stagedBootIdPathFor(state))
    check confirmAs(state, state / "boot-confirm", 1).kind == ckUnknownBoot
    check stagedNumber(state) == "2"
    # The generation that is running can still be confirmed.
    check confirmAs(state, state / "boot-confirm", 2).kind == ckPromoted

  test "on a host without boot ids nothing is given up":
    let state = stagedSecond("c-confirm-no-boot-id")
    check confirmAs(state, state / "boot-confirm", 1, "").kind == ckUnknownBoot
    writeStagedNext(state, 2, "")   # staged on such a host, too
    check confirmAs(state, state / "boot-confirm", 1, "").kind == ckUnknownBoot
    check stagedNumber(state) == "2"
    check confirmAs(state, state / "boot-confirm", 2, "").kind == ckPromoted

  test "a generation the menu did not start by default is not given up":
    let state = stagedSecond("c-confirm-not-offered")
    offer(state, 1)
    check confirmAs(state, state / "boot-confirm", 1).kind == ckNotOffered
    check stagedNumber(state) == "2"
    check not listGenerations(state)[1].didNotBoot
    # The same when there is no menu at all.
    check confirmAs(state, state / "no-boot", 1).kind == ckNotOffered
    check not fileExists(state / "no-boot" / "grub" / "grub.cfg")

  test "an interrupted give-up is finished by the next boot":
    let state = stagedSecond("c-confirm-interrupted")
    offer(state, 1)
    writeFile(didNotBootPathFor(state, 2), "")
    check confirmAs(state, state / "boot-confirm", 1).kind == ckOtherGeneration
    check stagedNumber(state) == "nothing"

  test "a generation that boots after an interrupted give-up loses its mark":
    let state = stagedSecond("c-confirm-late-boot")
    writeFile(didNotBootPathFor(state, 2), "")
    check confirmAs(state, state / "boot-confirm", 2).kind == ckPromoted
    check not listGenerations(state)[1].didNotBoot

  test "a new try clears the mark":
    let state = stagedSecond("c-confirm-second-try")
    var so = switchOpts(state, state / "boot-confirm")
    for reboot in [true, false]:
      writeFile(didNotBootPathFor(state, 2), "")
      so.forceReboot = reboot
      so.dryRun = true
      discard switchGeneration(2, so)
      check listGenerations(state)[1].didNotBoot
      so.dryRun = false
      check switchGeneration(2, so).mode == (if reboot: smStaged else: smLive)
      check not listGenerations(state)[1].didNotBoot

  test "a staged switch records the boot it happened in":
    let state = stagedSecond("c-switch-boot-id")
    writeStagedNext(state, 2, "an earlier boot")
    var so = switchOpts(state, state / "boot-confirm")
    so.forceReboot = true
    check switchGeneration(2, so).mode == smStaged
    check readStagedBootId(state) == readRunningBoot().bootId

  test "with nothing confirmed the GRUB default goes to the generation that booted":
    let state = freshStateDir("c-confirm-first")
    discard applyConfig(state, "", 1_700_000_000)
    discard applyConfig(state, ServiceOnlyConfigBody, 1_700_001_000)
    offer(state, 2)
    check confirmAs(state, state / "boot-confirm", 1).kind == ckOtherGeneration
    check readCurrentGeneration(state) == 0
    check grubDefault(state / "boot-confirm") == "set default=\"reproos-gen-1\""

  test "a GRUB menu that cannot be written keeps the generation staged":
    let state = stagedSecond("c-confirm-no-grub")
    let menu = state / "boot-confirm" / "grub" / "grub.cfg"
    let before = readFile(menu)
    setFilePermissions(menu.parentDir, {fpUserRead, fpUserExec})
    defer: setFilePermissions(menu.parentDir,
      {fpUserRead, fpUserWrite, fpUserExec})
    var file: File
    if open(file, menu.parentDir / "probe", fmWrite):   # root, or Windows
      close(file)
      skip("this account can write to a read-only folder")
    else:
      expect IOError:
        discard confirmAs(state, state / "boot-confirm", 1)
      check stagedNumber(state) == "2"
      check readFile(menu) == before

  test "the GRUB menu is replaced as a whole, not written over":
    # A boot that ends while the menu is written must find the old one or
    # the new one. A second name of the old file shows that it stays whole.
    let state = stagedSecond("c-confirm-whole-menu")
    let menu = state / "boot-confirm" / "grub" / "grub.cfg"
    let before = readFile(menu)
    createHardlink(menu, state / "the-old-menu")
    check confirmAs(state, state / "boot-confirm", 1).kind == ckOtherGeneration
    check grubDefault(state / "boot-confirm") == "set default=\"reproos-gen-1\""
    check readFile(state / "the-old-menu") == before

  test "a GRUB menu that is a link stays one, and its target is written":
    when defined(windows):
      skip("making a link needs a privilege on Windows")
    else:
      let state = stagedSecond("c-confirm-linked-menu")
      let menu = state / "boot-confirm" / "grub" / "grub.cfg"
      moveFile(menu, state / "the-real-menu")
      createSymlink(state / "the-real-menu", menu)
      check confirmAs(state, state / "boot-confirm", 1).kind == ckOtherGeneration
      check symlinkExists(menu)
      check "set default=\"reproos-gen-1\"" in readFile(state / "the-real-menu")

  test "a confirm does not run beside an apply":
    let state = stagedSecond("c-confirm-lock")
    var held = acquireApplyLock(state)
    expect ESystemApplyBusy:
      discard confirmAs(state, state / "boot-confirm", 2)
    releaseApplyLock(held)
    check readCurrentGeneration(state) == 1
