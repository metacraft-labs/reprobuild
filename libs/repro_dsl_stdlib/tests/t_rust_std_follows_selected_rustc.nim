## A cross build merges the standard library of the Rust release the
## recipe's `cargo` / `rustc` ranges select, not always the default one.
##
## THE NEED. The catalog offers more than one Rust release
## (`rust_toolchain_pins.RustReleases`: 1.94.0, the default, and 1.97.1),
## and a recipe raises its floor to reach the newer one: `cargo >=1.95`
## realizes cargo and rustc 1.97.1 through the versioned Nix arm and the
## release archive alike. A cross build (`repro build --target=<triple>`)
## then has `cargo_package` merge the target's `rust-std` component into a
## copy of that host rustc prefix. A standard library built by one rustc is
## not loadable by another, so the component must be the release the ranges
## selected. It used to be the default release whatever the recipe asked
## for, so a cross build with `cargo >=1.95` fetched the 1.94.0 component
## and its merge edge looked for a `rustc 1.94.0` the build had not
## realized. A range no offered release satisfies is refused by name, as
## the `uses:` declaration model requires, rather than merging a component
## outside it.
##
## WHAT IS EXERCISED, AND WHAT IS MOCKED. Nothing is mocked. The probe
## packages below declare their toolchain ranges as a recipe does, and the
## assertions read the fetch and merge edges the stdlib's sysroot adapter
## emits for them (the same calls `cargo_package` makes under a provider
## project root, which a unit test does not have) and the refusal
## `cargo_package` raises for an unsatisfiable range under `--target`, set
## the way the flag sets it (`REPRO_VARIANTS=targetTriple=<triple>`).
## Neither edge runs: the archive's URL and digest and the version the
## merge demands of the host rustc are visible in the scripts they carry.

import std/[os, strutils, unittest]

import repro_project_dsl
import repro_dsl_stdlib/adapters/rust_target_sysroot
import repro_dsl_stdlib/constructors/cargo_package
import repro_dsl_stdlib/rust_toolchain_pins

const
  Triple = "armv7-unknown-linux-musleabihf"
  Newer = RustRelease1971.version
  Default = RustDefaultRelease.version

package rustFloorRaisedProbe:
  # The shape of a consumer whose crates need a compiler newer than the
  # default: both halves of the toolchain raised past it.
  nativeBuildDeps:
    "cargo >=1.95"
    "rustc >=1.95"

package rustExactFloorProbe:
  # Only cargo named, at the newer release's own version.
  nativeBuildDeps:
    "cargo >=1.97.1"

package rustBuildDepsProbe:
  # The range written in the target-dependency block instead.
  buildDeps:
    "rustc >=1.95"

package rustOldFloorProbe:
  # A floor both releases satisfy keeps the default, as tool selection does.
  nativeBuildDeps:
    "cargo >=1.85"
    "rustc >=1.85"

package rustUnofferedProbe:
  nativeBuildDeps:
    "cargo >=1.98"

package rustDisjointProbe:
  # Each range alone is satisfiable; no one release satisfies both.
  nativeBuildDeps:
    "cargo >=1.95"
    "rustc <1.95"

proc scriptOf(act: BuildActionDef): string =
  for arg in act.call.arguments:
    result.add(arg.encodedValue)
    result.add('\n')

proc stdUrl(version: string): string =
  "https://static.rust-lang.org/dist/rust-std-" & version & "-" & Triple &
    ".tar.gz"

proc withTargetEnv(triple: string; body: proc()) =
  let saved = getEnv("REPRO_VARIANTS")
  putEnv("REPRO_VARIANTS", "targetTriple=" & triple)
  try:
    body()
  finally:
    if saved.len > 0: putEnv("REPRO_VARIANTS", saved)
    else: delEnv("REPRO_VARIANTS")

proc sysrootEdges(dir, packageName: string): (BuildActionDef, BuildActionDef) =
  resetBuildActionRegistry()
  let fetch = emitRustStdFetchAction(dir, packageName, Triple)
  (fetch, emitRustTargetSysrootAction(dir, packageName, Triple, fetch))

suite "a cross build merges the rust-std of the release its ranges select":

  let dir = getTempDir() / ("t_rust_std_follows_" & $getCurrentProcessId())
  createDir(dir)

  test "cargo and rustc raised past the default merge the newer release":
    check Newer != Default
    let (fetch, merge) = sysrootEdges(dir, "rustFloorRaisedProbe")
    let fetchScript = scriptOf(fetch)
    let mergeScript = scriptOf(merge)
    # The component fetched is the newer release's, by its own digest.
    check stdUrl(Newer) in fetchScript
    check rustStdComponent(Triple, Newer).sha256 in fetchScript
    check stdUrl(Default) notin fetchScript
    # The merge demands the host rustc of that release, never the default.
    check ("rustc " & Newer & " ") in mergeScript
    check ("rustc " & Default & " ") notin mergeScript
    check merge.inputs == @[fetch.outputs[0]]

  test "a cargo floor alone selects the release, as it does for the host tools":
    let (fetch, merge) = sysrootEdges(dir, "rustExactFloorProbe")
    check stdUrl(Newer) in scriptOf(fetch)
    check ("rustc " & Newer & " ") in scriptOf(merge)

  test "a range in buildDeps is honoured too":
    let (fetch, merge) = sysrootEdges(dir, "rustBuildDepsProbe")
    check stdUrl(Newer) in scriptOf(fetch)
    check ("rustc " & Newer & " ") in scriptOf(merge)

  test "a floor every release satisfies keeps the default release":
    let (fetch, merge) = sysrootEdges(dir, "rustOldFloorProbe")
    check stdUrl(Default) in scriptOf(fetch)
    check ("rustc " & Default & " ") in scriptOf(merge)

  test "a package that names no Rust range keeps the default release":
    let (fetch, merge) = sysrootEdges(dir, "probeWithoutDeclarations")
    check stdUrl(Default) in scriptOf(fetch)
    check ("rustc " & Default & " ") in scriptOf(merge)

  test "a range no offered release satisfies is refused by name":
    for probe in ["rustUnofferedProbe", "rustDisjointProbe"]:
      withTargetEnv(Triple, proc() =
        resetBuildActionRegistry()
        setCurrentOwningPackageOverride(probe)
        defer: clearCurrentOwningPackageOverride()
        var refusal = ""
        try:
          discard cargo_package()
        except ValueError as e:
          refusal = e.msg
        checkpoint(probe & ": " & refusal)
        check refusal.len > 0
        # Names the package, the ranges and what the catalog offers.
        check probe in refusal
        check "cargo >=1.95" in refusal or "cargo >=1.98" in refusal
        check Default in refusal
        check Newer in refusal)

  removeDir(dir)
