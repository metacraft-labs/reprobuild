## ``rust-std`` -- the Rust standard library for a TARGET platform.
##
## rustc compiles for a target only when that target's standard library is
## in its sysroot (``lib/rustlib/<triple>/lib``). The ``rustc`` package's
## archive (``rust-<ver>-<host>.tar.xz``) carries the host's; upstream
## ships every other target's as a separate rust-installer component,
## ``rust-std-<ver>-<triple>.tar.gz``, meant to be merged into the same
## prefix (what ``rustup target add`` does). This package is the catalog's
## arm for those components (ReproOS-Add-On-Mode A15, second deliverable).
##
## ## Why the arms are keyed by the TARGET, and what that means for ``uses:``
##
## Every other package's ``tarball`` arms are selected by the platform the
## tool RUNS on. A standard library runs nowhere: it is linked into what
## rustc produces, so its platform is the one the build compiles FOR. The
## ``cpu`` / ``os`` of each arm below are therefore the target's, and the
## arm for ``armv7-unknown-linux-musleabihf`` is selected by a build whose
## ``targetTriple`` is that triple -- never by the host the build runs on.
##
## The tool-profile realizer selects arms for the host
## (``tarballAcquisitionPlan(target = hostRealizationTarget())`` at every
## call site), so naming ``rust-std`` in a dependency block realizes nothing
## today. The component reaches a build through the stdlib's cross sysroot
## edge instead: ``adapters/rust_target_sysroot`` reads ``rustStdComponent``
## below for the active cross target, fetches the archive by this table's
## URL and digest, and merges it into a copy of the host ``rustc`` prefix
## that ``cargo_package`` points ``RUSTC`` at. Realizing the arm through the
## tool profile under a per-kind ``RealizationTarget`` (``buildDeps:`` for
## the target, ``nativeBuildDeps:`` for the host) is the deferred engine
## half of A15's first deliverable; this table is what it will select from,
## and the test beside the adapter checks that the two stay one table.
##
## ## The version must equal the host rustc's
##
## A standard library built by one rustc is not loadable by another, so the
## table carries one row per target for each release ``rustc.nim`` offers
## (``rust_toolchain_pins.RustReleases``), and the sysroot edge refuses a
## host ``rustc --version`` that differs from the component it merges.
## ``RustStdVersion`` is the default release, the one the sysroot edge
## merges: ``cargo_package`` emits that edge before any ``uses:`` range is
## resolved, so it cannot follow a recipe onto another release yet, and a
## cross build whose ``rustc`` resolves to one is refused by the merge,
## naming both versions.

import repro_project_dsl
import repro_dsl_stdlib/packages_schema
import repro_dsl_stdlib/rust_toolchain_pins
export packages_schema

type
  RustStdComponent* = object
    ## One target's component: the row the catalog arm below is written
    ## from, and what the sysroot edge reads.
    version*: string
    triple*: string   ## the Rust target triple
    cpu*: string      ## the cache's CPU family of the target
    os*: string
    sha256*: string

const
  RustStdVersion* = RustDefaultRelease.version
    ## The default release of ``rustc.nim`` (see the header).
  RustStdVersion1971 = RustRelease1971.version
  RustStdVersion1981 = RustRelease1981.version

  RustStdComponents* = [
    RustStdComponent(version: RustStdVersion,
                     triple: "armv7-unknown-linux-musleabihf",
                     cpu: "armv7", os: "linux",
                     sha256: "eb6d0f4eb9e7e835a3718096234267b20912d24ca1719df3cbf58321f6c4aa72"),
    RustStdComponent(version: RustStdVersion,
                     triple: "aarch64-unknown-linux-musl",
                     cpu: "aarch64", os: "linux",
                     sha256: "32f7881cfde924a798cb226272f908811aa097da3ff360a12dd8979a13ba4dc3"),
    RustStdComponent(version: RustStdVersion,
                     triple: "x86_64-unknown-linux-musl",
                     cpu: "x86_64", os: "linux",
                     sha256: "74a0e509ada9e9dd8e40a987abfdc677c6aa3487506bd6afaf9ede9466e3b189"),
    RustStdComponent(version: RustStdVersion,
                     triple: "x86_64-pc-windows-gnullvm",
                     cpu: "x86_64", os: "windows",
                     sha256: "881b1cd467ac69dd8b0cf3e3f099bcc5051c64f5e7841ea7a018f31fc8899a87"),
    RustStdComponent(version: RustStdVersion,
                     triple: "aarch64-pc-windows-gnullvm",
                     cpu: "aarch64", os: "windows",
                     sha256: "8afeb73b427d9039f44cddee301245a043f60220c44ba98581d3afec1f6e4406"),
    RustStdComponent(version: RustStdVersion1971,
                     triple: "armv7-unknown-linux-musleabihf",
                     cpu: "armv7", os: "linux",
                     sha256: "ba78ca65d7a90119b002dfac50c02aa8dd47d2a059b72cdec9b067b723c75bde"),
    RustStdComponent(version: RustStdVersion1971,
                     triple: "aarch64-unknown-linux-musl",
                     cpu: "aarch64", os: "linux",
                     sha256: "996597f66ec22cd0401e1f171545cd87267d2efb5519d8119b747467053f438c"),
    RustStdComponent(version: RustStdVersion1971,
                     triple: "x86_64-unknown-linux-musl",
                     cpu: "x86_64", os: "linux",
                     sha256: "d160dfc81d21fdc72534859fae249fecf6ab70640375f64fc4e77005a48c18d0"),
    RustStdComponent(version: RustStdVersion1971,
                     triple: "x86_64-pc-windows-gnullvm",
                     cpu: "x86_64", os: "windows",
                     sha256: "39629051902750ed72abcde1d19e79e3ea5f15ebcc2498385f1061128bc7920c"),
    RustStdComponent(version: RustStdVersion1971,
                     triple: "aarch64-pc-windows-gnullvm",
                     cpu: "aarch64", os: "windows",
                     sha256: "c4dc5a9242d94ea880e01a67c0dac09bc4e8c91d97e50036bc93f5cd56cfe036"),
    RustStdComponent(version: RustStdVersion1981,
                     triple: "armv7-unknown-linux-musleabihf",
                     cpu: "armv7", os: "linux",
                     sha256: "4a91d98eb5ec0583d8366eb7c0a602aae7e51be1fbe50038461e479027985a46"),
    RustStdComponent(version: RustStdVersion1981,
                     triple: "aarch64-unknown-linux-musl",
                     cpu: "aarch64", os: "linux",
                     sha256: "630ed4ccdc9877864aa3bd8689161dffd8987c7a923bf01e50c7d8affef7ae47"),
    RustStdComponent(version: RustStdVersion1981,
                     triple: "x86_64-unknown-linux-musl",
                     cpu: "x86_64", os: "linux",
                     sha256: "ac111ad77967e98d0362e49a2c19121f3f54e4e68c247b90995e665687ebede8"),
    RustStdComponent(version: RustStdVersion1981,
                     triple: "x86_64-pc-windows-gnullvm",
                     cpu: "x86_64", os: "windows",
                     sha256: "f3cee243d92270c40025e29e90e8f82f28fa1f6178de30918df98d9034068775"),
    RustStdComponent(version: RustStdVersion1981,
                     triple: "aarch64-pc-windows-gnullvm",
                     cpu: "aarch64", os: "windows",
                     sha256: "8ab835356a1ea8b47413c9f1a6e7fdfe11d9c22795b5b6e5b741500e9a897179"),
  ]
    ## The digests are upstream's ``<archive>.sha256`` files, read 2026-10-30
    ## (1.94.0), 2026-11-11 (1.97.1; equal to the ``hash`` rows of
    ## channel-rust-1.97.toml) and 2026-12-11 (1.98.1, every row; equal to
    ## the ``hash`` rows of channel-rust-1.98.toml). The 1.94.0 and 1.97.1
    ## ``*-pc-windows-gnullvm`` rows were read 2026-11-18, each equal to the
    ## ``hash`` row of its release's channel-rust-<ver>.toml. The default
    ## release's rows come first, then each other release's, oldest first.
    ## The ``.tar.gz`` archive rather than the ``.tar.xz`` one: tar execs the
    ## decompressor, and ``gzip`` is a catalog package every from-source
    ## recipe already declares, where ``xz`` is not one at all.

proc rustStdUrl*(c: RustStdComponent): string =
  "https://static.rust-lang.org/dist/rust-std-" & c.version & "-" & c.triple &
    ".tar.gz"

proc rustStdComponent*(triple: string; version = RustStdVersion):
    RustStdComponent =
  ## The component of release `version` for `triple`, or a `ValueError`
  ## naming the triple and the triples the table has.
  for c in RustStdComponents:
    if c.triple == triple and c.version == version:
      return c
  var known: seq[string] = @[]
  for c in RustStdComponents:
    if c.version == version and c.triple notin known:
      known.add(c.triple)
  var msg = "rust-std: no standard library component of Rust " & version &
    " is catalogued for the target '" & triple & "'; known: "
  for i, k in known:
    if i > 0: msg.add(", ")
    msg.add(k)
  msg.add(". Add a row to RustStdComponents (packages/rust_std.nim) and " &
    "the matching tarball arm.")
  raise newException(ValueError, msg)

proc hasRustStdComponent*(triple: string): bool =
  for c in RustStdComponents:
    if c.triple == triple:
      return true
  false

const
  RustStdDistBase = "https://static.rust-lang.org/dist/rust-std-" &
    RustStdVersion & "-"
  Armv7Sha256 = RustStdComponents[0].sha256
  Aarch64Sha256 = RustStdComponents[1].sha256
  X86_64Sha256 = RustStdComponents[2].sha256
  RustStdDistBase1971 = "https://static.rust-lang.org/dist/rust-std-" &
    RustStdVersion1971 & "-"
  WinX86_64Sha256 = RustStdComponents[3].sha256
  WinAarch64Sha256 = RustStdComponents[4].sha256
  Armv7Sha256V1971 = RustStdComponents[5].sha256
  Aarch64Sha256V1971 = RustStdComponents[6].sha256
  X86_64Sha256V1971 = RustStdComponents[7].sha256
  WinX86_64Sha256V1971 = RustStdComponents[8].sha256
  WinAarch64Sha256V1971 = RustStdComponents[9].sha256
  RustStdDistBase1981 = "https://static.rust-lang.org/dist/rust-std-" &
    RustStdVersion1981 & "-"
  Armv7Sha256V1981 = RustStdComponents[10].sha256
  Aarch64Sha256V1981 = RustStdComponents[11].sha256
  X86_64Sha256V1981 = RustStdComponents[12].sha256
  WinX86_64Sha256V1981 = RustStdComponents[13].sha256
  WinAarch64Sha256V1981 = RustStdComponents[14].sha256

package `rust-std`:
  ## Linux targets, the components the add-on appliances need, and the two
  ## Windows ``gnullvm`` targets (the ones that link with the provider's
  ## Clang rather than MSVC's link.exe). A component for another OS is a
  ## row and an arm. ``cargo_package``'s sysroot edge merges the Linux rows
  ## only and refuses a Windows target by name; the Windows rows are for
  ## the target-keyed realization described in the header.
  platforms [linux, windows], msg = "rust-std arms are catalogued for Linux and Windows (gnullvm) targets only; add an arm for another OS's target component."
  provisioning:
    # ``executablePath``: a standard library has no executable, and the
    # realizer requires a file to resolve the prefix on. It is the target's
    # own self-contained ``libc.a``, which every musl component carries and
    # the realizer accepts as data (no execute permission needed). Not the
    # archive's ``install.sh``: the realizer replays the rust-installer
    # merge itself and deletes that script, so a prefix declared on it was
    # refused as "lacks executable install.sh" (t_stdlib_catalog_tarball_
    # arms_realize).
    tarball url = RustStdDistBase & "armv7-unknown-linux-musleabihf.tar.gz",
      sha256 = Armv7Sha256,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/armv7-unknown-linux-musleabihf/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion,
      cpu = "armv7",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion &
        ":linux-armv7:sha256:" & Armv7Sha256,
      version = RustStdVersion
    tarball url = RustStdDistBase & "aarch64-unknown-linux-musl.tar.gz",
      sha256 = Aarch64Sha256,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion,
      cpu = "aarch64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion &
        ":linux-aarch64:sha256:" & Aarch64Sha256,
      version = RustStdVersion
    tarball url = RustStdDistBase & "x86_64-unknown-linux-musl.tar.gz",
      sha256 = X86_64Sha256,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion,
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion &
        ":linux-x86_64:sha256:" & X86_64Sha256,
      version = RustStdVersion
    # Windows ``gnullvm`` targets. A gnullvm component carries no
    # ``libc.a`` (it links against the mingw-w64 CRT the linker brings), so
    # the file the prefix resolves on is its self-contained ``crt2.o``,
    # data in the same sense.
    tarball url = RustStdDistBase & "x86_64-pc-windows-gnullvm.tar.gz",
      sha256 = WinX86_64Sha256,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion,
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion &
        ":windows-x86_64:sha256:" & WinX86_64Sha256,
      version = RustStdVersion
    tarball url = RustStdDistBase & "aarch64-pc-windows-gnullvm.tar.gz",
      sha256 = WinAarch64Sha256,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion,
      cpu = "aarch64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion &
        ":windows-aarch64:sha256:" & WinAarch64Sha256,
      version = RustStdVersion
    # Rust 1.97.1's components, after the default release's so an unranged
    # reference keeps selecting those.
    tarball url = RustStdDistBase1971 & "armv7-unknown-linux-musleabihf.tar.gz",
      sha256 = Armv7Sha256V1971,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/armv7-unknown-linux-musleabihf/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1971,
      cpu = "armv7",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1971 &
        ":linux-armv7:sha256:" & Armv7Sha256V1971,
      version = RustStdVersion1971
    tarball url = RustStdDistBase1971 & "aarch64-unknown-linux-musl.tar.gz",
      sha256 = Aarch64Sha256V1971,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1971,
      cpu = "aarch64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1971 &
        ":linux-aarch64:sha256:" & Aarch64Sha256V1971,
      version = RustStdVersion1971
    tarball url = RustStdDistBase1971 & "x86_64-unknown-linux-musl.tar.gz",
      sha256 = X86_64Sha256V1971,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1971,
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1971 &
        ":linux-x86_64:sha256:" & X86_64Sha256V1971,
      version = RustStdVersion1971
    tarball url = RustStdDistBase1971 & "x86_64-pc-windows-gnullvm.tar.gz",
      sha256 = WinX86_64Sha256V1971,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion1971,
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1971 &
        ":windows-x86_64:sha256:" & WinX86_64Sha256V1971,
      version = RustStdVersion1971
    tarball url = RustStdDistBase1971 & "aarch64-pc-windows-gnullvm.tar.gz",
      sha256 = WinAarch64Sha256V1971,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion1971,
      cpu = "aarch64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1971 &
        ":windows-aarch64:sha256:" & WinAarch64Sha256V1971,
      version = RustStdVersion1971
    # Rust 1.98.1's components, after 1.97.1's so a range both admit keeps
    # selecting those.
    tarball url = RustStdDistBase1981 & "armv7-unknown-linux-musleabihf.tar.gz",
      sha256 = Armv7Sha256V1981,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/armv7-unknown-linux-musleabihf/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1981,
      cpu = "armv7",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1981 &
        ":linux-armv7:sha256:" & Armv7Sha256V1981,
      version = RustStdVersion1981
    tarball url = RustStdDistBase1981 & "aarch64-unknown-linux-musl.tar.gz",
      sha256 = Aarch64Sha256V1981,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1981,
      cpu = "aarch64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1981 &
        ":linux-aarch64:sha256:" & Aarch64Sha256V1981,
      version = RustStdVersion1981
    tarball url = RustStdDistBase1981 & "x86_64-unknown-linux-musl.tar.gz",
      sha256 = X86_64Sha256V1981,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-unknown-linux-musl/lib/self-contained/libc.a",
      packageId = "rust-std@" & RustStdVersion1981,
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1981 &
        ":linux-x86_64:sha256:" & X86_64Sha256V1981,
      version = RustStdVersion1981
    tarball url = RustStdDistBase1981 & "x86_64-pc-windows-gnullvm.tar.gz",
      sha256 = WinX86_64Sha256V1981,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/x86_64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion1981,
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1981 &
        ":windows-x86_64:sha256:" & WinX86_64Sha256V1981,
      version = RustStdVersion1981
    tarball url = RustStdDistBase1981 & "aarch64-pc-windows-gnullvm.tar.gz",
      sha256 = WinAarch64Sha256V1981,
      archiveType = "tar.gz",
      stripComponents = 1,
      executablePath = "lib/rustlib/aarch64-pc-windows-gnullvm/lib/self-contained/crt2.o",
      packageId = "rust-std@" & RustStdVersion1981,
      cpu = "aarch64",
      os = "windows",
      lockIdentity = "tarball:rust-std@" & RustStdVersion1981 &
        ":windows-aarch64:sha256:" & WinAarch64Sha256V1981,
      version = RustStdVersion1981
