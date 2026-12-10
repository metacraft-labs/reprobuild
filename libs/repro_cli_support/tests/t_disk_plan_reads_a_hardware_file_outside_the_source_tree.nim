## `repro disk plan` reads a disk DSL file wherever it lies. Its default
## input is a host's `/etc/repro/hardware.nim`, which is inside no
## reprobuild source tree, so the source tree's `config.nims` -- which
## puts the DSL's third-party packages (nimcrypto, the serialization
## packages, clispec, ...) on the path -- is never found by Nim's walk up
## from the file.
##
## `loadDiskoFromSource` used to hand `nim r` a path set of its own: the
## current directory, the source root and `libs/*/src`. That set misses
## every package outside `libs/*/src`, and a `hardware.nim` written to a
## temporary directory failed to compile with
## `full.nim(48, 23) Error: cannot open file: nimcrypto/sha2`. The other
## cases of the loader passed only because their `hardware.nim` lies under
## `build/` in the checkout, where `config.nims` is found by that walk.
##
## The first case writes the file outside the tree and checks that the
## plan loads, and that the loader leaves the file's directory as it found
## it: a host's `/etc/repro` is not the planner's to write into.
##
## The compile runs in a directory of its own under the temporary
## directory, and every ancestor of that directory is one Nim would read a
## `config.nims` from with this user's privileges -- `/tmp` among them,
## which any local account can write. The second case puts a `config.nims`
## that leaves a marker in the directory above the compile's and checks
## that Nim never evaluated it.
##
## The third case is the loader as the ReproOS Anywhere storage broker
## compiles it, without the compiler: a source file is refused with a
## message that says so, and is not run.

import std/[algorithm, options, os, strutils, tables, tempfiles, unittest]

import repro_cli_support/disko_source
import repro_cli_support/disko_compile

const HardwareSource = """
import repro_profile

hardware "OUTSIDE-TREE-PLAN-FIXTURE":
  cpu:
    arch: "x86_64"
  disko:
    disks:
      "main":
        device: "/dev/disk/by-id/ata-OutsideTreeFixture"
        table: gpt
        partitions:
          "esp":
            kind: esp
            size: "512M"
            bootable: true
            content:
              filesystem:
                format: "vfat"
                mountpoint: "/boot"
          "root":
            kind: linux
            size: "100%"
            content:
              filesystem:
                format: "ext4"
                mountpoint: "/"
"""

proc listing(dir: string): seq[string] =
  for kind, path in walkDir(dir, relative = true):
    result.add path
  result.sort()

proc nimConfigAbove(dir: string): string =
  ## The first Nim configuration file Nim's walk up from `dir` would read,
  ## or "" when there is none.
  var current = absolutePath(dir)
  while true:
    for name in ["config.nims", "nim.cfg"]:
      if fileExists(current / name):
        return current / name
    let parent = current.parentDir
    if parent.len == 0 or parent == current:
      return ""
    current = parent

suite "repro disk plan reads a hardware file outside the source tree":

  test "a hardware.nim in a temporary directory is compiled and planned":
    let dir = createTempDir("repro-disk-outside-tree-", "")
    defer: removeDir(dir)
    let sourceRoot = absolutePath(diskoCompilerRoot())
    # The premise of the case: nothing around the file supplies the paths.
    check not absolutePath(dir).isRelativeTo(sourceRoot)
    check nimConfigAbove(dir) == ""

    let src = dir / "hardware.nim"
    writeFile(src, HardwareSource)
    let before = listing(dir)

    let outcome = loadDiskoFromSource(src, runDiskoSource)
    if outcome.failure:
      checkpoint("failureKind = " & $outcome.failureKind)
      checkpoint("failureMsg = " & outcome.failureMsg)
    check not outcome.failure
    check outcome.spec.id == "OUTSIDE-TREE-PLAN-FIXTURE"
    check outcome.spec.disko.isSome
    if outcome.spec.disko.isSome:
      let layout = outcome.spec.disko.get()
      check layout.disks.len == 1
      check layout.disks.hasKey("main")
      if layout.disks.hasKey("main"):
        check layout.disks["main"].device ==
          "/dev/disk/by-id/ata-OutsideTreeFixture"
        check layout.disks["main"].partitions.len == 2

    # Nothing was staged beside the user's file, and nothing left behind.
    check listing(dir) == before

  test "the compile reads no Nim configuration above its own directory":
    let root = createTempDir("repro-disk-parent-cfg-", "")
    defer: removeDir(root)
    # The temporary directory the compile's own directory is made in, and a
    # configuration file in it that records being evaluated.
    let tmpParent = root / "tmp"
    createDir(tmpParent)
    let marker = root / "parent-config-was-evaluated"
    writeFile(tmpParent / "config.nims",
      "writeFile(" & escape(marker.replace('\\', '/')) & ", \"evaluated\")\n")
    let sourceDir = root / "source"
    createDir(sourceDir)
    let src = sourceDir / "hardware.nim"
    writeFile(src, HardwareSource)

    let savedTmp = getEnv("TMPDIR")
    let hadTmp = existsEnv("TMPDIR")
    putEnv("TMPDIR", tmpParent)
    var outcome: DiskPlanOutcome
    try:
      outcome = loadDiskoFromSource(src, runDiskoSource)
    finally:
      if hadTmp: putEnv("TMPDIR", savedTmp) else: delEnv("TMPDIR")
    if outcome.failure:
      checkpoint("failureKind = " & $outcome.failureKind)
      checkpoint("failureMsg = " & outcome.failureMsg)
    check not outcome.failure
    check outcome.spec.id == "OUTSIDE-TREE-PLAN-FIXTURE"
    check not fileExists(marker)
    # The compile's directory is gone; the planted file is all that is left.
    check listing(tmpParent) == @["config.nims"]

  test "without a compiler a source file is refused, not run":
    let dir = createTempDir("repro-disk-no-runner-", "")
    defer: removeDir(dir)
    let src = dir / "hardware.nim"
    writeFile(src, HardwareSource)
    let outcome = loadDiskoFromSource(src)
    check outcome.failure
    check outcome.failureKind == dpfCompileFailed
    check ".json" in outcome.failureMsg
    check listing(dir) == @["hardware.nim"]
