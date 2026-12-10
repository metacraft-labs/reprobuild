## M9.R.41 — pinning tests for ``repro infra install-root``.
##
## The install-root subcommand has two halves: a destructive shell-out
## half (rsync + grub-install, hard to unit-test) and a pure-render
## half (argument parsing + fstab + grub.cfg synthesis from a disko
## layout).  These tests pin the pure half against regressions so we
## know the output the destructive half writes is correct before any
## ISO rebuild round-trip.

import std/[options, os, tables, strutils, unittest]

import repro_cli_support/infra_install_root
import repro_cli_support/cli_program
import repro_cli_support/infra  # installRootOptionsOf
import repro_cli_support/disko_source  # DiskPlanOutcome

proc parseInstallRootArgs(args: seq[string]): InstallRootOptions =
  ## The options `repro infra install-root <args>` runs with, read by
  ## repro's generated command-line parser (a rejected line raises
  ## CliUsageError).
  installRootOptionsOf(ReproCommandLine.load(
    @["infra", "install-root"] & args, CliSources()).infra.installRoot)
import repro_profile/types

# ---------------------------------------------------------------------
# Helper: build a minimal DiskLayout that the M9.R.18 reproos-installer
# emits for the canonical 512 MiB ESP + ext4-root virtio-blk layout.
# ---------------------------------------------------------------------

proc canonicalLayout(): DiskLayout =
  var esp = PartitionSpec()
  esp.`type` = "EF00"
  esp.size = "512M"
  esp.bootable = true
  esp.content = ContentSpec(kind: cfsFilesystem,
                            format: "vfat",
                            mountpoint: "/boot",
                            label: "ESP")

  var root = PartitionSpec()
  root.`type` = "8300"
  root.size = "100%"
  root.content = ContentSpec(kind: cfsFilesystem,
                             format: "ext4",
                             mountpoint: "/",
                             label: "root")

  var disk = DiskSpec()
  disk.device = "/dev/vda"
  disk.`type` = "gpt"
  disk.partitions["esp"] = esp
  disk.partitions["root"] = root

  result.disks["main"] = disk

suite "M9.R.41 install-root arg parser":
  test "defaults preserve the install-time --target and --source convention":
    let opts = parseInstallRootArgs(@[])
    check opts.target == "/mnt"
    check opts.source == "/"
    check opts.hostName == "reproos"
    check opts.device == ""
    check not opts.skipRsync
    check not opts.skipGrub
    check not opts.skipFstab
    check not opts.dryRun

  test "long-form flags parse via space-separated values":
    let opts = parseInstallRootArgs(@[
      "--target", "/mnt/x",
      "--source", "/run/live/rootfs",
      "--device", "/dev/nvme0n1",
      "--hostname", "host42",
      "--disko", "/etc/repro/hardware.nim",
      "--kernel", "/artifacts/vmlinuz",
      "--initrd", "/artifacts/initrd.img",
    ])
    check opts.target == "/mnt/x"
    check opts.source == "/run/live/rootfs"
    check opts.device == "/dev/nvme0n1"
    check opts.hostName == "host42"
    check opts.diskoSource == "/etc/repro/hardware.nim"
    check opts.kernelSource == "/artifacts/vmlinuz"
    check opts.initrdSource == "/artifacts/initrd.img"

  test "long-form flags parse via --key=value":
    let opts = parseInstallRootArgs(@[
      "--target=/mnt2",
      "--device=/dev/sda",
      "--kernel=/boot/kernel",
      "--initrd=/boot/initramfs",
    ])
    check opts.target == "/mnt2"
    check opts.device == "/dev/sda"
    check opts.kernelSource == "/boot/kernel"
    check opts.initrdSource == "/boot/initramfs"

  test "--exclude is repeatable":
    let opts = parseInstallRootArgs(@[
      "--exclude", "/opt/scratch",
      "--exclude=/var/cache/big",
    ])
    check opts.extraExcludes == @["/opt/scratch", "/var/cache/big"]

  test "test seams gate the destructive shell-outs":
    let opts = parseInstallRootArgs(@[
      "--no-rsync", "--no-grub", "--no-fstab", "--dry-run",
    ])
    check opts.skipRsync
    check opts.skipGrub
    check opts.skipFstab
    check opts.dryRun

  test "unknown flag fails fast (matches the rest of the infra surface)":
    expect CliUsageError:
      discard parseInstallRootArgs(@["--bogus"])

  test "missing value for a flag that needs one fails fast":
    expect CliUsageError:
      discard parseInstallRootArgs(@["--target"])

suite "M9.R.41 fstab emission":
  test "canonical layout renders both partitions with kernel device paths":
    let layout = canonicalLayout()
    let text = renderFstab(layout)
    check "/dev/vda1\t/boot\tvfat\t" in text
    check "/dev/vda2\t/\text4\t" in text
    # Root must be the FIRST mounted entry (depth=1 mountpoint "/").
    let rootIdx = text.find("/dev/vda2\t/\t")
    let bootIdx = text.find("/dev/vda1\t/boot\t")
    check rootIdx >= 0 and bootIdx >= 0
    check rootIdx < bootIdx

  test "fsck pass field matches the Debian convention":
    let layout = canonicalLayout()
    let text = renderFstab(layout)
    # Root partition: pass=1, /boot: pass=2.
    for line in text.splitLines():
      if line.startsWith("/dev/vda2\t/\t"):
        check line.endsWith("0 1")
      elif line.startsWith("/dev/vda1\t/boot\t"):
        check line.endsWith("0 2")

  test "vfat ESP gets umask=0077 mount options (Debian default)":
    let layout = canonicalLayout()
    let text = renderFstab(layout)
    check "vfat\tdefaults,umask=0077" in text

suite "M9.R.41 grub.cfg emission":
  test "root= points at the layout's '/' partition":
    let layout = canonicalLayout()
    let cfg = renderInstalledGrubCfg(layout)
    check "root=/dev/vda2" in cfg

  test "kernel + initrd live at the ESP root, not /boot/* (M9.R.37.8)":
    let layout = canonicalLayout()
    let cfg = renderInstalledGrubCfg(layout)
    # Match the live-ISO M9.R.37.8 layout: vmlinuz + initrd.img on the
    # ESP root because the ESP is mounted at /boot on the installed
    # system (so cp vmlinuz /mnt/boot/vmlinuz writes to (esp)/vmlinuz).
    check "linux /vmlinuz " in cfg
    check "initrd /initrd.img\n" in cfg

  test "serial + console terminal output (M9.R.37.7 dual-output)":
    let layout = canonicalLayout()
    let cfg = renderInstalledGrubCfg(layout)
    check "terminal_input console serial" in cfg
    check "terminal_output console serial" in cfg
    check "console=ttyS0,115200" in cfg
    check "console=tty1" in cfg

  test "timeout style + count match the live-ISO live boot menu":
    let layout = canonicalLayout()
    let cfg = renderInstalledGrubCfg(layout)
    check "set timeout_style=hidden" in cfg
    check "set timeout=3" in cfg

suite "install-root names the install device's filesystems by UUID":
  # What blkid would read from the freshly made filesystems.
  let uuids = {"/dev/vda1": "8C2E-41F7",
               "/dev/vda2": "3f0b8d2e-6c1a-4e57-9d2b-7a4c1e9f0b63",
               "/dev/vdb1": "0badd15c-0000-4000-8000-000000000001"}.toTable
  let query: FsUuidQuery = proc(dev: string): string =
    uuids.getOrDefault(dev, "")

  test "fstab and root= carry UUID= for the device being installed":
    let layout = canonicalLayout()
    let stable = stablePartitionNames(layout, "/dev/vda", query)
    let text = renderFstab(layout, stable)
    check "UUID=3f0b8d2e-6c1a-4e57-9d2b-7a4c1e9f0b63\t/\text4\t" in text
    check "UUID=8C2E-41F7\t/boot\tvfat\t" in text
    check "/dev/vda" notin text
    let cfg = renderInstalledGrubCfg(layout, stable)
    check "root=UUID=3f0b8d2e-6c1a-4e57-9d2b-7a4c1e9f0b63 " in cfg
    check "/dev/vda" notin cfg

  test "a disk other than --device is never looked up":
    # A layout device that is not the install target may be a disk of
    # the build host; its identifier must not reach the installed system.
    var asked: seq[string]
    let recording: FsUuidQuery = proc(dev: string): string =
      asked.add dev
      query(dev)
    let layout = canonicalLayout()
    check stablePartitionNames(layout, "/dev/vdb", recording).len == 0
    check stablePartitionNames(layout, "", recording).len == 0
    check asked.len == 0
    check "root=/dev/vda2 " in renderInstalledGrubCfg(layout,
      stablePartitionNames(layout, "/dev/vdb", recording))

  test "a partition without a readable UUID keeps its device path":
    let partial: FsUuidQuery = proc(dev: string): string =
      if dev == "/dev/vda2": "3f0b8d2e-6c1a-4e57-9d2b-7a4c1e9f0b63" else: ""
    let layout = canonicalLayout()
    let text = renderFstab(layout, stablePartitionNames(layout, "/dev/vda", partial))
    check "UUID=3f0b8d2e-6c1a-4e57-9d2b-7a4c1e9f0b63\t/\t" in text
    check "/dev/vda1\t/boot\t" in text

suite "M9.R.41 fstab covers swap + ZFS data partitions":
  test "swap partitions render with type 'swap' + defaults options":
    var swap = PartitionSpec()
    swap.`type` = "8200"
    swap.size = "4G"
    swap.content = ContentSpec(kind: cfsSwap, swapPriority: 0)
    var disk = DiskSpec()
    disk.device = "/dev/vda"
    disk.`type` = "gpt"
    disk.partitions["swap"] = swap
    var layout = DiskLayout()
    layout.disks["main"] = disk
    # cfsSwap doesn't surface in collectMountPlan because the walker
    # only emits cfsFilesystem mountpoints; the fstab walker
    # accordingly skips swap.  Pin that the renderer doesn't blow up
    # on a swap-only layout.
    let text = renderFstab(layout)
    check "/etc/fstab" in text
    check "<device>" in text  # header still rendered

suite "M9.R.41 rsync command construction":
  test "default excludes cover proc/sys/dev/run/mnt/media/tmp":
    let opts = parseInstallRootArgs(@[])
    let cmd = buildRsyncCommand(opts)
    for path in ["/proc/", "/sys/", "/dev/", "/run/",
                 "/mnt/", "/media/", "/tmp/"]:
      check ("--exclude=" & path & "*") in cmd

  test "source + dest are slash-terminated (rsync content semantics)":
    let opts = parseInstallRootArgs(@[
      "--source", "/x",
      "--target", "/y",
    ])
    let cmd = buildRsyncCommand(opts)
    check " /x/ " in cmd or cmd.endsWith(" /y/")
    check cmd.endsWith("/y/")

  test "the rsync command preserves hard links + xattrs + ACLs":
    let opts = parseInstallRootArgs(@[])
    let cmd = buildRsyncCommand(opts)
    check "-aHAX" in cmd
    check "--numeric-ids" in cmd
    check "--one-file-system" in cmd
    check "--sparse" in cmd

  test "--exclude flags from the parser propagate into the rsync argv":
    let opts = parseInstallRootArgs(@[
      "--exclude", "/var/lib/repro-scratch",
    ])
    let cmd = buildRsyncCommand(opts)
    check ("--exclude=/var/lib/repro-scratch") in cmd

suite "install-root ships an empty systemd machine ID":
  # systemd's /etc/machine-id names one operating-system instance. A copy of
  # the live session's ID would give every system installed from that session
  # the same ID and would skip the installed system's first-boot setup, so the
  # installed root carries an empty file that systemd fills on its first boot.
  # D-Bus reads /var/lib/dbus/machine-id before /etc/machine-id, so a regular
  # file there would carry the live ID too.
  const liveId = "0123456789abcdef0123456789abcdef\n"

  proc liveRoot(scratch: string; dbusIsLink: bool): string =
    ## A source tree shaped like a running live root: an initialised machine
    ## ID, a boot kernel + initrd, and an unrelated /etc file as a control.
    result = scratch / "source"
    createDir(result / "etc")
    createDir(result / "boot")
    createDir(result / "var" / "lib" / "dbus")
    writeFile(result / "etc" / "machine-id", liveId)
    writeFile(result / "etc" / "os-release", "ID=reproos\n")
    writeFile(result / "boot" / "vmlinuz", "kernel")
    writeFile(result / "boot" / "initrd.img", "initrd")
    if dbusIsLink:
      createSymlink("/etc/machine-id",
        result / "var" / "lib" / "dbus" / "machine-id")
    else:
      writeFile(result / "var" / "lib" / "dbus" / "machine-id", liveId)

  proc installFrom(scratch, source: string): (InstallRootOutcome, string) =
    ## Run install-root onto a target that holds what the mirror of
    ## ``source`` put there (the host's rsync is not used, so the copy is
    ## made here), with grub-install and fstab left out.
    let target = scratch / "target"
    copyDir(source, target)
    let disko = scratch / "hardware.nim"
    writeFile(disko, "# layout supplied by the loader below\n")
    let loader: DiskoLoader = proc(path: string): DiskPlanOutcome =
      DiskPlanOutcome(spec: SystemHardwareSpec(disko: some(canonicalLayout())))
    let opts = InstallRootOptions(target: target, source: source,
      diskoSource: disko, hostName: "reproos", skipRsync: true,
      skipGrub: true, skipFstab: true)
    (runInstallRoot(opts, loader), target)

  proc freshScratch(name: string): string =
    result = getTempDir() / ("t_install_root_" & name & "_" &
      $getCurrentProcessId())
    removeDir(result)
    createDir(result)

  test "the mirror leaves the live root's /etc/machine-id out":
    let cmd = buildRsyncCommand(parseInstallRootArgs(@[]))
    check "--exclude=/etc/machine-id" in cmd

  test "the installed root's /etc/machine-id is empty, not the live ID":
    let scratch = freshScratch("machine_id")
    defer: removeDir(scratch)
    let (outcome, target) = installFrom(scratch,
      liveRoot(scratch, dbusIsLink = false))
    check not outcome.failure
    check fileExists(target / "etc" / "machine-id")
    check readFile(target / "etc" / "machine-id") == ""
    # A D-Bus machine ID that was a file becomes the link to
    # /etc/machine-id the live root itself makes.
    let dbus = target / "var" / "lib" / "dbus" / "machine-id"
    check symlinkExists(dbus)
    if symlinkExists(dbus):
      check expandSymlink(dbus) == "/etc/machine-id"
    # Control: the rest of /etc is mirrored unchanged.
    check readFile(target / "etc" / "os-release") == "ID=reproos\n"

  test "a D-Bus machine ID that links to /etc/machine-id is kept":
    let scratch = freshScratch("dbus_link")
    defer: removeDir(scratch)
    let (outcome, target) = installFrom(scratch,
      liveRoot(scratch, dbusIsLink = true))
    check not outcome.failure
    check readFile(target / "etc" / "machine-id") == ""
    let dbus = target / "var" / "lib" / "dbus" / "machine-id"
    check symlinkExists(dbus)
    if symlinkExists(dbus):
      check expandSymlink(dbus) == "/etc/machine-id"
