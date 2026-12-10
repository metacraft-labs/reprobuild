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
## This case writes the file outside the tree and checks that the plan
## loads, and that the loader leaves the file's directory as it found it:
## a host's `/etc/repro` is not the planner's to write into.

import std/[algorithm, options, os, tables, tempfiles, unittest]

import repro_cli_support/disko_source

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

    let outcome = loadDiskoFromSource(src)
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
