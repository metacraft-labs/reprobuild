## Host utilities used by image and infrastructure recipes when no sibling
## from-source recipe exists. Each tool keeps its command name while sharing
## the canonical nixpkgs package that supplies it.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin

# `gzip` is defined ONCE, in `gzip.nim` (nix + the Windows PortableGit
# channel `tar -z` needs). A second, nix-only `package gzip:` used to live
# here, and because every recipe reaches this module through `system_tools`
# while `gzip.nim` was imported only by the packaging producers, the
# nix-only copy is the one a from-source recipe saw — so any Windows
# `--tool-provisioning=tarball` build that extracts a `.tar.gz` failed tool
# resolution on `gzip`. Re-exported so importers of this module keep it.
import ./gzip
export gzip

# The PortableGit arms below declare the version of the tool they expose,
# not Git's: in that archive `usr/bin/sed.exe --version` reports GNU sed 4.9
# and every coreutils binary used here (`sha256sum`, `chmod`, `mv`, `cp`,
# `rm`, `mkdir`, `sleep`, `touch`, `printf`) reports coreutils 8.32.
#
# The same archive also serves `dirname`, `basename`, `readlink`, `head`,
# `tail`, `cat`, `ls`, `od`, `tr`, `wc`, `cut`, `uname`, `ln`, `sort` (all
# coreutils 8.32) and `grep` (GNU grep 3.0). They were added because a
# Windows recipe that `uses:` one of them failed tool resolution whenever the
# host's PATH lacked Git's `usr/bin`, and path mode then fell back to the host
# archive, of which there was none (measured: codetracer-ton-recorder's
# `repro test` on a Windows runner, "dirname requested by uses \"dirname\"
# was not found in PATH"). Path mode no longer falls back at all (operator
# decision of 2026-11-17): these arms now serve tarball and scoop mode, and a
# path-mode host must put Git's `usr/bin` on PATH or override the tool's
# provisioning. Versions were read with `--version` from this archive's own
# binaries, run under Wine on Linux.
#
# `mktemp` (coreutils 8.32), `cmp` and `diff` (GNU diffutils 3.12) came
# later, for the same failure ("mktemp requested by uses \"mktemp\" was not
# found in PATH", codetracer-cardano-recorder on a Windows runner). Their
# versions were read without running them: the archive's
# `etc/package-versions.txt` lists `coreutils 8.32-5` and `diffutils 3.12-1`,
# and each binary embeds that version beside its `GNU coreutils` /
# `GNU diffutils` package string.

# `xz` is both a CLI (many recipes run `xz` to unpack or compress) and the
# liblzma library a recipe compiles against (CPython's `_lzma`). nixpkgs
# splits it into `bin` (`bin/xz`), `out` (`liblzma.so`) and `dev` (`lzma.h`,
# `liblzma.pc`), and the arm used to realize the default outputs only, so a
# consumer under `--tool-provisioning=nix` got no `lzma.h` and an autotools
# configure dropped `_lzma` silently.
#
# `^*` realizes every output, and `resolveNixTool` threads each one's
# `include/`, `lib/` and `lib/pkgconfig` onto CPATH, LIBRARY_PATH and
# PKG_CONFIG_PATH. The identifying path stays `bin/xz`, unlike the header
# the library-only packages declare (`zlib_dev.nim`, `zstd_dev.nim`): the
# output carrying the declared path is the one whose `bin/` goes on the
# consumer's PATH, so a header there would take `xz` off PATH for every CLI
# consumer. The header is still checked, by
# `tests/integration/t_stdlib_nix_library_packages_supply_headers.nim`.
package xz:
  provisioning:
    nixPackage "nixpkgs#xz^*", executablePath = "bin/xz",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package bzip2:
  provisioning:
    nixPackage "nixpkgs#bzip2", executablePath = "bin/bzip2",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package b3sum:
  provisioning:
    nixPackage "nixpkgs#b3sum", executablePath = "bin/b3sum",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package sed:
  provisioning:
    nixPackage "nixpkgs#gnused", executablePath = "bin/sed",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/sed.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/sed.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/sed.exe",
      version = "4.9",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package grep:
  provisioning:
    nixPackage "nixpkgs#gnugrep", executablePath = "bin/grep",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/grep.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/grep.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/grep.exe",
      version = "3.0",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package ssh:
  provisioning:
    nixPackage "nixpkgs#openssh", executablePath = "bin/ssh",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `ssh-keygen`:
  provisioning:
    nixPackage "nixpkgs#openssh", executablePath = "bin/ssh-keygen",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `qemu-img`:
  provisioning:
    nixPackage "nixpkgs#qemu", executablePath = "bin/qemu-img",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `qemu-nbd`:
  provisioning:
    nixPackage "nixpkgs#qemu", executablePath = "bin/qemu-nbd",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `partprobe`:
  provisioning:
    nixPackage "nixpkgs#parted", executablePath = "bin/partprobe",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `sgdisk`:
  provisioning:
    nixPackage "nixpkgs#gptfdisk", executablePath = "bin/sgdisk",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `mkfs.ext4`:
  provisioning:
    nixPackage "nixpkgs#e2fsprogs", executablePath = "bin/mkfs.ext4",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `mkfs.vfat`:
  provisioning:
    nixPackage "nixpkgs#dosfstools", executablePath = "bin/mkfs.vfat",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `grub-install`:
  provisioning:
    nixPackage "nixpkgs#grub2_efi", executablePath = "bin/grub-install",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `grub-mkconfig`:
  provisioning:
    nixPackage "nixpkgs#grub2_efi", executablePath = "bin/grub-mkconfig",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `modprobe`:
  provisioning:
    nixPackage "nixpkgs#kmod", executablePath = "bin/modprobe",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `rmmod`:
  provisioning:
    nixPackage "nixpkgs#kmod", executablePath = "bin/rmmod",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `lsmod`:
  provisioning:
    nixPackage "nixpkgs#kmod", executablePath = "bin/lsmod",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `mount`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "bin/mount",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `umount`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "bin/umount",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `mountpoint`:
  provisioning:
    nixPackage "nixpkgs#util-linux", executablePath = "bin/mountpoint",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `awk`:
  provisioning:
    nixPackage "nixpkgs#gawk", executablePath = "bin/awk",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `cmp`:
  provisioning:
    nixPackage "nixpkgs#diffutils", executablePath = "bin/cmp",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/cmp.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/cmp.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/cmp.exe",
      version = "3.12",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `diff`:
  provisioning:
    nixPackage "nixpkgs#diffutils", executablePath = "bin/diff",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/diff.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/diff.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/diff.exe",
      version = "3.12",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `getent`:
  ## systemd's meson setup runs `getent passwd 65534` to warn about a
  ## mismatched nobody user, and fails when the program is absent.
  provisioning:
    nixPackage "nixpkgs#getent", executablePath = "bin/getent",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `head`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/head",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/head.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/head.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/head.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package od:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/od",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/od.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/od.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/od.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package tr:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/tr",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/tr.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/tr.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/tr.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package wc:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/wc",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/wc.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/wc.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/wc.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package cut:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/cut",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/cut.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/cut.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/cut.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package uname:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/uname",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/uname.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/uname.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/uname.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package readlink:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/readlink",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/readlink.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/readlink.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/readlink.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package mktemp:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/mktemp",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/mktemp.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/mktemp.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/mktemp.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `ln`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/ln",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/ln.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/ln.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/ln.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `sort`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/sort",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/sort.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/sort.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/sort.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `sha256sum`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/sha256sum",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/sha256sum.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/sha256sum.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/sha256sum.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `dirname`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/dirname",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/dirname.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/dirname.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/dirname.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `basename`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/basename",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/basename.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/basename.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/basename.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `chmod`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/chmod",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/chmod.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/chmod.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/chmod.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `mv`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/mv",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/mv.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/mv.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/mv.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `cp`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/cp",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/cp.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/cp.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/cp.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `rm`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/rm",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/rm.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/rm.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/rm.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `find`:
  provisioning:
    nixPackage "nixpkgs#findutils", executablePath = "bin/find",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package patchelf:
  provisioning:
    nixPackage "nixpkgs#patchelf", executablePath = "bin/patchelf",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package readelf:
  provisioning:
    nixPackage "nixpkgs#binutils", executablePath = "bin/readelf",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `mkdir`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/mkdir",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/mkdir.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/mkdir.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/mkdir.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `ls`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/ls",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/ls.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/ls.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/ls.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `cat`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/cat",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/cat.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/cat.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/cat.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `sleep`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/sleep",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Match the other coreutils views of the pinned Git-for-Windows archive.
    # Shell startup may find sleep while the native tool resolver cannot.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/sleep.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/sleep.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `sync`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/sync",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `touch`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/touch",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/touch.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/touch.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/touch.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `tee`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/tee",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/tee.exe`. Same two
    # channels as `mkdir` and `sleep` -- Scoop's `main/git` and the pinned
    # PortableGit archive. Without these arms a `uses: "tee"` recipe (a
    # Justfile piping to `tee test-logs/x.log`) was realized by no mode and
    # silently fell back to whatever `tee` the ambient PATH carried.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/tee.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/tee.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `env`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/env",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # `env`, `timeout` and `date` were declared by no package, so a recipe
    # that `uses:` them (reprobuild's own POSIX release-smoke edges do) was
    # refused in nix mode ("does not declare provisioning: nixPackage
    # metadata") and realized by no other mode either. Windows: the same two
    # channels as `tee`; the pinned archive carries `usr/bin/env.exe`,
    # `timeout.exe` and `date.exe`, each embedding GNU coreutils 8.32 (read
    # from the archive's bytes, as `etc/package-versions.txt` lists
    # `coreutils 8.32-5`).
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/env.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/env.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `timeout`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/timeout",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: as `env` above.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/timeout.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/timeout.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `date`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/date",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: as `env` above.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/date.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/date.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `true`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/true",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/true.exe`, the same two
    # channels as `tee`. Without the package a recipe declaring `uses: "true"`
    # (runquota launches the do-nothing command in several tests, and NixOS
    # has no /bin/true to fall back on) was refused by tool resolution in nix
    # mode, with a message that blames an unreachable catalog.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/true.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/true.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `du`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/du",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `df`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/df",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `tail`:
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/tail",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/tail.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/tail.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/tail.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

package `printf`:
  ## `printf(1)`, used by from-source shell actions to write stamps and
  ## launchers. A shell builtin too, but an action that names it as a
  ## tool identity needs a package that resolves in every provisioning
  ## mode, not only `path`.
  provisioning:
    nixPackage "nixpkgs#coreutils", executablePath = "bin/printf",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows: Git for Windows ships this at `usr/bin/printf.exe`. Same
    # two channels as `sh` -- Scoop's `main/git` and the pinned
    # PortableGit archive (one download, deduped by the store; only the
    # `executablePath` view differs). Precedent: sh.nim, tar.nim, gzip.nim.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/printf.exe",
      requiresExecutionProfileChecksum = false)
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/printf.exe",
      version = "8.32",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"

# util-linux's namespace and file-lock commands. A test that creates user,
# mount or pid namespaces (`unshare`, `nsenter`, `setpriv`), or locks a file
# from a shell (`flock`), runs under `repro test` with only the tools its
# recipe declares on PATH, and no package declared these four, so a recipe
# could not declare them ("does not declare provisioning: nixPackage
# metadata"). They are Linux tools: nixpkgs builds them only for Linux, and
# there is no macOS or Windows realization to declare, so a recipe declares
# them under `when defined(linux)`. The selector names the `bin` output, the
# one of util-linux's outputs that holds the commands (at the canonical pin,
# util-linux 2.41.2). `newuidmap` / `newgidmap` are deliberately absent: they
# work only as the host's set-user-id binaries, which no store path can be.
package `unshare`:
  provisioning:
    nixPackage "nixpkgs#util-linux.bin", executablePath = "bin/unshare",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `nsenter`:
  provisioning:
    nixPackage "nixpkgs#util-linux.bin", executablePath = "bin/nsenter",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `setpriv`:
  provisioning:
    nixPackage "nixpkgs#util-linux.bin", executablePath = "bin/setpriv",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash

package `flock`:
  provisioning:
    nixPackage "nixpkgs#util-linux.bin", executablePath = "bin/flock",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
