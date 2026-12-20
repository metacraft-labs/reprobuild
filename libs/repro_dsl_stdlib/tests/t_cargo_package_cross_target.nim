## `cargo_package` cross-compiles a workspace member for another target.
##
## THE NEED. A Rust service for a 32-bit ARM add-on host (agent-harbor's
## `llm-api-proxy` for rpi2) is built on an x86-64 host. That takes
## `--target` on both cargo steps, `-p` + `--path crates/<member>` because
## the source is a virtual workspace, and a C toolchain for the target that
## the `*-sys` crates' build scripts reach through `CC_<triple>` and that
## rustc links through `CARGO_TARGET_<TRIPLE>_LINKER`. Before this, none of
## those had a typed surface (reprobuild-pm issue
## 2026-10-30-cargo-package-cannot-cross-compile-a-workspace-member-for-armv7).
##
## WHAT IS EXERCISED, AND WHAT IS MOCKED. Nothing is mocked. The cargo typed
## tool and the constructor are driven as a recipe drives them, with no
## provider project root (so no fetch and no vendor edge: the constructor
## takes its `else` branches, which is also what a recipe compiled for
## interface extraction sees), and the assertions read the rendered argv and
## the recorded environment of the actions the registry holds. The wrapper
## texts are checked as text: they are what a shell will run, so the filter
## they implement is visible in them.

import std/[os, sequtils, strutils, unittest]

import repro_project_dsl
import repro_dsl_stdlib/active_context
import repro_dsl_stdlib/adapters/cross_zig
import repro_dsl_stdlib/adapters/rust_target_sysroot
import repro_dsl_stdlib/constructors/cargo_package
import repro_dsl_stdlib/packages/cargo as cargo_module

const
  Triple = "armv7-unknown-linux-musleabihf"
  cargoTool = cargo_module.cargo

proc argvOf(act: BuildActionDef): seq[string] =
  for arg in act.call.arguments:
    var values = @[arg.encodedValue]
    if arg.nimType == "seq[string]":
      values = arg.encodedValue.split('\x1f')
      if values.len == 1 and values[0].len == 0:
        values = @[]
    for value in values:
      case arg.format
      of cafConcat:
        result.add(arg.alias & value)
      else:
        if arg.alias.len == 0:
          result.add(value)
        elif arg.nimType == "bool":
          result.add(arg.alias)
        else:
          result.add(arg.alias)
          result.add(value)

proc containsPair(argv: seq[string]; flag, value: string): bool =
  for i in 0 ..< argv.len - 1:
    if argv[i] == flag and argv[i + 1] == value:
      return true

proc envValue(act: BuildActionDef; name: string): string =
  for (k, v) in act.env:
    if k == name: return v
  ""

package zigOnlyProbe:
  nativeBuildDeps:
    "nim >=2.2"
    "zig >=0.13 <0.14"

package zigWithShProbe:
  nativeBuildDeps:
    "sh"
    "zig >=0.13 <0.14"

package noZigProbe:
  nativeBuildDeps:
    "nim >=2.2"

suite "cargo typed tool: --target":

  test "cargo.build and cargo.install carry --target":
    resetBuildActionRegistry()
    discard cargoTool.build(locked = true, target = Triple)
    discard cargoTool.install(locked = true, target = Triple, root = "r")
    let recorded = registeredBuildActions()
    check recorded.len == 2
    for act in recorded:
      check argvOf(act).containsPair("--target", Triple)

  test "cargo.build and cargo.install name the vendored config with --config":
    # cargo reads `.cargo/config.toml` from its working directory upward,
    # not from the manifest's; cargo_package runs it from the recipe root,
    # so the vendored-sources file is named explicitly.
    resetBuildActionRegistry()
    discard cargoTool.build(locked = true, config = "src/.cargo/config.toml")
    discard cargoTool.install(locked = true, root = "r",
      config = "src/.cargo/config.toml")
    for act in registeredBuildActions():
      check argvOf(act).containsPair("--config", "src/.cargo/config.toml")
    resetBuildActionRegistry()
    discard cargoTool.build(locked = true)
    check "--config" notin argvOf(registeredBuildActions()[0])

  test "an omitted target emits no flag":
    # Every existing cargo edge goes through this wrapper; a flag that
    # appeared by default would change every fingerprint for nothing.
    resetBuildActionRegistry()
    discard cargoTool.build(locked = true)
    discard cargoTool.install(locked = true, root = "r")
    for act in registeredBuildActions():
      check "--target" notin argvOf(act)

suite "cross_zig: the target table and the environment":

  test "the armv7 row is Debian's armhf baseline":
    let t = zigCrossTarget(Triple)
    check t.zigTarget == "arm-linux-musleabihf"
    check t.mcpu == "generic+v7a+vfp3d16+thumb2"

  test "the glibc armv7 row is the Pi's own C library, linked dynamically":
    check isZigCrossTriple("armv7-unknown-linux-gnueabihf")
    let t = zigCrossTarget("armv7-unknown-linux-gnueabihf")
    # 2.38: what the trixie armhf libraries the appliance links require
    # (GLIBC_2.38, `__isoc23_strtol`), measured from their .debs.
    check t.zigTarget == "arm-linux-gnueabihf.2.38"
    check isZigGlibcTarget(t)
    check not isZigGlibcTarget(zigCrossTarget(Triple))
    # No static-musl flags for glibc; the remap still applies.
    check zigCrossRustflags("", "armv7-unknown-linux-gnueabihf") == ""
    check zigCrossRustflags("/p", "armv7-unknown-linux-gnueabihf") ==
      "--remap-path-prefix=/p=" & ZigCrossRemapTarget
    check zigCrossRustflags("", Triple) == ZigCrossRustflags

  test "only the musl rows drop -lgcc_s from a Rust link":
    # zig links compiler-rt in its place for musl, which the measured armv7
    # musl link relies on. For the glibc row nothing has been measured (the
    # catalog has no rust-std for it), so the flag stays and a link fails
    # by name rather than producing an unchecked unwinder.
    let musl = zigCrossWrapperScript("rust-linker",
      zigCrossTarget("armv7-unknown-linux-musleabihf"), "/w/lib")
    let glibc = zigCrossWrapperScript("rust-linker",
      zigCrossTarget("armv7-unknown-linux-gnueabihf"), "/w/lib")
    check "-lgcc_s|--target=*) continue;;" in musl
    check not glibc.splitLines().anyIt(
      not it.strip().startsWith("#") and "-lgcc_s" in it)
    check "--target=*) continue;;" in glibc

  test "the C wrappers drop -latomic, which zig's compiler-rt replaces":
    # io-mon's config.nims links -latomic on 32-bit ARM for gcc, whose
    # ARMv6 baseline calls the 64-bit atomics out of line. zig ships no
    # libatomic and resolves those calls from compiler-rt, so the flag would
    # only fail the link ("unable to find dynamic system library 'atomic'").
    for triple in ["armv7-unknown-linux-gnueabihf",
                   "armv7-unknown-linux-musleabihf"]:
      for role in ["cc", "c++"]:
        let script = zigCrossWrapperScript(role, zigCrossTarget(triple),
          "/w/lib")
        check "-latomic|--target=*) continue;;" in script

  test "an unknown triple is refused by name, with the known ones":
    expect ValueError:
      discard zigCrossTarget("mips-unknown-linux-gnu")
    try:
      discard zigCrossTarget("mips-unknown-linux-gnu")
    except ValueError as e:
      check "mips-unknown-linux-gnu" in e.msg
      check Triple in e.msg

  test "the environment names every role cargo and cc read":
    let env = zigCrossCargoEnv(Triple, "/w")
    var m: seq[string] = @[]
    for (k, v) in env: m.add(k & "=" & v)
    check "CC_armv7_unknown_linux_musleabihf=/w/cc" in m
    check "CXX_armv7_unknown_linux_musleabihf=/w/c++" in m
    check "AR_armv7_unknown_linux_musleabihf=/w/ar" in m
    check "CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_LINKER=/w/rust-linker" in m
    check ("CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_RUSTFLAGS=" &
      "-C target-feature=+crt-static -C link-self-contained=no") in m

  test "the project root is remapped out of the binary":
    # Two builds of one recipe from two checkouts must agree byte for byte;
    # rustc's panic-location strings carry source paths under the project
    # root (the extracted tree, the vendored crates), so the root is
    # spelled `/build` in the binary. Without this, a digest a profile
    # pins would hold only for the checkout that produced it.
    let env = zigCrossCargoEnv(Triple, "/w", remapRoot = "/home/x/proj")
    var rustflags = ""
    for (k, v) in env:
      if k == "CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_RUSTFLAGS":
        rustflags = v
    check rustflags.endsWith(" --remap-path-prefix=/home/x/proj=/build")
    check rustflags.startsWith(ZigCrossRustflags)
    # Without a root (no project root at emission) there is nothing to
    # remap, and the flags are the static-musl flags alone.
    check zigCrossRustflags("") == ZigCrossRustflags

  test "the wrappers filter what zig's driver rejects":
    let t = zigCrossTarget(Triple)
    let cc = zigCrossWrapperScript("cc", t, "/w/lib")
    check "--target=*) continue" in cc
    check "exec zig cc -target arm-linux-musleabihf -mcpu=generic+v7a+vfp3d16+thumb2" in cc
    let ld = zigCrossWrapperScript("rust-linker", t, "/w/lib")
    for obj in ["crt1.o", "crti.o", "crtn.o", "crtbegin.o", "crtend.o",
                "rcrt1.o", "Scrt1.o"]:
      check ("*/self-contained/" & obj) in ld
    check "-lgcc_s" in ld
    check "-L\"/w/lib\"" in ld
    check zigCrossWrapperScript("ar", t, "/w/lib") == "#!/bin/sh\nexec zig ar \"$@\"\n"
    # No path of the emitting machine: zig is found on the edge's PATH. The
    # C wrappers name `/nix/store/` as a PATTERN (they map every store
    # directory a compile reads to its name), so the check is for a
    # concrete store path: the prefix followed by a 32-character hash.
    for role in ["cc", "c++", "ar", "ranlib", "rust-linker"]:
      let text = zigCrossWrapperScript(role, t, "/w/lib")
      var concrete = false
      var at = text.find("/nix/store/")
      while at >= 0:
        let rest = text[at + "/nix/store/".len .. ^1]
        if rest.len > 32 and rest[0 ..< 32].allIt(it in {'0'..'9', 'a'..'z'}):
          concrete = true
        at = text.find("/nix/store/", at + 1)
      check not concrete

  test "the wrapper action writes the five roles and the empty libatomic":
    resetBuildActionRegistry()
    let act = emitZigCrossWrappersAction("/proj", "pkg", Triple)
    check act.id == "zig-cross-wrappers-pkg-" & Triple
    # argv is `sh -c <script>`; the recorded call also carries the cwd as a
    # trailing argument, so take the operand of `-c` rather than the last.
    let argv = argvOf(act)
    let script = argv[argv.find("-c") + 1]
    # The wrappers live in the triple's `zig/` subdirectory: the edge clears
    # only that, because the rust-std fetch and the sysroot merge write their
    # own subdirectories beside it.
    for role in ["cc", "c++", "ar", "ranlib", "rust-linker"]:
      check ("/proj/.repro/build/cross/" & Triple & "/zig/" & role & "'") in script
    check "zig ar rc '/proj/.repro/build/cross/" & Triple & "/zig/lib/libatomic.a'" in script
    check act.outputs == @["/proj" / ".repro/build/cross" / Triple / "zig"]
    check ("rm -rf '/proj/.repro/build/cross/" & Triple & "'") notin script
    # Exactly the adapter's own tools: `sh`, `install-file` (the stdlib's
    # GNU coreutils, whose directory carries `rm` / `mkdir` / `chmod`) and
    # `zig` -- none a recipe has to
    # declare beyond `zig`, and nothing that only resolves by sitting beside
    # some other declared tool.
    check act.toolIdentityRefs == @["sh", "install-file", "zig"]

  test "declaring zig declares the wrapper edge's sh and install-file":
    # Reprobuild-Standard-Library.md, `cross_zig` (amended 2026-11-01).
    proc natives(name: string): seq[string] =
      for pkg in registeredPackages():
        if pkg.packageName == name:
          for use in pkg.nativeBuildDeps:
            result.add(use.executableName)
    check natives("zigOnlyProbe") == @["nim", "zig", "sh", "install-file"]
    # A recipe's own declaration is kept, not doubled.
    check natives("zigWithShProbe") == @["sh", "zig", "install-file"]
    # No zig, nothing added.
    check natives("noZigProbe") == @["nim"]

suite "cargo_package: target, zig cross toolchain, workspace member":

  test "the cargo edges carry --target, -p, the member path and the zig env":
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    let res = cargo_package(target = Triple, zigCross = true,
                            package = "llm-api-proxy",
                            installPath = "crates/llm-api-proxy")
    let build = argvOf(res.compileEdge)
    check build.containsPair("--target", Triple)
    check build.containsPair("--package", "llm-api-proxy")
    let install = argvOf(res.installEdge)
    check install.containsPair("--target", Triple)
    check install.containsPair("--path", "src" / "crates/llm-api-proxy")
    # A re-run lands on its own previous output; cargo replaces it.
    check "--force" in install
    for edge in [res.compileEdge, res.installEdge]:
      check edge.envValue("CC_armv7_unknown_linux_musleabihf").endsWith("/cc")
      check edge.envValue("CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_LINKER")
        .endsWith("/rust-linker")
      # No provider project root in this test, so no remap is added.
      check edge.envValue("CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_RUSTFLAGS") ==
        ZigCrossRustflags

  test "a recipe's own extraEnv survives beside the zig env":
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    let res = cargo_package(target = Triple, zigCross = true,
      extraEnv = @[("OPENSSL_NO_VENDOR", "1")])
    check res.compileEdge.envValue("OPENSSL_NO_VENDOR") == "1"
    check res.compileEdge.envValue("CC_armv7_unknown_linux_musleabihf").len > 0

  test "a native build is unchanged":
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    let res = cargo_package()
    check "--target" notin argvOf(res.compileEdge)
    check "--package" notin argvOf(res.compileEdge)
    check argvOf(res.installEdge).containsPair("--path", "src")
    check res.compileEdge.envValue("CC_armv7_unknown_linux_musleabihf") == ""

  test "zigCross without a target is refused":
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    expect ValueError:
      discard cargo_package(zigCross = true)

# ---------------------------------------------------------------------------
# A15: the target comes from the build, not the recipe.
#
# `repro build --target=<triple>` writes `targetTriple=<triple>` into
# `REPRO_VARIANTS` (the same assignment `--variant` writes); the stdlib's one
# variant read site falls back to it when no package declared the variant,
# the active context's `crossTarget` slot is filled by the adapter that claims
# the triple, and `cargo_package()` reads that. The env is what these cases
# set, because it is what the flag sets.
# ---------------------------------------------------------------------------

proc withTargetEnv(triple: string; body: proc()) =
  let saved = getEnv("REPRO_VARIANTS")
  putEnv("REPRO_VARIANTS", "targetTriple=" & triple)
  try:
    body()
  finally:
    if saved.len > 0: putEnv("REPRO_VARIANTS", saved)
    else: delEnv("REPRO_VARIANTS")

suite "the active cross target selects the zig adapter":

  test "a listed triple is answered by the zig adapter":
    withTargetEnv(Triple, proc() =
      let ct = activeCrossTarget()
      check ct.name == "cross-zig-" & Triple
      check ct.triple == Triple
      check not ct.isNative
      check isZigCrossTarget(ct)
      check ct.cFlags == @["-target", "arm-linux-musleabihf",
                           "-mcpu=generic+v7a+vfp3d16+thumb2"]
      check ct.linkFlags == ct.cFlags
      check ct.targetTriple() == Triple
      check ct.hostPrefix() == "")

  test "no target means the native adapter":
    delEnv("REPRO_VARIANTS")
    let ct = activeCrossTarget()
    check ct.isNative
    check not isZigCrossTarget(ct)
    check ct.tripleOrEmpty() == ""

  test "`native` spelled out is the native adapter too":
    withTargetEnv("native", proc() =
      check activeCrossTarget().isNative)

  test "an unlisted triple is served by the generic stub, not by zig":
    withTargetEnv("mips-unknown-linux-gnu", proc() =
      let ct = activeCrossTarget()
      check not ct.isNative
      check ct.triple == "mips-unknown-linux-gnu"
      check not isZigCrossTarget(ct))

suite "cargo_package reads the active cross target":

  test "with --target the recipe spells nothing and the edges are cross":
    withTargetEnv(Triple, proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      let res = cargo_package()
      check argvOf(res.compileEdge).containsPair("--target", Triple)
      check argvOf(res.installEdge).containsPair("--target", Triple)
      check res.compileEdge.envValue("CC_armv7_unknown_linux_musleabihf")
        .endsWith("/cc")
      check res.compileEdge.envValue(
        "CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_RUSTFLAGS") ==
          ZigCrossRustflags)
    # The falsifier: the same call without the target is a native build.
    # Without the env fallback in `toolchain_policy` both calls would be
    # native and the case above would have been the one to fail.
    delEnv("REPRO_VARIANTS")
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    let native = cargo_package()
    check "--target" notin argvOf(native.compileEdge)
    check native.compileEdge.envValue("CC_armv7_unknown_linux_musleabihf") == ""

  test "an explicit target that agrees is accepted, one that differs is refused":
    withTargetEnv(Triple, proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      let res = cargo_package(target = Triple)
      check argvOf(res.compileEdge).containsPair("--target", Triple)
      expect ValueError:
        discard cargo_package(target = "aarch64-unknown-linux-musl")
      try:
        discard cargo_package(target = "aarch64-unknown-linux-musl")
      except ValueError as e:
        check Triple in e.msg
        check "aarch64-unknown-linux-musl" in e.msg)

  test "an unlisted active triple carries --target but no zig environment":
    withTargetEnv("mips-unknown-linux-gnu", proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      # No `rust-std` component is catalogued for the triple either, so the
      # recipe has to bring its own sysroot; without one it is refused.
      let res = cargo_package(extraEnv = @[("RUSTC", "/own/bin/rustc")])
      check argvOf(res.compileEdge).containsPair("--target",
        "mips-unknown-linux-gnu")
      check res.compileEdge.envValue("CC_mips_unknown_linux_gnu") == ""
      check res.compileEdge.envValue("RUSTC") == "/own/bin/rustc"
      expect ValueError:
        discard cargo_package()
      try:
        discard cargo_package()
      except ValueError as e:
        check "mips-unknown-linux-gnu" in e.msg
        check Triple in e.msg)

  test "a Windows gnullvm target is refused, though its rust-std is catalogued":
    # The catalog's gnullvm rows serve the target-keyed realization; the
    # sysroot edge merges Linux targets only (a POSIX shell edge, no linker
    # arranged), so without a RUSTC of the recipe's own it is refused by name.
    const WinTriple = "x86_64-pc-windows-gnullvm"
    check hasRustStdComponent(WinTriple)
    withTargetEnv(WinTriple, proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      let res = cargo_package(extraEnv = @[("RUSTC", "/own/bin/rustc")])
      check res.compileEdge.envValue("RUSTC") == "/own/bin/rustc"
      try:
        discard cargo_package()
        check false
      except ValueError as e:
        check WinTriple in e.msg
        check "Linux targets only" in e.msg
      for act in registeredBuildActions():
        check not act.id.startsWith("rust-sysroot-"))

suite "rust-std: the catalog arm and the target sysroot":

  test "the catalog's rust-std arms are the adapter's table, one row each":
    # One table: the stdlib edge reads `RustStdComponents`, the deferred
    # engine half will select the package's arms, and the two must not
    # drift. Every row has exactly one arm with its URL and digest, keyed by
    # the TARGET's cpu/os, and every arm is a row.
    var found = false
    for pkg in registeredPackages():
      if pkg.packageName != "rust-std": continue
      found = true
      check pkg.tarballProvisioning.len == RustStdComponents.len
      for c in RustStdComponents:
        var arms = 0
        for arm in pkg.tarballProvisioning:
          if arm.url == rustStdUrl(c):
            inc arms
            check arm.sha256 == c.sha256
            check arm.cpu == c.cpu
            check arm.os == c.os
        check arms == 1
    check found

  test "the component is looked up by triple and refused by name":
    check rustStdComponent(Triple).sha256 ==
      "eb6d0f4eb9e7e835a3718096234267b20912d24ca1719df3cbf58321f6c4aa72"
    check rustStdUrl(rustStdComponent(Triple)) ==
      "https://static.rust-lang.org/dist/rust-std-1.94.0-" & Triple & ".tar.gz"
    check hasRustStdComponent(Triple)
    check not hasRustStdComponent("mips-unknown-linux-gnu")
    expect ValueError:
      discard rustStdComponent("mips-unknown-linux-gnu")

  test "the merge wraps rustc with --sysroot, links the rest, and proves the target libdir":
    let s = rustSysrootMergeScript("1.94.0", Triple, "/x/rust-std", "/x/sysroot")
    # The rustc of the component's version, found by walking PATH; never
    # `command -v rustc`, which is whatever happens to be first.
    check "rustc 1.94.0 " in s
    check "for d in $PATH" in s
    check "command -v rustc" notin s
    check "no rustc 1.94.0 on the edge's PATH" in s
    # A copied binary keeps its own sysroot (rustc derives it from the
    # librustc_driver it loads through an absolute RUNPATH), so the merged
    # prefix's rustc is the host rustc run with --sysroot.
    check "cp \"$HOST_RUSTC\" \"$OUT/bin/rustc\"" notin s
    check "exec %s --sysroot %s" in s
    # Both paths reach the wrapper as single-quoted words built at run time
    # (SEC-866).
    check "\"$(repro_sq \"$HOST_RUSTC\")\" \"$(repro_sq \"$OUT\")\" > \"$OUT/bin/rustc\"" in s
    check "ln -s \"$f\" \"$OUT/bin/$n\"" in s
    check "ln -s \"$f\" \"$OUT/lib/$n\"" in s
    check ("cp -a '/x/rust-std/rust-std-" & Triple & "/lib/rustlib/" & Triple &
      "' \"$OUT/lib/rustlib/\"") in s
    check ("--target " & Triple & " --print target-libdir") in s
    check "--print sysroot | grep -qx \"$OUT\"" in s

  test "the merge edge names cargo as well as rustc, so the pinned prefix is on PATH":
    let dir = getTempDir() / ("t_rust_sysroot_" & $getCurrentProcessId())
    createDir(dir)
    defer: removeDir(dir)
    resetBuildActionRegistry()
    let fetch = emitRustStdFetchAction(dir, "probe", Triple)
    let merge = emitRustTargetSysrootAction(dir, "probe", Triple, fetch)
    check "rustc" in merge.toolIdentityRefs
    check "cargo" in merge.toolIdentityRefs
    check merge.inputs == @[fetch.outputs[0]]
    check merge.outputs == @[dir / ".repro/build/cross" / Triple / "rust-sysroot"]

  test "cargo_package drives the merged rustc and orders after the merge":
    withTargetEnv(Triple, proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      let res = cargo_package()
      # No provider project root under a test, so the path is relative to
      # the recipe root (`"." / x` is `x`).
      check res.compileEdge.envValue("RUSTC").endsWith(
        ".repro/build/cross/" & Triple & "/rust-sysroot/bin/rustc")
      check res.installEdge.envValue("RUSTC") ==
        res.compileEdge.envValue("RUSTC"))

  test "a recipe's own RUSTC wins and emits no sysroot":
    withTargetEnv(Triple, proc() =
      resetBuildActionRegistry()
      setCurrentOwningPackageOverride("probeSource")
      defer: clearCurrentOwningPackageOverride()
      let res = cargo_package(extraEnv = @[("RUSTC", "/own/bin/rustc")])
      check res.compileEdge.envValue("RUSTC") == "/own/bin/rustc"
      for act in registeredBuildActions():
        check not act.id.startsWith("rust-sysroot-"))

  test "a native build has no RUSTC":
    delEnv("REPRO_VARIANTS")
    resetBuildActionRegistry()
    setCurrentOwningPackageOverride("probeSource")
    defer: clearCurrentOwningPackageOverride()
    check cargo_package().compileEdge.envValue("RUSTC") == ""
