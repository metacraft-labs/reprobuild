import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin
import repro_dsl_stdlib/linux_toolchain_pin

## PROVISIONING ONLY -- there is no `executable bash:` / `cli:` block here,
## so `bash` names no build edge and carries no dependency or non-determinism
## policy. This matters when a `bash <script>` edge turns out to be
## uncacheable and the instinct is to write `nonDeterminism entropyBlessed`
## in this file: such a declaration would have nowhere to attach and would
## reach no edge. The tool identity of a `bash <script>` edge is `sh`, via
## `sh.nim`'s `shell()`, and the argument for leaving it UNBLESSED -- with
## the io-mon measurement it rests on -- is written out there and guarded by
## `tests/t_shell_entropy_is_not_blessed.nim`.

package bash:
  provisioning:
    nixPackage "nixpkgs#bash", executablePath = "bin/bash",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # linux x86_64: GNU bash 5.2.37 built with the pinned Bootlin gcc
    # against bash's bundled readline and termcap, so its only `DT_NEEDED`
    # is `libc.so.6` (a metacraft-labs/reprobuild-packages release asset;
    # its release notes give the build). It MUST be dynamically linked: the
    # monitor enters a program through its loader (`LD_PRELOAD`), so a
    # static bash -- the musl robxu9/bash-static build this arm used to
    # be -- is an `uninjectable image`, and every `bash -c` edge that ran it
    # was a monitor loss that published nothing and disabled the action
    # cache for the rest of its build. Like rust-lang's toolchain it ships no
    # C library, so it is relocated onto the loader and glibc of the
    # catalog's Linux C toolchain, the realized `gcc` prefix
    # (`linux_toolchain_pin`), and reads no C library outside the store root.
    # An archive rather than the from-source recipe: a from-source
    # realization is `local-only`, while an archive arm is substitutable from
    # the shared binary cache. `t_store_root_bash_edge_is_observed_and_cached`
    # guards it.
    tarball url = "https://github.com/metacraft-labs/reprobuild-packages/releases/download/bash-5.2.37-linux-x86_64/bash-5.2.37-linux-x86_64.tar.xz",
      sha256 = "bc2559355997dc0db3150c0d93b74c237ec504cd01a0ae481eef744450b14456",
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = "bin/bash",
      elfRuntimePackage = LinuxToolchainRuntimePackage,
      elfInterpreter = LinuxToolchainLoader,
      elfRunpath = LinuxToolchainRuntimeDir,
      elfPatchDir = "bin",
      version = "5.2.37",
      packageId = "bash@5.2.37",
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:bash@5.2.37:linux-x86_64:sha256:bc2559355997dc0db3150c0d93b74c237ec504cd01a0ae481eef744450b14456"
    # Windows: there is no standalone `bash` Scoop package; bash is the
    # MSYS shell Git for Windows ships at `usr/bin/bash.exe`, through
    # Scoop's `main/git` or the pinned PortableGit archive. NOT
    # `bin/bash.exe`, Git's launcher, which puts `$HOME/bin` on PATH; see
    # `sh.nim`, which has the same two arms for the same reason.
    scoopApp(bucket = "main", app = "git",
      preferredVersion = ">=2", executablePath = "usr/bin/bash.exe",
      requiresExecutionProfileChecksum = false)
    # Direct-download: same PortableGit archive as `git.nim`. `version` is
    # bash's, not Git's: `usr/bin/bash.exe --version` in this archive
    # reports 5.3.9 (`etc/package-versions.txt`: bash 5.3.009-1).
    tarball url = "https://github.com/git-for-windows/git/releases/download/v2.54.0.windows.1/PortableGit-2.54.0-64-bit.7z.exe",
      sha256 = "bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311",
      archiveType = "7z.exe",
      executablePath = "usr/bin/bash.exe",
      version = "5.3.9",
      packageId = "git@2.54.0",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:git@2.54.0:sha256:bea006a6cc69673f27b1647e84ab3a68e912fbc175ab6320c5987e012897f311"
