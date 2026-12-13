## Rust convention: the toolchain's cargo is the cargo behind the cargo shim,
## never the shim.
##
## The cargo shim (docs/cargo-gc.md "The cargo shim") is a recording wrapper
## installed as `<prefix>/libexec/repro-cargo-shim/cargo`, a link to
## `<prefix>/bin/repro-cargo-shim`, in a directory a dev shell puts first on
## `PATH`. The convention resolves cargo from `PATH` (`cargoExecutable`), and
## the plan edge's closed `PATH` is the directories of the cargo, rustc and C
## driver it resolved (`rust_plan_mode.toolchainPath`). Taken for cargo, the
## shim put `<prefix>/bin` in that `PATH` where cargo's directory belongs,
## and the shim, run there, found no cargo: the plan edge failed with
## "repro-cargo-shim: cannot find the real cargo on PATH" in reprobuild's own
## dev shell, which puts the shim first on `PATH`.
##
## THE FIXTURE mirrors reprobuild's dev shell on disk: the shim layout above
## (the shim's file is a script here: the convention recognises the shim by
## the name its link resolves to, and never runs it), then a toolchain
## directory whose `cargo` and `rustc` are links into two separate package
## directories, as nixpkgs' `cargo` and `rustc` are.
##
## THE CASES.
## 1. Shim first: `cargoExecutable` is the real cargo (through its links), and
##    `toolchainPath` names the real cargo's directory, not the shim's.
## 2. `REPRO_CARGO_REAL` set: the cargo it names, as the shim would run.
## 3. Shim first and no cargo behind it: "" (the convention does not match),
##    never the shim.
## 4. No shim: the first `cargo` on `PATH`, as before.
## 5. `isCargoShim` recognises the link and the shim's own file, and not a
##    cargo.
## 6. A second shim behind the first (two `repro` installations, each
##    prepending its own, as `test_rqe_cg5_plan_edge_builds_behind_the_cargo_shim`
##    does inside reprobuild's dev shell): the real cargo behind both, never
##    the second shim. `REPRO_CARGO_REAL` naming a shim is passed over too.
##
## Falsifying mutations: `cargoExecutable` returning `findExe("cargo")` fails
## cases 1, 2, 3 and 6 (it returns `<prefix>/bin/repro-cargo-shim`);
## `cargoBehindShim` returning the first candidate `findCargoBehind` names
## fails case 6 (it returns the second shim).
##
## MOCK POLICY: the shim and the cargo/rustc files are scripts written by the
## case. The unit under test only resolves paths (it runs nothing), so a real
## toolchain would add nothing but a dependency on the host.

import std/[os, strutils, tempfiles, unittest]

import repro_cargo_gc/real_cargo
import repro_standard_provider/conventions/rust
import repro_standard_provider/conventions/rust_plan_mode

proc writeExe(path: string) =
  createDir(path.parentDir)
  writeFile(path, "#!/bin/sh\nexit 0\n")
  setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

type Rig = object
  root, shimDir, shimFile, toolDir, cargoPkg, rustcPkg: string

proc addShim(prefix: string): string =
  ## A shim installed under `prefix` as packaging installs it; returns the
  ## directory that goes on `PATH`.
  writeExe(prefix / "bin" / "repro-cargo-shim")
  result = prefix / "libexec" / "repro-cargo-shim"
  createDir(result)
  createSymlink("../../bin/repro-cargo-shim", result / "cargo")

proc newRig(): Rig =
  result.root = createTempDir("rust-cargo-shim-", "")
  let prefix = result.root / "reprobuild"
  result.shimDir = addShim(prefix)
  result.shimFile = prefix / "bin" / "repro-cargo-shim"
  result.cargoPkg = result.root / "cargo-pkg" / "bin"
  result.rustcPkg = result.root / "rustc-pkg" / "bin"
  writeExe(result.cargoPkg / "cargo")
  writeExe(result.rustcPkg / "rustc")
  result.toolDir = result.root / "toolchain" / "bin"
  createDir(result.toolDir)
  createSymlink(result.cargoPkg / "cargo", result.toolDir / "cargo")
  createSymlink(result.rustcPkg / "rustc", result.toolDir / "rustc")

suite "the Rust convention's cargo behind the cargo shim":
  let savedPath = getEnv("PATH")
  let savedReal = getEnv(RealVar)
  var rig: Rig
  setup:
    rig = newRig()
    delEnv(RealVar)
  teardown:
    putEnv("PATH", savedPath)
    if savedReal.len > 0: putEnv(RealVar, savedReal) else: delEnv(RealVar)
    removeDir(rig.root)

  test "shim first: the real cargo, and its directory in the closed PATH":
    putEnv("PATH", rig.shimDir & ":" & rig.toolDir)
    # Anti-vacuity: the first `cargo` on this PATH is the shim.
    check isCargoShim(findExe("cargo", followSymlinks = false))
    let cargo = cargoExecutable()
    check cargo == expandFilename(rig.cargoPkg / "cargo")
    let path = toolchainPath(PlanToolchain(cargo: cargo,
      rustc: findExe("rustc"))).split(PathSep)
    check expandFilename(rig.cargoPkg) in path
    check expandFilename(rig.shimFile.parentDir) notin path
    check rig.shimDir notin path

  test "REPRO_CARGO_REAL names the cargo the shim would run":
    let other = rig.root / "other" / "bin" / "cargo"
    writeExe(other)
    putEnv("PATH", rig.shimDir & ":" & rig.toolDir)
    putEnv(RealVar, other)
    check cargoExecutable() == expandFilename(other)

  test "shim first and no cargo behind it: none, never the shim":
    putEnv("PATH", rig.shimDir & ":" & rig.rustcPkg)
    check cargoExecutable() == ""

  test "no shim: the first cargo on PATH":
    putEnv("PATH", rig.toolDir & ":" & rig.shimDir)
    check cargoExecutable() == findExe("cargo")
    check cargoExecutable() == expandFilename(rig.cargoPkg / "cargo")

  test "isCargoShim":
    check isCargoShim(rig.shimDir / "cargo")
    check isCargoShim(rig.shimFile)
    check not isCargoShim(rig.toolDir / "cargo")
    check not isCargoShim(rig.cargoPkg / "cargo")
    check not isCargoShim("")

  test "a second shim behind the first is passed over":
    let second = addShim(rig.root / "second-repro")
    putEnv("PATH", rig.shimDir & ":" & second & ":" & rig.toolDir)
    # Anti-vacuity: the candidate right behind the first shim is a shim.
    check isCargoShim(findCargoBehind(getEnv("PATH"), "",
      rig.shimDir / "cargo"))
    check cargoExecutable() == expandFilename(rig.cargoPkg / "cargo")
    putEnv(RealVar, second / "cargo")
    check cargoExecutable() == expandFilename(rig.cargoPkg / "cargo")
    putEnv("PATH", rig.shimDir & ":" & second)
    check cargoExecutable() == ""
