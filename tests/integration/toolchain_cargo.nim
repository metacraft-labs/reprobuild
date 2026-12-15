## The toolchain's real `cargo`, for tests that compare against bare cargo or
## run it as an oracle.
##
## A dev shell can put the cargo shim first on `PATH` (reprobuild's own does
## on Linux: the shim of the `repro` it provides, installed as
## `libexec/repro-cargo-shim/cargo`; docs/cargo-gc.md). `findExe("cargo")`
## then answers the shim, not cargo: the shim records what it runs and sets
## its own `REPRO_CARGO_SHIM_*` variables in cargo's environment, so a test
## that takes it for bare cargo compares the shim with itself. This module
## takes the cargo that shim would run instead, by the rule the shim and the
## Rust convention share (`repro_cargo_gc/real_cargo.cargoBehindShim`).

import std/os
import repro_cargo_gc/real_cargo

proc toolchainCargo*(): string =
  ## The first `cargo` on `PATH`, or, when that is the cargo shim, the cargo
  ## the shim would run (`REPRO_CARGO_REAL`, else the next `cargo` on `PATH`
  ## after it, passing over any further shim). Not resolved through symbolic
  ## links, so a rustup proxy still sees the name it dispatches on. "" when
  ## there is none.
  let onPath = findExe("cargo", followSymlinks = false)
  if onPath.len == 0 or not isCargoShim(onPath):
    return findExe("cargo")
  cargoBehindShim(onPath, getEnv("PATH"), getEnv(RealVar))
