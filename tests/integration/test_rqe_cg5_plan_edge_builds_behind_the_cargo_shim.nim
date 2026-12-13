## A crates.io workspace built from cargo's plan builds when the cargo shim
## is the first `cargo` on `PATH`, as it is in reprobuild's own dev shell.
##
## THE CONTRACT. The cargo shim (docs/cargo-gc.md "The cargo shim") is a
## recording wrapper that a dev shell's `shellHook` puts first on `PATH`; it
## is no part of the Rust toolchain. The Rust convention resolves the
## toolchain's cargo behind it (`rust.cargoExecutable`,
## `real_cargo.cargoBehindShim`), so the plan edge's closed `PATH`
## (`rust_plan_mode.toolchainPath`) names the real cargo's directory.
##
## THE DEFECT. The convention took `findExe("cargo")`, which follows
## symbolic links, so the shim's `libexec/repro-cargo-shim/cargo` resolved to
## `<prefix>/bin/repro-cargo-shim`, and `rustc` to its own package's `bin/`,
## which holds no cargo. The plan edge's closed `PATH` was those directories
## and the C driver's, so the shim found no cargo to run:
## `repro-cargo-shim: cannot find the real cargo on PATH`, and the plan edge
## failed with exit 127 from `cargo metadata`.
##
## THE FIXTURE. The shim built from this tree, laid out as the Nix package and
## `install-on-distributions.sh` lay it out: `<prefix>/bin/repro-cargo-shim`
## and the link `<prefix>/libexec/repro-cargo-shim/cargo` to it, that
## directory first on the builds' `PATH` and the case's Nix store toolchain
## after it (`reproBuildEnv`). The workspace is the registry fixture of
## `test_rqe_cg5_fetch_edges_run_in_repro_build`, built wholly by the plan's
## edges.
##
## THE CHECKS. The build succeeds; the plan edge runs and succeeds; unit
## edges run; the binary prints what cargo's would.
##
## Falsifying mutation: `cargoExecutable` returning `findExe("cargo")` again
## fails the build with the shim's "cannot find the real cargo on PATH" in
## the plan edge's output.
##
## MOCK POLICY: NO MOCKS. The real CLI, engine, shim, cargo and rustc; real
## `.crate` files in a real store root.

import std/[json, os, osproc, strtabs, strutils, tempfiles, unittest]

import repro_test_support

import ./rqe_cg5_mode_a_support
import ./rqe_cg5_plan_fixture
import ./rqe_cg5_repro_build_support

proc findBinary(dir, stem: string): string =
  for path in walkDirRec(dir, yieldFilter = {pcFile}):
    let name = path.extractFilename
    if name.startsWith(stem & "-") and not name.contains('.') and
        fpUserExec in getFilePermissions(path):
      return path

proc installShim(prefix: string): string =
  ## The shim built from this tree installed under `prefix` as packaging
  ## installs it; returns the directory to put first on `PATH`.
  let repoRoot = currentSourcePath().parentDir.parentDir.parentDir
  let built = requireBinary(reproBinaryPath(repoRoot, "repro-cargo-shim"),
    "reprobuild.apps.repro-cargo-shim")
  createDir(prefix / "bin")
  copyFileWithPermissions(built, prefix / "bin" / "repro-cargo-shim")
  result = prefix / "libexec" / "repro-cargo-shim"
  createDir(result)
  createSymlink("../../bin/repro-cargo-shim", result / "cargo")

suite "the plan edge builds behind the cargo shim":

  test "test_rqe_cg5_plan_edge_builds_behind_the_cargo_shim":
    let work = createTempDir("rqe-cg5-shim-", "")
    defer: removeTestTree(work)
    let reg = setupRegistry(work, smReal, withRegmid = true)
    let ws = work / "ws"
    writeRegistryWorkspace(ws)
    lockWorkspace(ws, work, reg)
    var env = reproBuildEnv(work, reg)
    let shimDir = installShim(work / "shim-prefix")
    var shimFirst = false
    for item in env.vars.mitems:
      if item[0] == "PATH":
        item[1] = shimDir & ":" & item[1]
        shimFirst = true
    require shimFirst
    # Anti-vacuity: on this PATH the first `cargo` is the shim, and the
    # shim (run as `cargo`) reaches a real cargo behind it.
    let shimEnv = newStringTable(modeCaseSensitive)
    for (k, v) in env.vars: shimEnv[k] = v
    let viaShim = execCmdEx("cargo --version", env = shimEnv)
    checkpoint viaShim.output
    require viaShim.exitCode == 0
    require viaShim.output.startsWith("cargo ")
    let o = reproBuild(env, ws)
    checkpoint o.describe
    check "cannot find the real cargo" notin o.output
    require o.code == 0
    let plan = o.launchedIds("cargo.plan/")
    check plan.len == 1
    for id in plan:
      check o.action(id){"status"}.getStr() == "asSucceeded"
    check o.launchedIds("cargo.rustc/").len > 0
    let app = findBinary(ws / ".repro" / "build" / "cargo-units", "app")
    require app.len > 0
    check execCmdEx(app).output.strip() == "util:5 51"
