#!/usr/bin/env bash
# verify_release.sh — Verify that reprobuild binaries run cleanly when unzipped/untarred.
set -euo pipefail

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <path-to-archive>" >&2
  exit 64
fi

archive_path="$1"
# Get the absolute path to the archive
if [[ ! "$archive_path" =~ ^/|[a-zA-Z]:\\ ]]; then
  archive_path="$(pwd)/$archive_path"
fi

archive_name=$(basename "$archive_path")
mkdir -p "$(pwd)/build"

# The extracted tree carries read-only files and directories (copies of
# Nix-store paths keep their r-x modes), and a plain `rm -rf` cannot remove an
# entry from a directory that has no write bit. Restore owner write first. A
# tree left behind would otherwise sit in the runner's checkout, and on a
# persistent runner the next job's checkout clean fails on it with EACCES.
remove_tree() {
  [[ -e "$1" ]] || return 0
  chmod -R u+w "$1" 2>/dev/null || true
  rm -rf "$1"
}

# Trees from earlier runs that were killed before their EXIT trap ran.
for stale in "$(pwd)"/build/reprobuild-verify-??????; do
  [[ -d "$stale" ]] && remove_tree "$stale"
done

tmp_dir=$(mktemp -d "$(pwd)/build/reprobuild-verify-XXXXXX")
trap 'remove_tree "$tmp_dir"' EXIT

echo "=== Extracting $archive_name to $tmp_dir ==="
if [[ "$archive_name" == *.zip ]]; then
  # Windows-only branch (the .zip archive is the windows leg). `unzip` is NOT
  # guaranteed in the bash that runs this step: Git for Windows' bash ships a
  # GNU tar that cannot read zip, and unzip.exe is not part of every Git
  # install. Prefer unzip when present, but fall back to tools that always
  # exist on a Windows host -- PowerShell with .NET's zip reader, or the
  # System32 bsdtar (libarchive tar.exe, which unlike GNU tar DOES read zip) --
  # so a missing unzip does not fail the release AFTER an hour of build time.
  if command -v unzip > /dev/null 2>&1; then
    unzip -q "$archive_path" -d "$tmp_dir"
  elif command -v powershell > /dev/null 2>&1 && command -v cygpath > /dev/null 2>&1; then
    # ZipFile.ExtractToDirectory rather than Expand-Archive, whose per-entry
    # progress records make an archive of this size take minutes. $tmp_dir is
    # fresh, so nothing needs overwriting.
    echo "    unzip not found; extracting with PowerShell (System.IO.Compression.ZipFile)"
    powershell -NoProfile -NonInteractive -Command \
      "\$ProgressPreference = 'SilentlyContinue'; \$ErrorActionPreference = 'Stop'; Add-Type -AssemblyName System.IO.Compression.FileSystem; [System.IO.Compression.ZipFile]::ExtractToDirectory('$(cygpath -w "$archive_path")', '$(cygpath -w "$tmp_dir")')"
  elif [[ -x /c/Windows/System32/tar.exe ]]; then
    printf '%s\n' '    unzip not found; extracting with Windows bsdtar (System32\tar.exe)'
    /c/Windows/System32/tar.exe -xf "$archive_path" -C "$tmp_dir"
  else
    echo "ERROR: cannot extract $archive_name -- no unzip, no PowerShell, no bsdtar available" >&2
    exit 1
  fi
else
  tar -xzf "$archive_path" -C "$tmp_dir"
fi

# Find the unzipped directory (it should contain bin/ and lib/)
pkg_dir=$(find "$tmp_dir" -mindepth 1 -maxdepth 1 -type d | head -n 1)
if [[ -z "$pkg_dir" ]]; then
  echo "ERROR: Failed to locate extracted package directory in $tmp_dir" >&2
  exit 1
fi

repro_bin="$pkg_dir/bin/repro"
if [[ "$archive_name" == *.zip ]]; then
  repro_bin="${repro_bin}.exe"
fi

echo "=== Verifying binary execution at $repro_bin ==="
if [[ ! -f "$repro_bin" ]]; then
  echo "ERROR: repro executable not found at $repro_bin" >&2
  exit 1
fi

# ── All platforms: the sources an installed repro compiles against ───────────
#
# The first compile of any project (interface extraction, then the provider)
# imports reprobuild's own libs and a few source-only inputs. The image finds
# them under share/repro beside its bin/ (repro_interface_artifacts.
# ensureInstalledSourcePackageEnvironment). v0.2.0 shipped none of them and
# every consumer died with `cannot open file: repro_interface_artifacts`.
# This is the cheap manifest half; scripts/release/check_release_source_closure.sh
# proves the closure is complete with `nim check`.
echo "=== Checking installed-compile sources in $pkg_dir/share/repro ==="
required_sources=(
  source/libs/repro_interface_artifacts/src/repro_interface_artifacts.nim
  source/libs/repro_project_dsl/src/repro_project_dsl.nim
  # The canonical recipe import surface (`import reprobuild`).
  source/libs/reprobuild/src/reprobuild.nim
  source/libs/repro_dsl_stdlib/src/repro_dsl_stdlib/constructors.nim
  source/libs/repro_cli_support/src/repro_cli_support.nim
  source/libs/blake3/src/blake3/vendor/blake3.c
  source/libs/xxh3/src/xxh3/vendor/xxhash.c
  src/reprobuild-test-adapters/src/repro_test_adapters/test_runner.nim
  src/test-certificates-tools/src/test_certificates.nim
  # Beside src/, not in it: test_certificates/cli.nim reads its version from
  # it at compile time. v0.2.19's archive lacked it and could not compile.
  src/test-certificates-tools/test_certificates.nimble
  src/reprobuild-ct-test-runner/libs/ct_incremental_adapter/src/ct_incremental_adapter.nim
  src/io-mon/src/io_mon.nim
  src/nim-stackable-hooks/src/stackable_hooks.nim
  src/nim-shm-gset/src/shm_gset.nim
  src/nim-cli-spec/src/clispec.nim
  src/nim-entrypoints/src/entrypoints.nim
  src/nim-confutils/confutils/clispec_config.nim
  src/runquota/libs/runquota_core/src/runquota_core.nim
  # The module `repro_deploy_agent` imports, not bearssl's root file:
  # the root file is present in revisions that cannot satisfy the
  # import, so its presence does not show the archive can build.
  src/bearssl/bearssl/abi/consttypes.nim
)
missing_sources=()
for f in "${required_sources[@]}"; do
  if [[ -f "$pkg_dir/share/repro/$f" ]]; then
    echo "  ok      share/repro/$f"
  else
    echo "  MISSING share/repro/$f"
    missing_sources+=("$f")
  fi
done
if (( ${#missing_sources[@]} > 0 )); then
  echo "ERROR: $archive_name cannot build a project: missing from share/repro: ${missing_sources[*]}" >&2
  echo "       Staged by scripts/release/stage_release_sources.sh." >&2
  exit 1
fi

# ── All platforms: the data files the recipes name for run time ───────────────
#
# The manifest above and check_release_source_closure.sh prove the archive
# COMPILES a project. Neither opens a file an installed engine reads only when
# it realizes a tool: a recipe's `closureManifest` and `expressionFile`, beside
# the stdlib module that names them. v0.2.26's Windows archive passed both and
# lacked every one, and each consumer's tarball provisioning of playwright
# failed with "closure manifest not found". The list is derived from the
# archive's own recipes, not kept here.
bash "$(dirname "${BASH_SOURCE[0]}")/release/check_release_data_files.sh" "$pkg_dir"

# ── All platforms: release applications and the build lease coordinator ────
#
# Under `--tool-provisioning=tarball` and `nix` the engine will not run an
# action unleased, and it starts `runquotad` itself only when it can find one:
# on PATH, which is where an installed bin/ goes. Up to v0.2.12 no archive
# carried it, and an unpacked release could not build a from-source recipe
# ("runquota daemon unreachable and bypass is disabled"). Staged by
# scripts/release/stage_release_runquota.sh; smoke_release_dev_exec.sh proves
# a build finds it.
exe_suffix=""
[[ "$archive_name" == *.zip ]] && exe_suffix=".exe"
# These are the existing native app outputs of repro.nim's release collection,
# not every bootstrap entrypoint. The evidence-sink binary remains absent
# from that collection; this check does not decide its scope.
required_bins=(
  repro reprobuild reprobuild-helper
  repro-peer-cache-tier2 repro-peer-cache-admin repro-peer-cache-mint-cert
  repro-cmake-dyndep-fragment repro-tests-fragment repro-completion-files
  repro-cmake-trycompile-provider
  repro-standard-provider repro-install-mirror-publish repro-agent-conformance
  repro-binary-cache repro-binary-cache-crosshost repro-harvest-apt
  attestation-agent
  runquotad runquota
)
# The Windows launcher: `repro home apply` copies it into every command of a
# home-profile generation and takes it only from beside the engine's image, so
# a Windows archive without it cannot apply a profile. It is a Windows program,
# built only there (the `reprobuild.apps.repro-launcher` edge in repro.nim and
# scripts/build_apps.sh), so only a .zip carries it.
[[ "$archive_name" == *.zip ]] && required_bins+=(repro-launcher)
echo "=== Checking the release application and RunQuota inventory in $pkg_dir/bin ==="
missing_bins=()
for b in "${required_bins[@]}"; do
  if [[ -f "$pkg_dir/bin/$b$exe_suffix" ]]; then
    echo "  ok      bin/$b$exe_suffix"
  else
    echo "  MISSING bin/$b$exe_suffix"
    missing_bins+=("$b$exe_suffix")
  fi
done
if (( ${#missing_bins[@]} > 0 )); then
  echo "ERROR: $archive_name cannot build a from-source recipe: missing from bin/: ${missing_bins[*]}" >&2
  echo "       Build/package the declared release apps; stage RunQuota with" >&2
  echo "       scripts/release/stage_release_runquota.sh." >&2
  exit 1
fi

if [[ "$archive_name" != *.zip ]]; then
  echo "=== Verifying the packaged Nix helper and Python runtime ==="
  # A real short-lived Unix socket server exercises its imports and runtime
  # with no host Python on PATH. No Nix evaluation is needed for this probe.
  (
    helper_scratch="$(mktemp -d /tmp/repro-helper.XXXXXX)"
    trap 'rm -rf "$helper_scratch"' EXIT
    helper_socket="$helper_scratch/daemon.sock"
    env -u PYTHONHOME -u PYTHONPATH PATH=/usr/bin:/bin \
      "$pkg_dir/bin/reprobuild-nix-daemon" \
      --socket-path "$helper_socket" --idle-exit-ms 1
    [[ ! -e "$helper_socket" ]] || {
      echo "ERROR: Nix helper left its socket behind" >&2
      exit 1
    }
  )
fi

# ── darwin: the non-SIP tools bundle ─────────────────────────────────────────
#
# A monitored action on macOS needs a non-SIP shell. The engine's last
# fallback for it is a build-host store path that does not exist on a Mac
# without Nix, so the archive carries the bundle at
# libexec/stackable-hooks-macos-tools (Distribution-And-Packaging.md §5.1,
# scripts/release/stage_release_macos_tools.sh). Without it the first
# monitored launch fails with "SIP-safe monitored launch requires a non-SIP
# shell".
if [[ "$archive_name" == *darwin* ]]; then
  echo "=== Verifying the darwin non-SIP tools bundle ==="
  tools_sh="$pkg_dir/libexec/stackable-hooks-macos-tools/bin/sh"
  if [[ ! -x "$tools_sh" ]]; then
    echo "ERROR: $archive_name has no executable libexec/stackable-hooks-macos-tools/bin/sh" >&2
    echo "       Stage it with scripts/release/stage_release_macos_tools.sh." >&2
    exit 1
  fi
  if ! env -i PATH=/usr/bin:/bin "$tools_sh" -c 'exit 0'; then
    echo "ERROR: $archive_name's libexec/stackable-hooks-macos-tools/bin/sh does not run with PATH=/usr/bin:/bin" >&2
    exit 1
  fi
  echo "    ok  libexec/stackable-hooks-macos-tools/bin/sh"
fi

# ── Windows: archive self-containment ────────────────────────────────────────
#
# Every non-system library reprobuild uses on Windows is dlopen'd by leaf name,
# not linked through the import table (`repro.exe` statically imports only
# ADVAPI32/KERNEL32/msvcrt). Win32's LoadLibrary searches the .exe's own
# directory first and PATH last, so the ONLY thing that makes a downloaded
# archive work on a machine that has never built reprobuild is the DLLs sitting
# in `bin/` next to the executables.
#
# Two independent checks, because each catches what the other cannot:
#
#   1. Manifest — assert each required DLL is present in the archive. Catches a
#      staging step that silently no-op'd, including for the lazily-loaded
#      libraries whose absence a smoke test would not reach.
#
#   2. Scrubbed PATH — run the smoke test with PATH reduced to the Windows
#      system directories. This is the check that was missing, and its absence
#      is the whole reason a gap could ship: the build host has clingo on its
#      machine PATH (a hand-provisioned C:\clingo, added outside this repo by
#      infra/machines/server/_windows-runner-001), plus C:\nim-dlls for sqlite.
#      Running the extracted binary with that PATH inherited meant the loader
#      resolved from the HOST what the ARCHIVE never contained, so the smoke
#      test passed on exactly the archives a user would find broken.
#
# Keep these in sync with the staging blocks in scripts/build_apps.sh.
if [[ "$archive_name" == *.zip ]]; then
 if [[ "$archive_name" == *-windows-aarch64.zip ]]; then
  # windows-aarch64 (reprobuild-pm Distribution-And-Packaging.md §7.1): clingo
  # is built with llvm-mingw -static, so no MSVC runtime joins the closure,
  # and OpenSSL's DLLs carry the arm64 suffix.
  required_dlls=(
    clingo.dll             # repro_solver ASP bindings — dlopen'd at MODULE INIT
    libcrypto-3-arm64.dll  # OpenSSL, --define:ssl entry points
    libssl-3-arm64.dll
    libzstd.dll            # repro cache substitute, zstd frame decompression
    sqlite3_64.dll         # repro_local_store
    sqlite3.dll
  )
 else
  required_dlls=(
    clingo.dll             # repro_solver ASP bindings — dlopen'd at MODULE INIT
    vcruntime140.dll       # clingo.dll is MSVC-built; needs the VC++ redist
    vcruntime140_1.dll     #   (VCRUNTIME140_1.dll is the one minimal images lack)
    msvcp140.dll
    libcrypto-3-x64.dll    # OpenSSL, --define:ssl entry points
    libssl-3-x64.dll
    libzstd.dll            # repro cache substitute, zstd frame decompression
    sqlite3_64.dll         # repro_local_store
    sqlite3.dll
  )
 fi

  echo "=== Checking required runtime DLLs in $pkg_dir/bin ==="
  missing_dlls=()
  for dll in "${required_dlls[@]}"; do
    if [[ -f "$pkg_dir/bin/$dll" ]]; then
      echo "  ok      $dll"
    else
      echo "  MISSING $dll"
      missing_dlls+=("$dll")
    fi
  done
  if (( ${#missing_dlls[@]} > 0 )); then
    echo "ERROR: $archive_name is not self-contained; missing from bin/: ${missing_dlls[*]}" >&2
    echo "       These are dlopen'd by leaf name, so a user unpacking this archive on a" >&2
    echo "       clean machine gets 'could not load: <dll>'. Check the staging steps in" >&2
    echo "       scripts/build_apps.sh (clingo staging requires env.ps1 to have run)." >&2
    exit 1
  fi

  # Reduce PATH to the system directories only. cygpath is present in Git Bash
  # and MSYS2; the literal fallback covers a stripped-down bash.
  if command -v cygpath > /dev/null 2>&1; then
    win_root=$(cygpath -u "${SYSTEMROOT:-C:\\Windows}")
  else
    win_root="/c/Windows"
  fi
  hermetic_path="${win_root}/System32:${win_root}:${win_root}/System32/Wbem"
  echo "=== Running smoke test with PATH scrubbed to '${hermetic_path}' ==="
  run_repro() { PATH="$hermetic_path" "$@"; }

  # The closure audit, over the archive as it ships (both Windows legs). The
  # manifest above names the DLLs reprobuild loads by name; this walks the
  # import and delay-load import tables of every PE image in the archive --
  # bin/, lib/ and any other directory -- and requires each to be of the
  # archive's machine, and each DLL it names to be in bin/ or part of Windows
  # (windows/release-os-dlls.txt). windows/stage-release-dlls.ps1 audits
  # build\bin on the arm64 leg before packaging; this checks the bytes a user
  # downloads. Windows PowerShell is named by its absolute path because PATH
  # is the scrubbed one, so nothing on the build host's PATH can satisfy it.
  case "$archive_name" in
    *-windows-aarch64.zip) audit_arch=arm64 ;;
    *-windows-x86_64.zip) audit_arch=x64 ;;
    *)
      echo "ERROR: $archive_name names no Windows architecture the closure audit knows (aarch64, x86_64)" >&2
      exit 1
      ;;
  esac
  if ! command -v cygpath > /dev/null 2>&1; then
    echo "ERROR: the Windows closure audit needs cygpath (Git Bash or MSYS2) to hand Windows paths to PowerShell" >&2
    exit 1
  fi
  audit_ps1=$(cygpath -w "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/windows/audit-release-dll-closure.ps1")
  audit_root=$(cygpath -w "$pkg_dir")
  windows_powershell="${win_root}/System32/WindowsPowerShell/v1.0/powershell.exe"
  echo "=== Auditing the DLL closure of every image in $pkg_dir ($audit_arch) with PATH scrubbed to '${hermetic_path}' ==="
  if ! PATH="$hermetic_path" "$windows_powershell" -NoLogo -NoProfile -NonInteractive \
      -ExecutionPolicy Bypass -File "$audit_ps1" -ArchiveRoot "$audit_root" -Arch "$audit_arch"; then
    echo "ERROR: $archive_name failed the DLL closure audit (see the violations above)" >&2
    exit 1
  fi
else
  run_repro() { "$@"; }
fi

# Check version and help
run_repro "$repro_bin" --version
run_repro "$repro_bin" --help > /dev/null

# Check capabilities
capabilities=$(run_repro "$repro_bin" capabilities 2>&1)
echo "Capabilities: $capabilities"

# The RunQuota images must start from the archive alone too (on Windows, under
# the scrubbed PATH above).
for b in runquotad runquota; do
  run_repro "$pkg_dir/bin/$b$exe_suffix" --version
done

# On Linux, run docker tests across multiple distros.
#
# This sweep is the glibc-compatibility gate: it is the only check that the
# Linux tarball runs anywhere other than the machine that produced it. It is
# also EXTRA coverage on top of the native smoke test above, so a host without
# a usable Docker must not fail the release outright -- that is what happened
# on every release since v0.1.0, where the `eph-linux-x64` runner class has no
# Docker (the fleet's nested-Docker capability lives on `eph-linux-x64-nested`)
# and this loop aborted the job with `docker: command not found` (exit 127),
# taking the Upload step with it. The Linux tarball was built and packaged
# fine; it just never got published.
#
# So: skip when Docker is unusable, but skip LOUDLY, and let a caller that
# knows Docker should be present turn the skip back into a failure with
# REPRO_VERIFY_REQUIRE_DOCKER=1 -- otherwise "no Docker" would silently become
# the permanent normal and the sweep would quietly stop protecting anything.
if [[ "$(uname -s)" == Linux* ]]; then
  docker_status=""
  if ! command -v docker > /dev/null 2>&1; then
    docker_status="docker is not on PATH"
  elif ! docker info > /dev/null 2>&1; then
    docker_status="docker is installed but its daemon is not reachable"
  fi

  if [[ -n "$docker_status" ]]; then
    if [[ "${REPRO_VERIFY_REQUIRE_DOCKER:-0}" == "1" ]]; then
      echo "ERROR: $docker_status, and REPRO_VERIFY_REQUIRE_DOCKER=1." >&2
      echo "       The multi-distro glibc sweep cannot run. Either use a runner" >&2
      echo "       class with nested Docker (eph-linux-x64-nested) or clear the" >&2
      echo "       flag to accept reduced coverage." >&2
      exit 1
    fi
    echo "=== SKIPPING multi-distro Docker sweep: $docker_status ==="
    echo "    Reduced coverage: the archive was smoke-tested only on this host's"
    echo "    glibc, not against ubuntu/debian/fedora/almalinux. Set"
    echo "    REPRO_VERIFY_REQUIRE_DOCKER=1 to make this a hard failure."
  else
    distros=(
      "ubuntu:24.04"
      "ubuntu:22.04"
      "debian:12"
      "debian:11"
      "fedora:40"
      "almalinux:9"
    )

    for distro in "${distros[@]}"; do
      echo "=== Running smoke test on Docker distro: $distro ==="
      # Mount the worktree-specific package directory read-only
      docker run --rm \
        -v "${pkg_dir}:/reprobuild:ro" \
        "$distro" \
        sh -c '/reprobuild/bin/repro --version && /reprobuild/bin/runquotad --version'
    done
    echo "=== All Linux distros passed! ==="
  fi
fi

echo "=== Smoke test PASSED successfully for $archive_name ==="
