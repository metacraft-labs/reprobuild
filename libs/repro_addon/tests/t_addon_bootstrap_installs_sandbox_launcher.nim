## The add-on's binary prefix carries the sandbox launcher. A
## ``linux.addOnTool`` wrapper execs
## ``reprobuild-sandbox-launcher`` through a link the apply points at the
## launcher beside the engine that applies, and the apply refuses to write a
## tool when none is there (``addon_apply``'s "the sandbox launcher it execs
## is not installed beside this engine"). The engine the deploy agent and the
## re-assert unit run is the store copy of the static binary,
## ``/repro/store/prefixes/repro-addon/<v>/bin/repro``, so bootstrap must
## install the launcher in that ``bin/`` -- the one the binary pins by digest
## (``scripts/build_addon_static.sh`` compiles it in), never another.
##
## What runs here: ``stageBinaryPrefix`` (the tree bootstrap and the engine
## re-point realise as the binary prefix) and the preflight's
## ``addon-sandbox-launcher`` check, on real files in a scratch directory.
## *Mocking.* None; the store's own realisation of the staged tree needs
## root and ``/repro/store`` and is exercised by the VM gates.

import std/[os, strutils, unittest]

import repro_elevation/posix_system_driver
import repro_addon/fingerprint
import repro_addon/store_root

let scratch = getTempDir() / ("t-addon-launcher-" & $getCurrentProcessId())
removeDir(scratch)
createDir(scratch)

proc setUpDownload(name: string; launcher = "launcher bytes\n"): string =
  ## A directory holding the published set as an operator saves it:
  ## ``repro`` with ``reprobuild-sandbox-launcher`` beside it.
  result = scratch / name
  createDir(result)
  writeFile(result / "repro", "static repro bytes\n")
  if launcher.len > 0:
    writeFile(result / SandboxLauncherName, launcher)

suite "bootstrap installs the sandbox launcher beside the add-on engine":
  test "the launcher name is the one the tool's driver resolves":
    check SandboxLauncherName == AddOnToolLauncherName

  test "the staged prefix holds the binary and the pinned launcher in bin/":
    let dl = setUpDownload("ok")
    let pin = sha256OfFile(dl / SandboxLauncherName)
    let staging = scratch / "ok-staging"
    createDir(staging)
    stageBinaryPrefix(staging, dl / "repro", launcherBeside(dl / "repro"), pin)
    let exe = staging / "bin" / "repro"
    check readFile(exe) == "static repro bytes\n"
    # Where the store engine's driver looks for it: beside its own image.
    let installed = launcherBeside(exe)
    check installed == staging / "bin" / SandboxLauncherName
    check readFile(installed) == "launcher bytes\n"
    check sha256OfFile(installed) == pin
    for p in [exe, installed]:
      check fpOthersExec in getFilePermissions(p)
      check fpUserExec in getFilePermissions(p)
    var names: seq[string]
    for kind, p in walkDir(staging / "bin"): names.add p.extractFilename
    check names.len == 2

  test "a pin in upper case is the same digest":
    let dl = setUpDownload("upper")
    let pin = sha256OfFile(dl / SandboxLauncherName).toUpperAscii()
    let staging = scratch / "upper-staging"
    createDir(staging)
    stageBinaryPrefix(staging, dl / "repro", launcherBeside(dl / "repro"), pin)
    check fileExists(staging / "bin" / SandboxLauncherName)

  test "a launcher that is not the pinned one is refused":
    let dl = setUpDownload("other", launcher = "some other launcher\n")
    let staging = scratch / "other-staging"
    createDir(staging)
    expect StoreRootError:
      stageBinaryPrefix(staging, dl / "repro", launcherBeside(dl / "repro"),
                        sha256Hex("launcher bytes\n"))

  test "a binary without its launcher beside it is refused":
    let dl = setUpDownload("missing", launcher = "")
    let staging = scratch / "missing-staging"
    createDir(staging)
    expect StoreRootError:
      stageBinaryPrefix(staging, dl / "repro", launcherBeside(dl / "repro"),
                        sha256Hex("launcher bytes\n"))

  test "a binary that pins no launcher cannot realise its prefix":
    let dl = setUpDownload("unpinned")
    let staging = scratch / "unpinned-staging"
    createDir(staging)
    expect StoreRootError:
      stageBinaryPrefix(staging, dl / "repro", launcherBeside(dl / "repro"), "")

  test "the running image's launcher is looked up beside it, not in /proc/self":
    check launcherBeside("/proc/self/exe") ==
      parentDir(getAppFilename()) / SandboxLauncherName

  test "a binary reached through a relative link finds the launcher beside its target":
    let dl = setUpDownload("linked")
    createDir(scratch / "elsewhere")
    createSymlink("../linked/repro", scratch / "elsewhere" / "repro")
    check launcherBeside(scratch / "elsewhere" / "repro") ==
      scratch / "elsewhere" / ".." / "linked" / SandboxLauncherName
    check fileExists(launcherBeside(scratch / "elsewhere" / "repro"))

suite "the preflight refuses a bootstrap that would install no launcher":
  test "the launcher the binary pins, beside it, passes":
    let dl = setUpDownload("pre-ok")
    let r = sandboxLauncherCheck(dl / "repro",
                                 sha256OfFile(dl / SandboxLauncherName))
    check r.ok

  test "no launcher beside the binary fails, naming where it was looked for":
    let dl = setUpDownload("pre-missing", launcher = "")
    let r = sandboxLauncherCheck(dl / "repro", sha256Hex("launcher bytes\n"))
    check not r.ok
    check (dl / SandboxLauncherName) in r.detail

  test "another launcher beside the binary fails":
    let dl = setUpDownload("pre-other", launcher = "some other launcher\n")
    let r = sandboxLauncherCheck(dl / "repro", sha256Hex("launcher bytes\n"))
    check not r.ok
    check "hashes to" in r.detail

  test "a binary that pins no launcher fails":
    let dl = setUpDownload("pre-unpinned")
    let r = sandboxLauncherCheck(dl / "repro", "")
    check not r.ok

removeDir(scratch)
