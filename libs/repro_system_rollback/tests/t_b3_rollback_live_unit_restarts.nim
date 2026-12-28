## The live unit-restart pass of ``switchGeneration`` /
## ``rollbackGeneration``: ``systemctl daemon-reload`` followed by one
## ``systemctl restart`` per differing unit, skipped under
## ``skipUnitRestart`` and ``dryRun``.
##
## A stand-in ``systemctl`` is the only entry on ``PATH`` while each case
## runs, so no real unit is ever touched and the invocations can be read
## back. Kept apart from ``t_b3_rollback_unit.nim`` because swapping
## ``PATH`` mutates the process environment, which that pure unit suite
## does not. POSIX only: on Windows the switch never invokes ``systemctl``.
## Cases added from the mutation pass recorded in
## ``docs/mutation-registers/2026-12-10-system-rollback.md``.

import std/[os, strutils, unittest]

import repro_system_apply
import repro_system_rollback

const SampleConfigPath =
  currentSourcePath.parentDir.parentDir.parentDir.parentDir /
    "recipes" / "reproos-sample-config" / "configuration.nim"

proc freshStateDir(label: string): string =
  let base = getTempDir() / "reproos-b3-unit-restart-tests" / label
  removeDir(base)
  createDir(base)
  base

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

proc bootStaged(state: string): ConfirmResult =
  ## What a later boot of the staged generation does.
  let staged = stagedNextPathFor(state)
  let n = if fileExists(staged): parseInt(readFile(staged).strip()) else: 0
  confirmStagedGeneration(state, RunningBoot(generation: n, bootId: "a later boot"))

proc plantBootFiles(rec: GenerationManifest) =
  ## Put the least that counts as a kernel and an initramfs where `apply`
  ## records placeholders.
  writeFile(rec.kernelPath, repeat('\0', 0x1FE) & "\x55\xAA..HdrS")
  writeFile(rec.initrdPath, "070701")

proc applyConfirmed(state, configBody: string; ts: int64): int =
  let cfgPath =
    if configBody.len == 0: SampleConfigPath
    else:
      let dir = state / "cfg-" & $ts
      createDir(dir)
      writeFile(dir / "configuration.nim", configBody)
      dir / "configuration.nim"
  var opts: ApplyOptions
  opts.stateDir = state
  opts.bootDir = state / "boot"
  opts.runtimeDir = state / "run"
  opts.activationTimestamp = ts
  let rec = planApplyRecord(parseSystemConfigFile(cfgPath), opts)
  plantBootFiles(rec)
  result = rec.manifest.generationNumber
  discard bootStaged(state)

proc switchOpts(state: string): SwitchOptions =
  result.stateDir = state
  result.bootDir = state / "boot"
  result.skipUnitRestart = true

proc withFakeSystemctl(exitCode: int;
                       body: proc (logPath: string)): seq[string] =
  ## Runs ``body`` with ``PATH`` holding nothing but a stand-in
  ## ``systemctl`` that appends its arguments to a log and exits with
  ## ``exitCode``; returns the logged invocations. ``PATH`` is restored
  ## afterwards, and no real ``systemctl`` is reachable meanwhile.
  let dir = freshStateDir("fake-systemctl")
  let logPath = dir / "systemctl.log"
  let exe = dir / "systemctl"
  writeFile(exe, "#!/bin/sh\necho \"$@\" >> '" & logPath & "'\nexit " &
    $exitCode & "\n")
  setFilePermissions(exe, {fpUserRead, fpUserWrite, fpUserExec})
  let savedPath = getEnv("PATH")
  putEnv("PATH", dir)
  try:
    body(logPath)
  finally:
    putEnv("PATH", savedPath)
  if fileExists(logPath):
    for line in readFile(logPath).splitLines:
      if line.len > 0: result.add line

when not defined(windows):
  suite "B3 contract: live unit restarts":

    test "a live switch runs daemon-reload, then restarts each differing unit":
      let state = freshStateDir("c-units-restart")
      discard applyConfirmed(state, "", 1_700_000_000)
      discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
      var outcome: SwitchResult
      let calls = withFakeSystemctl(0, proc (logPath: string) =
        var so = switchOpts(state)
        so.skipUnitRestart = false
        outcome = switchGeneration(1, so))
      check outcome.mode == smLive
      check outcome.daemonReloadInvoked
      check outcome.unitsRestarted == @["systemd-resolved.service"]
      check calls == @["daemon-reload", "restart systemd-resolved.service"]

    test "a failing daemon-reload restarts nothing":
      let state = freshStateDir("c-units-reload-fails")
      discard applyConfirmed(state, "", 1_700_000_000)
      discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
      var outcome: SwitchResult
      let calls = withFakeSystemctl(1, proc (logPath: string) =
        var so = switchOpts(state)
        so.skipUnitRestart = false
        outcome = switchGeneration(1, so))
      check outcome.mode == smLive
      check readCurrentGeneration(state) == 1
      check not outcome.daemonReloadInvoked
      check outcome.unitsRestarted.len == 0
      check calls == @["daemon-reload"]

    test "skipUnitRestart and dryRun each leave systemctl untouched":
      let state = freshStateDir("c-units-skip")
      discard applyConfirmed(state, "", 1_700_000_000)
      discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
      var skipped, dry: SwitchResult
      let calls = withFakeSystemctl(0, proc (logPath: string) =
        var so = switchOpts(state)
        so.skipUnitRestart = false
        so.dryRun = true
        dry = switchGeneration(1, so)
        so.dryRun = false
        so.skipUnitRestart = true
        skipped = switchGeneration(1, so))
      check calls.len == 0
      check dry.mode == smLive
      check skipped.mode == smLive
      check not dry.daemonReloadInvoked
      check not skipped.daemonReloadInvoked
      check skipped.unitsRestarted.len == 0

    test "rollback forwards skipUnitRestart to the switch":
      let state = freshStateDir("c-units-rollback-skip")
      discard applyConfirmed(state, "", 1_700_000_000)
      discard applyConfirmed(state, ServiceOnlyConfigBody, 1_700_001_000)
      var outcome: RollbackResult
      let calls = withFakeSystemctl(0, proc (logPath: string) =
        var ro: RollbackOptions
        ro.stateDir = state
        ro.bootDir = state / "boot"
        ro.skipUnitRestart = true
        outcome = rollbackGeneration(ro))
      check outcome.switch.toGeneration == 1
      check calls.len == 0
      check not outcome.switch.daemonReloadInvoked
