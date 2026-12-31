## B2: the on-disk side of plan-apply-record, the GRUB menu inputs and
## the apply lock.
##
## `t_b2_pipeline.nim` drives the happy path on the sample fixture. This
## file pins the documented edges around it: the rendered `/etc` files,
## `skipRealize`, the cmdline-only skeleton, what a no-op apply returns
## and leaves behind, the repair sweep (including `dryRun`), crash
## recovery before the next generation number is chosen, the shapes
## `readCurrentGeneration` accepts, the GRUB menu titles, and the
## apply lock's mutual exclusion, timeout and release.

import std/[algorithm, os, strutils, tempfiles, unittest]

import repro_system_apply
import repro_test_support/reasoned_skip
when defined(posix):
  from std/posix import geteuid

const RightsReason = "needs POSIX file modes and an account that is not root"

proc modesBind(): bool =
  ## Whether a file mode keeps this process out.
  when defined(posix): geteuid() != 0
  else: false

proc freshState(label: string): string =
  createTempDir("b2-state-", "-" & label)

proc numbersIn(state: string): seq[int] =
  ## The generations on disk, read here and not by the code under test.
  for kind, name in walkDir(generationsRoot(state), relative = true,
      checkDir = true):
    if kind == pcDir: result.add parseInt(name)
  result.sort()

proc writeCfg(dir, body: string): SystemConfig =
  createDir(dir)
  let p = dir / "configuration.nim"
  writeFile(p, body)
  parseSystemConfigFile(p)

proc optsFor(state: string; ts: int64 = 1_700_000_000): ApplyOptions =
  result.stateDir = state
  result.bootDir = state / "boot"
  result.runtimeDir = state / "run"
  result.activationTimestamp = ts

proc bootStaged(state: string): ConfirmResult =
  ## What a later boot of the staged generation does.
  let staged = stagedNextPathFor(state)
  let n = if fileExists(staged): parseInt(readFile(staged).strip()) else: 0
  confirmStagedGeneration(state, RunningBoot(generation: n, bootId: "a later boot"))

const
  OneUser = "system s:\n  kernel = k\n  users:\n    user \"bob\":\n      shell = bash\n"
  TwoUsers = OneUser & "    user \"amy\":\n      shell = bash\n"
  ThreeUsers = TwoUsers & "    user \"cid\":\n      shell = bash\n"

suite "B2 apply: rendered files":

  test "passwd, group and fstab are rendered sorted, with documented defaults":
    let state = freshState("etc")
    let cfg = writeCfg(state / "cfg", """
system s:
  users:
    user "root":
      shell = bash
      uid = 0
    user "bob":
      shell = zsh
      groups = ["wheel", "audio"]
    user "alice":
      shell = bash
      groups = ["wheel"]
  mounts:
    mount "/var", source = "LABEL=var", fstype = "xfs", options = "nodev,noatime", pass = 2
    mount "/", source = "LABEL=root", fstype = "ext4"
""")
    let rec = planApplyRecord(cfg, optsFor(state))
    let etc = rec.generationDir / "etc"
    check readFile(etc / "passwd") ==
      "alice:x:::/home/alice:/usr/bin/bash\n" &
      "bob:x:::/home/bob:/usr/bin/zsh\n" &
      "root:x:0::/root:/usr/bin/bash\n"
    check readFile(etc / "group") ==
      "audio:x::bob\n" &
      "wheel:x::alice,bob\n"
    check readFile(etc / "fstab") ==
      "LABEL=root\t/\text4\tdefaults\t0\t0\n" &
      "LABEL=var\t/var\txfs\tnoatime,nodev\t0\t2\n"
    removeDir(state)

  test "a config whose only /etc input is the cmdline still writes the skeleton":
    let state = freshState("cmdline-only")
    let cfg = writeCfg(state / "cfg", "system s:\n  kernel_cmdline = [\"rw\", \"quiet\"]\n")
    let rec = planApplyRecord(cfg, optsFor(state))
    check readFile(rec.generationDir / "etc" / "kernel-cmdline.parts") == "rw\nquiet\n"
    check readFile(rec.cmdlinePath) == "rw quiet\n"
    removeDir(state)

  test "skipRealize lists the packages without writing their placeholders":
    let state = freshState("skip-realize")
    let cfg = writeCfg(state / "cfg", "system s:\n  packages = [ coreutils ]\n")
    var opts = optsFor(state)
    opts.skipRealize = true
    let ctx = resolveApplyContext(cfg, opts)
    let desired = buildDesiredManifest(cfg, ctx)
    let res = applyTransitions(planTransitions(ctx.previousManifest, cfg), ctx, desired)
    check res.realizedPackages == @["coreutils"]
    check not fileExists(ctx.nextGenerationDir / "packages" / "coreutils")
    removeDir(state)

  test "an empty diff is a no-op that writes nothing":
    let state = freshState("empty-diff")
    let cfg = writeCfg(state / "cfg", OneUser)
    let ctx = resolveApplyContext(cfg, optsFor(state))
    let res = applyTransitions(SystemConfigDiff2(), ctx, buildDesiredManifest(
        cfg, ctx))
    check res.isNoOp
    check res.transitionsExecuted == 0
    check not dirExists(ctx.nextGenerationDir)
    removeDir(state)

suite "B2 record: no-op applies and confirmation":

  test "a no-op apply returns the current generation and stages nothing":
    let state = freshState("noop")
    let cfg = writeCfg(state / "cfg", OneUser)
    let rec1 = planApplyRecord(cfg, optsFor(state))
    check bootStaged(state).promoted
    let rec2 = planApplyRecord(cfg, optsFor(state, 1_700_000_100))
    check rec2.manifest.generationNumber == 1
    check rec2.generationDir == rec1.generationDir
    check rec2.manifestPath == rec1.manifestPath
    check not fileExists(stagedNextPathFor(state))
    removeDir(state)

  test "confirm refuses a staged generation whose directory is gone":
    let state = freshState("confirm-missing")
    let cfg = writeCfg(state / "cfg", OneUser)
    discard planApplyRecord(cfg, optsFor(state))
    discard bootStaged(state)
    writeFile(stagedNextPathFor(state), "5\n")
    let outcome = bootStaged(state)
    check not outcome.promoted
    check readCurrentGeneration(state) == 1
    check not fileExists(stagedNextPathFor(state))
    removeDir(state)

  test "a staged generation 0 is never promoted":
    let state = freshState("confirm-zero")
    createDir(generationDirFor(state, 0))
    writeFile(stagedNextPathFor(state), "0\n")
    check not bootStaged(state).promoted
    check readCurrentGeneration(state) == 0
    removeDir(state)

  test "a text-file current pointer is read by its last path component":
    let state = freshState("text-pointer")
    writeFile(currentPathFor(state), generationDirFor(state, 3) & "\n")
    check readCurrentGeneration(state) == 3
    removeDir(state)

suite "B2 record: which generation booted":

  test "a command line names a generation only when it is unambiguous":
    check generationFromCmdline("rw reproos.generation=12 quiet\n") == 12
    check generationFromCmdline("reproos.generation=3 reproos.generation=3") == 3
    check generationFromCmdline("") == 0
    check generationFromCmdline("rw quiet") == 0
    check generationFromCmdline("xreproos.generation=4 reproos.generations=4") == 0
    check generationFromCmdline("reproos.generation=4x") == 0
    check generationFromCmdline("reproos.generation=-4") == 0
    check generationFromCmdline("reproos.generation=1 reproos.generation=2") == 0

  test "the running boot is read from its two files":
    let state = freshState("running-boot")
    writeFile(state / "cmdline", "BOOT_IMAGE=/vmlinuz reproos.generation=7 rw\n")
    writeFile(state / "boot-id", "one-boot\n")
    check readRunningBoot(state / "cmdline", state / "boot-id") ==
      RunningBoot(generation: 7, bootId: "one-boot")
    check readRunningBoot(state / "none", state / "none") == RunningBoot()
    removeDir(state)

  test "an apply records the boot it staged the generation in":
    let state = freshState("staged-boot-id")
    discard planApplyRecord(writeCfg(state / "cfg", OneUser), optsFor(state))
    check readStagedBootId(state) == readRunningBoot().bootId
    when defined(linux):
      check readStagedBootId(state).len > 0
    removeDir(state)

  test "the boot id is recorded before the flag":
    let state = freshState("staged-order")
    createDir(stagedNextPathFor(state))   # so that writing the flag fails
    expect IOError:
      writeStagedNext(state, 2, "this boot")
    check readStagedBootId(state) == "this boot"
    removeDir(state)

suite "B2 state dir: generations on disk and repair":

  test "only directories count as generations":
    let state = freshState("highest")
    createDir(generationDirFor(state, 2))
    writeFile(generationsRoot(state) / "9", "not a generation\n")
    check highestExistingGeneration(state) == 2
    removeDir(state)

  test "the newest generation without a manifest loads as the empty manifest":
    let state = freshState("load-partial")
    createDir(generationDirFor(state, 4))
    check loadPreviousManifest(state).isEmptyManifest
    removeDir(state)

  test "generations that cannot be listed stop an apply before it writes":
    # Mode 0300: the names cannot be listed, what is there opens by name.
    if not modesBind():
      skip(RightsReason)
    else:
      let state = freshState("unlisted")
      defer: removeDir(state)
      discard planApplyRecord(writeCfg(state / "cfg", OneUser), optsFor(state))
      discard bootStaged(state)
      discard planApplyRecord(writeCfg(state / "cfg", TwoUsers),
        optsFor(state, 1_700_000_100))
      let first = generationDirFor(state, 1) / ManifestFileName
      let before = readFile(first)
      let root = generationsRoot(state)
      setFilePermissions(root, {fpUserWrite, fpUserExec})
      try:
        expect OSError:
          discard highestExistingGeneration(state)
        expect OSError:
          discard enumerateGenerations(state)
        expect OSError:
          discard planApplyRecord(writeCfg(state / "cfg", ThreeUsers),
            optsFor(state, 1_700_000_200))
      finally:
        setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
      check readFile(first) == before
      check numbersIn(state) == @[1, 2]
      # Control: listed again, the next one gets the next number.
      discard planApplyRecord(writeCfg(state / "cfg", ThreeUsers),
        optsFor(state, 1_700_000_200))
      check readFile(first) == before
      check numbersIn(state) == @[1, 2, 3]

  test "repair keeps a generation whose manifest cannot be read":
    if not modesBind():
      skip(RightsReason)
    else:
      let state = freshState("repair-unreadable")
      defer: removeDir(state)
      discard planApplyRecord(writeCfg(state / "cfg", OneUser), optsFor(state))
      let dir = generationDirFor(state, 1)
      let manifest = dir / ManifestFileName
      let body = readFile(manifest)
      const Open = {fpUserRead, fpUserWrite, fpUserExec}
      # The manifest closed, then the whole generation.
      for closed in [manifest, dir]:
        checkpoint(closed)
        let was = getFilePermissions(closed)
        setFilePermissions(closed, {})
        var r: RepairResult
        try:
          r = repairPartialApply(state)
        finally:
          if dirExists(closed) or fileExists(closed):
            setFilePermissions(closed, if closed == dir: Open else: was)
        check r.removedCount == 0
        check r.findings.len >= 1
        if r.findings.len >= 1:
          check $r.findings[0].kind == "unreadable"
        # It is staged, and stays so.
        check fileExists(stagedNextPathFor(state))
        check fileExists(manifest) and readFile(manifest) == body

  test "a generation that cannot be removed keeps its number":
    if not modesBind():
      skip(RightsReason)
    else:
      let state = freshState("unremovable")
      defer: removeDir(state)
      discard planApplyRecord(writeCfg(state / "cfg", OneUser), optsFor(state))
      let first = generationDirFor(state, 1) / ManifestFileName
      let before = readFile(first)
      # Half written, and mode 0300: its file cannot be found to be removed.
      let half = generationDirFor(state, 5)
      createDir(half)
      writeFile(half / "part", "x")
      setFilePermissions(half, {fpUserWrite, fpUserExec})
      defer: setFilePermissions(half, {fpUserRead, fpUserWrite, fpUserExec})
      discard planApplyRecord(writeCfg(state / "cfg", TwoUsers),
        optsFor(state, 1_700_000_100))
      check readFile(first) == before
      check numbersIn(state) == @[1, 5, 6]

  test "repair dryRun reports a partial generation but leaves it in place":
    let state = freshState("repair-dry")
    createDir(generationDirFor(state, 1))
    writeFile(stagedNextPathFor(state), "1\n")
    let r = repairPartialApply(state, dryRun = true)
    check r.removedCount == 0
    var kinds: seq[RepairKind]
    for f in r.findings:
      kinds.add f.kind
      check not f.removed
    check rrkPartial in kinds
    check rrkOrphanStaged in kinds
    check dirExists(generationDirFor(state, 1))
    check fileExists(stagedNextPathFor(state))
    removeDir(state)

  test "repair removes a generation whose manifest does not parse":
    let state = freshState("repair-malformed")
    let g = generationDirFor(state, 1)
    createDir(g)
    writeFile(g / ManifestFileName, "this is not a manifest\n")
    let r = repairPartialApply(state)
    check r.findings.len == 1
    check r.findings[0].kind == rrkMalformed
    check r.findings[0].removed
    check not dirExists(g)
    removeDir(state)

  test "a crashed half-written generation does not bias the next number":
    let state = freshState("crash")
    discard planApplyRecord(writeCfg(state / "cfg1", OneUser), optsFor(state))
    createDir(generationDirFor(state, 2)) # crashed before manifest.txt
    let rec = planApplyRecord(writeCfg(state / "cfg2", TwoUsers), optsFor(state))
    check rec.manifest.generationNumber == 2
    check fileExists(generationDirFor(state, 2) / ManifestFileName)
    check parseManifest(readFile(generationDirFor(state, 1) /
        ManifestFileName)).users.len == 1
    removeDir(state)

suite "B2 GRUB menu: titles and inputs":

  test "titles carry the label, a readable timestamp and the boot-prev suffix":
    let gens = @[
      GrubGenerationInput(number: 1, activationTimeIso: "2023-11-14T22:13:20Z",
        kernelPath: "/g1/vmlinuz", initrdPath: "/g1/initrd.img",
        cmdline: "rw quiet"),
      GrubGenerationInput(number: 2, kernelPath: "/g2/vmlinuz",
        initrdPath: "/g2/initrd.img", cmdline: "rw", label: "Custom")]
    let menu = generateGrubMenu(gens, 2)
    # Newest first, with the fallback directive naming boot-prev.
    check menu.find("--id 'reproos-gen-2'") < menu.find("--id 'reproos-gen-1'")
    check "set fallback=\"reproos-boot-prev\"\n" in menu
    check "menuentry 'Custom generation 2' --id 'reproos-gen-2' {" in menu
    check "menuentry 'ReproOS generation 1 — 2023-11-14 22:13:20' --id 'reproos-gen-1' {" in menu
    check "menuentry 'ReproOS generation 1 — 2023-11-14 22:13:20 (boot-prev fallback)' --id 'reproos-boot-prev' {" in menu
    # Both entries of generation 1 name generation 1.
    check menu.count("    linux  /g1/vmlinuz reproos.generation=1 rw quiet\n") == 2
    check "    linux  /g2/vmlinuz reproos.generation=2 rw\n" in menu

  test "enumerateGenerations skips directories without a manifest":
    let state = freshState("enumerate")
    let cfg = writeCfg(state / "cfg",
      "system s:\n  kernel = k\n  kernel_cmdline = [\"rw\", \"quiet\"]\n")
    discard planApplyRecord(cfg, optsFor(state))
    createDir(generationDirFor(state, 2))
    let gens = enumerateGenerations(state)
    check gens.len == 1
    check gens[0].number == 1
    check gens[0].cmdline == "rw quiet"
    removeDir(state)

proc writeMenu(bootDir: string): string =
  result = bootDir / "grub" / "grub.cfg"
  createDir(result.parentDir)
  writeFile(result, "a menu")

suite "B2 boot files":

  proc problemOf(judge: proc (path: string): string {.nimcall.};
                 content: string): string =
    let state = freshState("boot-files")
    writeFile(state / "file", content)
    result = judge(state / "file")
    removeDir(state)

  test "a Linux kernel for x86_64 or arm64 is a kernel":
    check problemOf(kernelProblem, repeat('\0', 0x1FE) & "\x55\xAA..HdrS") == ""
    check problemOf(kernelProblem, repeat('\0', 0x38) & "ARM\x64") == ""

  test "any other file is not a kernel":
    for content in ["", "kernel-placeholder: reproosKernel\n",
                    repeat('\0', 4096),
                    repeat('\0', 0x1FE) & "\x55\xAA",
                    repeat('\0', 0x202) & "HdrS"]:
      check "is not a Linux kernel" in problemOf(kernelProblem, content)

  test "every format that Linux unpacks is an initramfs":
    for magic in ["070701", "070702", "\x1F\x8B", "\x1F\x9E", "BZh",
                  "\x5D\x00\x00", "\xFD7zXZ", "\x89LZO", "\x02\x21\x4C\x18",
                  "\x28\xB5\x2F\xFD"]:
      check problemOf(initramfsProblem, magic & "...") == ""

  test "any other file is not an initramfs":
    for content in ["", "0707", "initrd-placeholder: reproosKernel\n"]:
      check "is not an initramfs" in problemOf(initramfsProblem, content)

  test "a file that cannot be read is neither":
    let state = freshState("boot-files-unreadable")
    for path in [state / "none", state]:
      check kernelProblem(path) == "cannot be read"
      check initramfsProblem(path) == "cannot be read"
    removeDir(state)

suite "B2 GRUB menu: where apply writes it":

  test "a menu that GRUB does not read is reported":
    let state = freshState("menu-elsewhere")
    let written = writeMenu(state / "boot")
    let read = writeMenu(state / "real-boot")
    let warning = unreadMenuWarning(written, 7, state / "real-boot")
    check ("written to " & written) in warning
    check ("reads " & read) in warning
    check "generation 7" in warning
    check "placeholders" in warning
    removeDir(state)

  test "the menu that GRUB reads is not reported":
    let state = freshState("menu-same")
    let written = writeMenu(state / "boot")
    check unreadMenuWarning(written, 7, state / "boot") == ""
    # Nor under another spelling. `/` would resolve the "..", `&` does not.
    let other = state & "/boot/../boot/grub/grub.cfg"
    check other != written
    check unreadMenuWarning(other, 7, state / "boot") == ""
    removeDir(state)

  test "a host on which GRUB has no menu gets the warning":
    let state = freshState("menu-missing")
    let written = writeMenu(state / "boot")
    check unreadMenuWarning(written, 7, state / "none") != ""
    removeDir(state)

suite "B2 apply lock":

  test "a held lock makes a second acquisition time out with ESystemApplyBusy":
    let state = freshState("lock-busy")
    var first = acquireApplyLock(state)
    check first.held
    var raised = false
    try:
      var second = acquireApplyLock(state, timeoutSeconds = 1)
      releaseApplyLock(second)
    except ESystemApplyBusy as e:
      raised = true
      check e.timeoutSeconds == 1
      check e.lockPath == applyLockPath(state)
    check raised
    releaseApplyLock(first)
    removeDir(state)

  test "a released lock can be taken again at once":
    let state = freshState("lock-release")
    var first = acquireApplyLock(state)
    releaseApplyLock(first)
    check not first.held
    var second = acquireApplyLock(state, timeoutSeconds = 0)
    check second.held
    releaseApplyLock(second)
    removeDir(state)
