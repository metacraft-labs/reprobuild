## A registry crate's rustc edge built from a unit of cargo's plan
## (`registryCrateUnitEdge`) refuses a unit that is not a compile of this
## crate's library from its store prefix, and creates nothing when it does.
##
## Setup: one real `.crate` made by `cargo package` (a library with a
## `src/main.rs` beside its `src/lib.rs`, so a binary's crate root exists in
## the prefix), put in a directory mirror by its checksum and fetched into a
## private store root by the production fetch. A well-formed unit, shaped as
## the plan gives one (cargo's argv for a dependency, run in the prefix,
## writing an rlib, an rmeta and a dep-info file), is accepted: the positive
## control. Each case then changes one thing about it and expects the
## refusal (`rcrUnit`) naming what is wrong, with no output directory made:
## a working directory other than the prefix; a crate name other than the
## manifest's library; the binary's root, or no crate root at all; a remap
## of its own; a missing rlib or rmeta; a crate type other than `lib` or
## `rlib`.
##
## Falsifying mutations (applied, observed to fail, reverted): deleting every
## planned-unit refusal of `checkRegistryCrateUnit` fails every case but the
## control; dropping its crate-type check alone fails the binary and cdylib
## cases.
##
## No mocks: the production fetch and store, a real crate. Nothing is
## compiled; the edge is only constructed.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, sequtils, strutils, tables, tempfiles, unittest]

import repro_core/ambient_execution
import repro_test_support/reasoned_skip

import ./crate_fixtures
import repro_lock/identity

proc unitFor(prefix, outDir: string): RegistryCrateUnit =
  let h = "00112233aabbccdd"
  RegistryCrateUnit(governingLockIdentity: lockIdentityOutsideSolvedGraph(),
      hash: h, crateName: "rqu",
    argv: @["rustc", "--crate-name", "rqu", "--edition=2021",
      prefix / "src" / "lib.rs", "--crate-type", "lib",
      "--emit=dep-info,metadata,link", "-C", "embed-bitcode=no",
      "-C", "metadata=" & h, "-C", "extra-filename=-" & h,
      "--out-dir", outDir, "--cap-lints", "allow"],
    cwd: prefix, env: @["CARGO_PKG_NAME=rqu"], outDir: outDir,
    outputs: @[outDir / ("librqu-" & h & ".rlib"),
      outDir / ("librqu-" & h & ".rmeta"), outDir / ("rqu-" & h & ".d")],
    isolateHostEnvironment: true)

proc refusal(row: CrateRow; store: string; u: RegistryCrateUnit): string =
  ## The refusal's message, or "" when the unit was accepted.
  try:
    discard registryCrateUnitEdge(row, store, u)
  except RegistryCrateRefusal as e:
    check e.reason == rcrUnit
    return e.msg

let hasCargo = uncontrolledFindExe("cargo").len > 0

suite "a registry crate's edge from a planned unit":
  test "a unit that is not this crate's library compile is refused":
    if not hasCargo:
      skip("no cargo on PATH: the fixture crate is made by cargo package")
    else:
      let work = createTempDir("registry-unit-edge-", "")
      defer: removeTestTree(work)
      let bytes = packCrate(work, "rqu", "0.1.0", @[
        ("src/lib.rs", "pub fn u() {}\n"), ("src/main.rs", "fn main() {}\n")])
      let row = CrateRow(name: "rqu", version: "0.1.0",
        cksum: sha256Hex(bytes))
      let mirror = work / "mirror"
      createDir(parentDir(mirror / crateObjectPath(row.cksum)))
      writeFile(mirror / crateObjectPath(row.cksum), bytes)
      let store = work / "store"
      var cfg = defaultCrateFetchConfig(work / "state", @[parseMirror(mirror)])
      cfg.storeRoot = store
      cfg.originBase = ""
      let fetched = fetchLockedCrates(@[row], cfg)
      require fetched.ok
      let prefix = fetched.crates[0].prefix

      # The positive control.
      let good = unitFor(prefix, work / "out-good")
      let e = registryCrateUnitEdge(row, store, good)
      check e.argvDifference == @["--remap-path-prefix=" & prefix &
        "=rqu-0.1.0"]
      check e.action.outputs == good.outputs[0 .. 1]

      proc changed(f: proc (u: var RegistryCrateUnit)): RegistryCrateUnit =
        result = unitFor(prefix, work / "out-refused")
        f(result)
      let cases = [
        ("a working directory other than the prefix",
          changed(proc (u: var RegistryCrateUnit) = u.cwd = work),
          "not in the crate's prefix"),
        ("another crate name",
          changed(proc (u: var RegistryCrateUnit) = u.crateName = "other"),
          "not the library rqu"),
        ("the binary's crate root",
          changed(proc (u: var RegistryCrateUnit) =
            u.argv[4] = prefix / "src" / "main.rs"),
          "does not compile the crate root"),
        ("no crate root",
          changed(proc (u: var RegistryCrateUnit) = u.argv.delete(4)),
          "does not compile the crate root"),
        ("a remap of its own",
          changed(proc (u: var RegistryCrateUnit) =
            u.argv.add "--remap-path-prefix=" & prefix & "=x"),
          "already passes --remap-path-prefix"),
        ("no rlib",
          changed(proc (u: var RegistryCrateUnit) = u.outputs.delete(0)),
          "both an rlib and an rmeta"),
        ("no rmeta",
          changed(proc (u: var RegistryCrateUnit) = u.outputs.delete(1)),
          "both an rlib and an rmeta"),
        ("a binary crate type",
          changed(proc (u: var RegistryCrateUnit) = u.argv[6] = "bin"),
          "has crate type bin"),
        ("a cdylib crate type",
          changed(proc (u: var RegistryCrateUnit) = u.argv[6] = "cdylib"),
          "has crate type cdylib")]
      for (what, unit, expected) in cases:
        checkpoint what
        let msg = refusal(row, store, unit)
        checkpoint msg
        check expected in msg
        check not dirExists(work / "out-refused")

  test "a proc-macro crate's planned unit is built only as its proc-macro":
    # Cargo records a proc-macro crate's unit as a host unit,
    # `--crate-type proc-macro`, writing one dynamic library its dependents
    # load. That unit is accepted, its one declared output the library; the
    # same crate compiled as a library, a proc-macro unit with an rlib among
    # its outputs, and a library crate compiled as a proc-macro are refused.
    if not hasCargo:
      skip("no cargo on PATH: the fixture crate is made by cargo package")
    else:
      let work = createTempDir("registry-unit-edge-pm-", "")
      defer: removeTestTree(work)
      let packed = packCrates(work, @[
        FixturePackage(name: "rqpm", version: "0.1.0",
          manifestExtra: "proc-macro = true\n",
          files: @[("src/lib.rs", "extern crate proc_macro;\n")]),
        FixturePackage(name: "rqu", version: "0.1.0",
          files: @[("src/lib.rs", "pub fn u() {}\n")])])
      let mirror = work / "mirror"
      var rows: seq[CrateRow]
      for name in ["rqpm", "rqu"]:
        let row = CrateRow(name: name, version: "0.1.0",
          cksum: sha256Hex(packed[name]))
        rows.add row
        createDir(parentDir(mirror / crateObjectPath(row.cksum)))
        writeFile(mirror / crateObjectPath(row.cksum), packed[name])
      let store = work / "store"
      var cfg = defaultCrateFetchConfig(work / "state", @[parseMirror(mirror)])
      cfg.storeRoot = store
      cfg.originBase = ""
      let fetched = fetchLockedCrates(rows, cfg)
      require fetched.ok
      var pmPrefix, libPrefix: string
      for c in fetched.crates:
        if c.row.name == "rqpm": pmPrefix = c.prefix
        else: libPrefix = c.prefix

      proc procMacroUnit(name, prefix, outDir: string): RegistryCrateUnit =
        ## The unit cargo records for a proc-macro: crate type proc-macro,
        ## `--emit=dep-info,link`, one dynamic library.
        let h = "0123456789abcdef"
        RegistryCrateUnit(
          governingLockIdentity: lockIdentityOutsideSolvedGraph(),
          hash: h, crateName: name,
          argv: @["rustc", "--crate-name", name, "--edition=2021",
            prefix / "src" / "lib.rs", "--crate-type", "proc-macro",
            "--emit=dep-info,link", "-C", "prefer-dynamic", "-C",
            "metadata=" & h, "-C", "extra-filename=-" & h,
            "--out-dir", outDir, "--extern", "proc_macro"],
          cwd: prefix, env: @["CARGO_PKG_NAME=" & name], outDir: outDir,
          outputs: @[outDir / ("lib" & name & "-" & h & ".so"),
            outDir / (name & "-" & h & ".d")],
          isolateHostEnvironment: true)

      # The positive control: the proc-macro unit is accepted.
      let good = procMacroUnit("rqpm", pmPrefix, work / "out-good")
      let e = registryCrateUnitEdge(rows[0], store, good)
      check e.dylib == good.outputs[0]
      check e.rlib.len == 0 and e.rmeta.len == 0
      check e.action.outputs == @[good.outputs[0]]
      # A rebuild must not see the previous run's library (Nix's linker
      # wrapper would put the output directory into its run path).
      check e.spec.removeBeforeRun == e.action.outputs
      check e.argvDifference == @["--remap-path-prefix=" & pmPrefix &
        "=rqpm-0.1.0"]

      var asLib = unitFor(pmPrefix, work / "out-refused")
      asLib.crateName = "rqpm"
      asLib.argv[2] = "rqpm"
      var withRlib = procMacroUnit("rqpm", pmPrefix, work / "out-refused")
      withRlib.outputs.add work / "out-refused" / "librqpm-x.rlib"
      var mixed = procMacroUnit("rqpm", pmPrefix, work / "out-refused")
      mixed.argv[6] = "proc-macro,lib"
      var noLibrary = procMacroUnit("rqpm", pmPrefix, work / "out-refused")
      noLibrary.outputs.delete(0)
      let notAMacro = procMacroUnit("rqu", libPrefix, work / "out-refused")
      let cases = [
        ("the proc-macro crate compiled as a library", rows[0], asLib,
          rcrProcMacro, "is a proc-macro crate"),
        ("a proc-macro unit that also writes an rlib", rows[0], withRlib,
          rcrUnit, "exactly one dynamic library"),
        ("a proc-macro unit that writes no dynamic library", rows[0],
          noLibrary, rcrUnit, "exactly one dynamic library"),
        ("a proc-macro compiled with another crate type", rows[0], mixed,
          rcrUnit, "proc-macro alone"),
        ("a library crate compiled as a proc-macro", rows[1], notAMacro,
          rcrUnit, "has crate type proc-macro")]
      for (what, row, unit, reason, expected) in cases:
        checkpoint what
        try:
          discard registryCrateUnitEdge(row, store, unit)
          checkpoint "accepted"
          check false
        except RegistryCrateRefusal as err:
          checkpoint err.msg
          check err.reason == reason
          check expected in err.msg
        check not dirExists(work / "out-refused")
