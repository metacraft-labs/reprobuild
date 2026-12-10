#!/usr/bin/env bash
set -euo pipefail

# Disable active dynamic injection hooks (DYLD_INSERT_LIBRARIES / LD_PRELOAD) during the build process.
# This prevents tools (like mv, cp, ld) from failing to load active shims that are currently being rebuilt.
unset DYLD_INSERT_LIBRARIES
unset LD_PRELOAD

mkdir -p build/bin build/lib build/nimcache

# shellcheck source=scripts/source_paths.sh
source scripts/source_paths.sh

# The loader invariant the monitor shim has to satisfy before it may become the
# library every monitored child is injected with. See the shim section below.
# shellcheck source=scripts/lib/preloaded_shim_loader.sh
source scripts/lib/preloaded_shim_loader.sh

# ---------------------------------------------------------------------------
# Artifact accounting: this script must never end a run that produced nothing
# while leaving the previous run's binaries behind to answer for it.
#
# ``set -e`` above stops the script when a ``nim c`` fails, and that is
# necessary, but on its own it is not enough — twice over:
#
#   * The exit status is easy to lose on the way to the caller. Every wrapper
#     that pipes this script into ``tee`` (the ``build`` and ``bootstrap``
#     recipes in the Justfile) or that a human or an agent types with
#     ``| tail`` reports the status of the LAST stage of the pipeline. ``just``
#     sets ``pipefail`` so its own recipes are safe; an interactive shell and
#     most ad-hoc tooling do not, and there the build's status is simply
#     discarded and replaced with ``tail``'s zero.
#
#   * Stopping part way through the entrypoint loop leaves every binary that
#     had not been reached yet on disk at its PREVIOUS contents. So
#     ``build/bin/repro`` still exists, is still executable, and still runs —
#     it just does not contain the change under test. A caller that answers
#     "did the build succeed?" by looking for the file gets yes. That is worse
#     than producing nothing: it is how a fix gets reported as verified when it
#     was never compiled.
#
# The script therefore does not rely on its exit status alone to carry the
# news. It also makes the FILESYSTEM tell the truth:
#
#   1. Every artifact this script claims to produce is verified immediately
#      after the step that produces it: present, a regular file, non-empty,
#      and not older than the moment this run started. ``nim c`` relinks its
#      ``--out`` target on every invocation, so "not older than this run" is a
#      true statement about a build that did the work — and an artifact left
#      over from a previous run fails it.
#   2. An entrypoint that fails to compile or link — or whose output fails
#      the check in point 1 — has its previous binary SET ASIDE under the same
#      name plus ``.stale`` (``build/bin/repro`` -> ``build/bin/repro.stale``).
#      The canonical name is gone, so "does the file exist?" stops answering
#      yes for a binary nobody built. The old build is NOT deleted, because
#      the failure is often not the tree's: a sibling checkout that is a few
#      commits stale breaks the compile with nothing in this repo changed, and
#      that must not cost the developer the tool that worked a minute earlier.
#      It stays runnable, explicitly, under the ``.stale`` name. Only a build
#      from before this run is set aside; a file the failing step wrote itself
#      is removed. A newer set-aside replaces an older one, and a successful
#      build removes it, so a green run leaves no ``.stale`` for
#      ``cp build/bin/*`` packaging to ship. The DSL runtime library follows
#      the same rule.
#   3. The loop runs to the end and reports every failure together, instead of
#      hiding failures 2..N behind the first one.
#   4. The last line of output is an explicit verdict, so a log read through a
#      pipe that ate the exit status still says which way the build went.
# ---------------------------------------------------------------------------
build_run_marker="build/.build_apps_started"
: > "${build_run_marker}"

build_failures=()

build_apps_verdict() {
  local status=$?
  if [ "${status}" -ne 0 ]; then
    echo "build_apps: FAILED (exit ${status}) — no usable build was produced." >&2
  fi
  return "${status}"
}
trap build_apps_verdict EXIT

record_failure() {
  build_failures+=("$1")
  echo "build_apps: FAILED: $1" >&2
}

# Report everything collected so far and stop. Called at each phase boundary so
# a failure cannot be walked past by a later step that happens to succeed.
abort_if_failed() {
  if [ "${#build_failures[@]}" -eq 0 ]; then
    return 0
  fi
  echo "" >&2
  echo "build_apps: ${#build_failures[@]} build step(s) failed:" >&2
  local failure
  for failure in "${build_failures[@]}"; do
    echo "  - ${failure}" >&2
  done
  exit 1
}

# Verify an artifact the step just before it claimed to produce.
#
# Staleness is judged with ``-ot`` (strictly older) rather than ``-nt``
# (strictly newer) deliberately: a filesystem that keeps whole-second
# timestamps — HFS+, and several network filesystems — can stamp a fast step
# with the same tick as the marker, and demanding strictly-newer would turn
# that into a false failure. Strictly-older cannot produce one, and an artifact
# carried over from a previous run is strictly older by construction.
verify_fresh_artifact() {
  local path="$1"
  local label="$2"
  if [ ! -f "${path}" ]; then
    record_failure "${label}: ${path} was not produced (the build step reported success without writing it)"
    return 1
  fi
  if [ ! -s "${path}" ]; then
    record_failure "${label}: ${path} is empty"
    return 1
  fi
  if [ "${path}" -ot "${build_run_marker}" ]; then
    record_failure "${label}: ${path} predates this run — it is a stale artifact from an earlier build, not the one just requested"
    return 1
  fi
  return 0
}

# On Windows, Nim appends ``.exe`` to an extension-less ``--out``; everywhere
# else the name is used verbatim. Accept either rather than guessing, so this
# check cannot become a false failure on a platform it is not exercised on.
resolve_built_binary() {
  local name="$1"
  if [ -f "build/bin/${name}" ]; then
    printf '%s\n' "build/bin/${name}"
    return 0
  fi
  if [ -f "build/bin/${name}.exe" ]; then
    printf '%s\n' "build/bin/${name}.exe"
    return 0
  fi
  return 1
}

# Move each given artifact that exists off its canonical name to
# ``<path>.stale`` (point 2 of the rationale above), replacing an older
# ``.stale``. A path with nothing at it leaves any existing ``.stale`` alone:
# that one is still the most recent build there was. Prints a phrase saying
# where the previous build went, for the caller's failure message.
#
# Only a PREVIOUS build is set aside. A file strictly newer than the run
# marker was written by the step that just failed — a link cut short by a full
# disk, or the empty output verify_fresh_artifact refused — and moving it would
# replace the last good ``.stale`` with a broken one. Such a file is deleted
# instead. ``-nt`` (strictly newer) errs toward keeping: on a filesystem with
# whole-second timestamps a previous build stamped in the marker's tick is
# still treated as a previous build.
#
# If the rename itself fails the artifact is deleted instead, and the phrase
# says so: losing the old build is the lesser harm next to leaving it at the
# canonical name, where it would answer for a build that did not happen.
set_aside_previous_build() {
  local path
  local kept=()
  local discarded=()
  local removed=()
  local stuck=()
  local earlier=()
  for path in "$@"; do
    if [ -e "${path}" ] || [ -L "${path}" ]; then
      if [ "${path}" -nt "${build_run_marker}" ]; then
        rm -f "${path}" || true
        if [ -e "${path}" ] || [ -L "${path}" ]; then
          stuck+=("${path}")
        else
          discarded+=("${path}")
        fi
        if [ -e "${path}.stale" ]; then
          earlier+=("${path}.stale")
        fi
      elif mv -f "${path}" "${path}.stale"; then
        kept+=("${path}.stale")
      else
        rm -f "${path}" || true
        if [ -e "${path}" ] || [ -L "${path}" ]; then
          stuck+=("${path}")
        else
          removed+=("${path}")
        fi
      fi
    elif [ -e "${path}.stale" ]; then
      earlier+=("${path}.stale")
    fi
  done
  local notes=()
  if [ "${#kept[@]}" -gt 0 ]; then
    notes+=("kept the previous build as ${kept[*]}")
  fi
  if [ "${#discarded[@]}" -gt 0 ]; then
    notes+=("removed ${discarded[*]}, which the failed step itself wrote")
  fi
  if [ "${#removed[@]}" -gt 0 ]; then
    notes+=("could not set the previous build aside, so removed ${removed[*]}")
  fi
  if [ "${#stuck[@]}" -gt 0 ]; then
    notes+=("could neither set aside nor remove ${stuck[*]}; it is NOT this run's build")
  fi
  if [ "${#kept[@]}" -eq 0 ] && [ "${#removed[@]}" -eq 0 ] &&
     [ "${#stuck[@]}" -eq 0 ]; then
    if [ "${#earlier[@]}" -gt 0 ]; then
      notes+=("no previous build was present (an earlier one is still kept as ${earlier[*]})")
    else
      notes+=("no previous build was present")
    fi
  fi
  local note separator=""
  for note in "${notes[@]}"; do
    printf '%s%s' "${separator}" "${note}"
    separator="; "
  done
}

# The counterpart for a step that succeeded: its ``.stale`` copies describe a
# build that has now been superseded, and leaving them would let a packaging
# glob over build/bin ship one.
clear_set_aside_build() {
  local path
  for path in "$@"; do
    rm -f "${path}.stale"
  done
}

# Peer-Cache-BearSSL: resolve nim-bearssl the same way every other sibling
# source is resolved — explicit env value, then a local checkout, then the dev
# shell's pinned input — and fail loudly when none of them carries the module
# tree the build imports.
#
# This replaced a scan of /nix/store for anything matching `*nim-bearssl-*`.
# That scan took the FIRST match and accepted it on the strength of a root file
# every revision has, so on a host where some unrelated derivation had left an
# older nim-bearssl behind it silently selected that one and the build failed
# on a missing module, three layers down from the wrong path that caused it.
bearssl_src="$(resolve_bearssl_src)"
export BEARSSL_SRC="${bearssl_src}"

# The C-compile width of every `nim c` below. scripts/lib/build_width.sh
# resolves it (REPRO_BUILD_JOBS, then a RunQuota grant, then NIX_BUILD_CORES
# in a real Nix build only, then a conservative default) and says why; it is
# printed here so the log shows the width the build ran at. NIX_BUILD_CORES
# is not read inside `nix develop`: there it is the shell's, derived from the
# Nix `cores` setting (the CPU count when that is 0), and it replaced the
# value the caller exported. Only a real Nix build may still ask for Nim's
# automatic width (one C compiler per core) by passing 0.
# shellcheck source=scripts/lib/build_width.sh
source scripts/lib/build_width.sh
# No arguments: the default measures this host. (Not the script's "$@".)
# shellcheck disable=SC2119
build_width_resolved="$(repro_build_width)"
build_width="${build_width_resolved%% *}"
echo "build_apps: C-compile width --parallelBuild:${build_width} (from ${build_width_resolved#* }; set REPRO_BUILD_JOBS to change it)"
nim_mode_flags=(--parallelBuild:"${build_width}")

# The source revision the images are built from, embedded as
# `ReprobuildSourceRevision` (libs/repro_core/src/repro_core.nim) so a binary
# can say which commit it is -- the version string alone does not identify a
# build. scripts/source_revision.sh is the one derivation, shared with the
# `reprobuild.apps.reprobuild` edge in repro.nim: an explicit
# $REPROBUILD_SOURCE_REVISION wins (the Nix package sets it from the flake,
# whose sandbox has no .git); otherwise git is asked about THIS tree, `-dirty`
# when tracked files differ from HEAD. When neither answers, the define is
# omitted and the binary reports the revision unknown. A revision the script
# refuses (characters outside [A-Za-z0-9._+-]) stops the build here.
source_revision="$(bash scripts/source_revision.sh --tree .)"
if [ -n "${source_revision}" ]; then
  nim_mode_flags+=("-d:ReprobuildSourceRevision=${source_revision}")
fi

# MS-2 falsifying-mutation harnesses (`when defined(reproMutations)` in the
# libraries) are compiled in only on request: a gate's red run builds with
# REPROBUILD_MUTATIONS=1 and arms one mutation through its own variable; a
# build without it carries none of them.
if [ -n "${REPROBUILD_MUTATIONS:-}" ]; then
  nim_mode_flags+=("-d:reproMutations")
fi

# One add-on-mode falsifying mutation (libs/repro_addon/src/repro_addon/
# mutations.nim and repro_deploy_agent/agent_mutations.nim), compiled in only
# when a gate's red run asks for it. The engine's own agent mutations (the
# add-on host path of `repro deploy-agent`) need a mutated ENGINE, which a
# gate builds as the Nix package with this variable set
# (`overrideAttrs (_: { REPRO_ADDON_MUTATION = "<name>"; })`); an unknown
# name fails the compile.
if [ -n "${REPRO_ADDON_MUTATION:-}" ]; then
  nim_mode_flags+=("-d:reproAddonMutation=${REPRO_ADDON_MUTATION}")
fi

# The add-on's test seams (libs/repro_addon/src/repro_addon/seams.nim), for
# a gate that must hold the engine at a seam (the conversion gate's restore):
# built as the Nix package with this variable set
# (`overrideAttrs (_: { REPRO_ADDON_TEST_SEAMS = "1"; })`). Never set in a
# product build, which therefore carries no seam.
if [ -n "${REPRO_ADDON_TEST_SEAMS:-}" ]; then
  nim_mode_flags+=("-d:reproAddonTestSeams")
fi

case "${REPROBUILD_BUILD_MODE:-debug}" in
  debug)
    ;;
  release)
    nim_mode_flags+=("-d:release")
    ;;
  *)
    echo "unsupported REPROBUILD_BUILD_MODE=${REPROBUILD_BUILD_MODE}; expected debug or release" >&2
    exit 2
    ;;
esac

# Incremental-Test-Runner M7: the interpose monitor shim
# (``librepro_monitor_shim.{dylib,so,dll}``) is now produced by the shared
# ``io-mon`` sibling rather than reprobuild's deleted ``repro_monitor_shim``
# library. io-mon's ``scripts/build_shim.sh`` is the byte-identical relocation
# of the shim build above — same shared-library name, same exported interpose
# ABI (the ``repro_*`` / ``ct_linux_*`` symbols + the macOS
# ``__DATA,__interpose`` section), same per-platform flags (macOS arm64/arm64e
# fat build, Linux PRELOAD, Windows IAT DLL) — so the runtime contract every
# consumer locates via ``findShimLibrary`` is unchanged. We point its output
# at reprobuild's ``build/lib`` (``IO_MON_SHIM_OUT_DIR``) so the library lands
# exactly where ``candidateShimLibraries`` expects (``<cwd>/build/lib`` and
# ``<appDir>/../lib``). io-mon resolves nim-stackable-hooks at
# ``../nim-stackable-hooks/src`` (override with ``$STACKABLE_HOOKS_SRC``),
# the same sibling reprobuild's monitor tests use.
io_mon_src="${IO_MON_SRC:-../io-mon}"
# M9.R.33 drive-by — env.ps1 + the cross-OS dev shell wire IO_MON_SRC to
# the io-mon ``src/`` dir (consistent with the way reprobuild's
# ``config.nims`` switch("path", ioMonSrc) lookup picks up
# ``<root>/src/io_mon.nim``).  This script wants the io-mon repo ROOT
# so ``scripts/build_shim.sh`` resolves.  Strip a trailing ``/src``
# segment (with either separator — the Windows env.ps1 hands us
# ``...\io-mon\src`` with backslashes, so the ``/src`` glob would
# otherwise leave the trailing segment attached) so the same env value
# works for both consumers.
case "$io_mon_src" in
  */src)   io_mon_src="${io_mon_src%/src}" ;;
  *\\src)  io_mon_src="${io_mon_src%\\src}" ;;
esac
if [ ! -x "${io_mon_src}/scripts/build_shim.sh" ]; then
  echo "missing io-mon shim builder at ${io_mon_src}/scripts/build_shim.sh; set IO_MON_SRC" >&2
  exit 2
fi
# clispec: repro_project_dsl's `cli:` language and typed CLI model.
CLI_SPEC_SRC="$(resolve_cli_spec_src)"
export CLI_SPEC_SRC
# entrypoints: the declarative entry-point description library.
ENTRYPOINTS_SRC="$(resolve_entrypoints_src)"
export ENTRYPOINTS_SRC
# confutils: repro's own command line (repro_cli_support/cli_program).
CONFUTILS_SRC="$(resolve_confutils_src)"
export CONFUTILS_SRC

# Platform detection must not depend on an external ``uname``.
#
# This script runs BOTH directly (``just bootstrap``) and as a monitored build
# action under ``repro build``. In the monitored case on macOS the engine
# injects the io-mon shim into every child process, and ``$(uname -s)`` has
# been observed to expand to the EMPTY string there: the v0.1.3 release's macOS
# leg died on ``unsupported platform  for the io-mon shim`` -- note the doubled
# space where the platform name should be -- 3 minutes after the very same
# script had run this same dispatch successfully outside the engine.
#
# An empty ``uname`` is worse than a hard failure here, because two of the case
# statements below carry a ``*)`` arm that silently means "Linux": ``dll_ext``
# would resolve to ``so`` on macOS and the build would emit
# ``librepro_project_dsl_runtime.so`` where repro.nim's macOS branch expects
# ``.dylib``. That is a wrong artifact, not a stopped build.
#
# ``$OSTYPE`` is a bash builtin -- no fork, no PATH lookup, nothing for a
# monitoring shim to interpose. Consult it first, fall back to ``uname -s``,
# and REFUSE to continue when neither answers rather than guessing.
repro_host_platform() {
  case "${OSTYPE:-}" in
    darwin*) printf 'darwin\n'; return 0 ;;
    linux*) printf 'linux\n'; return 0 ;;
    msys*|cygwin*|win32) printf 'windows\n'; return 0 ;;
  esac
  case "$(uname -s 2>/dev/null || true)" in
    Darwin) printf 'darwin\n'; return 0 ;;
    Linux) printf 'linux\n'; return 0 ;;
    MINGW*|MSYS*|CYGWIN*|Windows_NT) printf 'windows\n'; return 0 ;;
  esac
  return 1
}

if ! REPRO_HOST_PLATFORM="$(repro_host_platform)"; then
  echo "error: cannot determine the host platform." >&2
  echo "       \$OSTYPE='${OSTYPE:-}'; 'uname -s' gave '$(uname -s 2>/dev/null || true)'." >&2
  echo "       Refusing to guess: the dynamic-library extension and every" >&2
  echo "       staging step below depend on it, and a wrong guess silently" >&2
  echo "       produces the wrong artifact instead of stopping." >&2
  exit 2
fi
export REPRO_HOST_PLATFORM

case "${REPRO_HOST_PLATFORM}" in
  windows)
    dll_ext="dll" ;;
  darwin)
    dll_ext="dylib" ;;
  *)
    dll_ext="so" ;;
esac

# Point BOTH the shim's output dir and its nimcache at reprobuild's own
# (writable) build tree. io-mon's source is read-only when it comes from a Nix
# flake input / store path (the package build + dev shell), so the shim must not
# write its nimcache into its own source — pass an absolute writable dir.
mkdir -p build/lib/tmp
io_mon_status=0
# NIX_DONT_SET_RPATH: the shim must not carry a C runtime of its own.
#
# The shim is LD_PRELOADed into processes this repository did not build —
# compilers, linkers, shells, package tools — each linked against whatever C
# runtime produced it. The nixpkgs `ld` wrapper adds an rpath entry for every
# `-L` directory that supplies a library the link asked for, and the C
# runtime's own `lib` directory always is one, so WITHOUT this the shim comes
# out with a DT_RUNPATH naming the C runtime it was linked against. The loader
# then resolves the shim's `libm` / `librt` / `libpthread` out of THAT
# directory inside a process whose `libc.so.6` came from elsewhere, the symbol
# versions do not line up, and the process dies before `main` with three loader
# lines that name the compiler rather than the shim.
#
# The shim's only DT_NEEDED entries are the C runtime's own, so it needs no
# rpath at all: every one of them must come from the host process. It must not
# carry a DT_RUNPATH of any kind either, and a dev shell hands every link one
# more: stdenv's `-rpath $out/lib` in NIX_LDFLAGS, with `$out` the nonexistent
# `<checkout>/outputs/out`. `preload_shim_link_without_rpath` sets
# NIX_DONT_SET_RPATH=1 and removes NIX_LDFLAGS from the link for both reasons.
# Both variables are nixpkgs-specific and inert under any other toolchain,
# which is why they are not the guarantee — the refusal below is. See
# `scripts/lib/preloaded_shim_loader.sh`.
IO_MON_SHIM_OUT_DIR="$(pwd)/build/lib/tmp" \
IO_MON_SHIM_NIMCACHE_DIR="$(pwd)/build/nimcache/io-mon-shim" \
IO_MON_BUILD_MODE="${REPROBUILD_BUILD_MODE:-debug}" \
  preload_shim_link_without_rpath \
  bash "${io_mon_src}/scripts/build_shim.sh" || io_mon_status=$?
if [ "${io_mon_status}" -ne 0 ]; then
  # Name the builder AND the sibling it came from. A Nim error raised inside
  # io-mon otherwise reads as a reprobuild compile failure, and the reader
  # goes looking for it in the wrong repository.
  echo "error: the io-mon shim builder failed (exit ${io_mon_status})." >&2
  echo "       builder: ${io_mon_src}/scripts/build_shim.sh" >&2
  echo "       The monitor shim is a hard prerequisite of every monitored" >&2
  echo "       compile below, so this build produced nothing usable." >&2
  exit "${io_mon_status}"
fi

# Publishing the shim = replacing the library this very process's children are
# being monitored with.
#
# When this script runs as the ``reprobuild.build_apps`` engine action it is
# monitor-wrapped: the engine exports REPRO_MONITOR_SHIM_LIB pointing at
# ``build/lib/librepro_monitor_shim.<ext>`` and injects it into every child. The
# lines below used to move that exact file aside and swap a freshly built one
# into its place WHILE the action was still spawning children. repro.nim's own
# comment on the shim edge already names the hazard: "Running that compiler
# process under the same preload shim can trigger host compiler ICEs."
#
# B5 has since removed the monitored wrapper entirely: repro.nim no longer has a
# ``shell(command = "bash scripts/build_apps.sh")`` action, and the live shim is
# produced by the unmonitored ``reprobuild.test_fixtures.monitor_shim`` nim edge.
# This script is now only ever run DIRECTLY (``just bootstrap`` / ``just build``),
# where nothing is monitoring it, so the inline publish below is the normal path.
#
# ``REPRO_DEFER_SHIM_PUBLISH=1`` is kept as a guard rather than deleted: it is the
# switch that makes this script safe to invoke from inside a monitored action
# again, should anyone reintroduce one. With it unset the script publishes
# inline, which is what puts the shim in place before an engine build begins.
staged_shim="build/lib/tmp/librepro_monitor_shim.${dll_ext}"
verify_fresh_artifact "${staged_shim}" "io-mon monitor shim" || abort_if_failed

# The staged shim must be observationally inert for the loader before it is
# allowed to become the library every monitored child is injected with.
#
# This is the enforcement half of the NIX_DONT_SET_RPATH note above. That
# variable is an opt-out understood by one family of toolchains; this is the
# property itself, read off the artifact that was actually produced. Refusing
# here rather than warning is deliberate: a shim that imposes a C runtime does
# not fail visibly at build time at all — it fails much later, inside somebody
# else's compile, as a loader error naming two directories and no cause.
verify_shim_loader_inert() {
  local shim="$1" findings
  case "${REPRO_HOST_PLATFORM}" in
    linux) ;;
    *)
      # DT_RUNPATH is an ELF concept. macOS carries LC_RPATH (handled by the
      # dylib fixups) and Windows resolves by search order with no analogue.
      return 0 ;;
  esac
  if ! preload_shim_have_elf_tools; then
    record_failure "monitor shim: patchelf and/or readelf is not on PATH, so the staged ${shim} cannot be checked for a DT_RUNPATH or an imposed C runtime. This is refused rather than skipped: a shim that carries either loads fine here and kills monitored programs that run on a different C runtime. Install them, or build from the dev shell, which provides both."
    return 1
  fi
  findings="$(preload_shim_search_path_findings "${shim}")"
  [ -n "${findings}" ] || return 0
  preload_shim_report_search_path_findings "${shim}" "${findings}"
  record_failure "monitor shim: the staged library carries a search path a preloaded library must not have"
  return 1
}
verify_shim_loader_inert "${staged_shim}" || abort_if_failed

if [ "${REPRO_DEFER_SHIM_PUBLISH:-0}" = "1" ]; then
  # Intentional skip, not a failure: the caller has taken responsibility for
  # publishing the staged library in a follow-up edge.
  echo "Staged ${staged_shim}; publish deferred to the follow-up edge."
else
  if [ -f "build/lib/librepro_monitor_shim.${dll_ext}" ]; then
    mv -f "build/lib/librepro_monitor_shim.${dll_ext}" "build/lib/librepro_monitor_shim.${dll_ext}.old" || true
  fi
  mv -f "${staged_shim}" "build/lib/librepro_monitor_shim.${dll_ext}"
  rm -rf build/lib/tmp
  verify_fresh_artifact \
    "build/lib/librepro_monitor_shim.${dll_ext}" "monitor shim publish" ||
    abort_if_failed
fi

# M9.R.47.3 — clear LD_LIBRARY_PATH and NIX_LDFLAGS for every ``nim c``
# invocation in this loop so Nim's compile-time ``{.dynlib: <const>.}``
# resolution (``stdlib.dynlib.libCandidates`` walking those vars when the
# nixpkgs-shipped Nim was built with ``define:nixbuild``) cannot bake an
# absolute ``/nix/store/<hash>-<pkg>/lib/<name>.so`` path into the
# binary's .rodata.
#
# Background: the M9.R.46 stage-time /nix/store -> /repro/store relocation
# rewrites every ELF's DT_RUNPATH, DT_NEEDED, and PT_INTERP, but it cannot
# touch .rodata.  A baked dlopen path inside a Nim binding (e.g. clingo's
# libclingo.so) therefore breaks ``repro hardware probe`` on the installed
# system — the user's M9.R.46 task brief documented exactly this failure.
#
# Workaround scope: only the nim-compile path needs these vars cleared.
# Runtime (re-)exporting LD_LIBRARY_PATH to point at clingo still works for
# the engine's runtime dlopen lookup; the M9.R.46 relocate + the M9.R.46.6
# glibc-cache carve-out cover the installed-system path.
unset_clingo_searchpath() {
  unset LD_LIBRARY_PATH
  unset NIX_LDFLAGS
}

# M9.R.47.4 — restore OpenSSL's link search dir for --define:ssl entrypoints.
# unset_clingo_searchpath clears NIX_LDFLAGS for every ``nim c`` above, but
# NIX_LDFLAGS is also the *only* carrier of OpenSSL's
# ``-L/nix/store/<hash>-openssl-<ver>/lib`` in this dev shell (there is no
# pkg-config ``openssl.pc`` here). An entrypoint compiled with --define:ssl
# (e.g. repro-harvest-apt, which talks HTTPS to snapshot.debian.org) therefore
# fails to link ``-lcrypto``/``-lssl`` once NIX_LDFLAGS is gone.
#
# Capture OpenSSL's -L from the original NIX_LDFLAGS *here*, while it is still
# set in this parent shell (the unset only happens inside the per-entrypoint
# subshells), and replay it via --passL only for ssl entrypoints. The store
# hash is derived from NIX_LDFLAGS rather than hardcoded, and non-ssl
# entrypoints are byte-identical (they never receive openssl_passl). The
# NIX_LDFLAGS/LD_LIBRARY_PATH clearing for the .rodata-bake guard is preserved.
# The package-build guard and the OpenSSL -L selection live in a helper so a
# test can run the real code.
# shellcheck source=scripts/lib/package_build_openssl.sh
source scripts/lib/package_build_openssl.sh

has_any_library() {
  local dir="$1"
  shift
  local lib
  for lib in "$@"; do
    if [ -f "${dir}/${lib}" ]; then
      return 0
    fi
  done
  return 1
}

add_unique_lib_dir() {
  local candidate="$1"
  shift
  local existing
  [ -n "${candidate}" ] || return 0
  [ -d "${candidate}" ] || return 0
  for existing in "$@"; do
    if [ "${existing}" = "${candidate}" ]; then
      return 1
    fi
  done
  return 0
}

runtime_passl_for_libraries() {
  local -a libs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    libs+=("$1")
    shift
  done
  [ "$#" -gt 0 ] && shift

  local -a dirs=()
  local tok dir prefix
  for tok in ${NIX_LDFLAGS:-}; do
    case "$tok" in
      -L*)
        dir="${tok#-L}"
        if has_any_library "${dir}" "${libs[@]}" &&
            add_unique_lib_dir "${dir}" "${dirs[@]+"${dirs[@]}"}"; then
          dirs+=("${dir}")
        fi
        ;;
    esac
  done

  for prefix in "$@"; do
    [ -n "${prefix}" ] || continue
    for dir in "${prefix}" "${prefix}/lib" "${prefix}/lib64"; do
      if has_any_library "${dir}" "${libs[@]}" &&
          add_unique_lib_dir "${dir}" "${dirs[@]+"${dirs[@]}"}"; then
        dirs+=("${dir}")
      fi
    done
  done

  for dir in "${dirs[@]}"; do
    printf '%s\n' "--passL:-L${dir}"
    printf '%s\n' "--passL:-Wl,-rpath,${dir}"
  done
}

# ``repro`` dlopens two libraries by bare soname: libclingo (the ASP solver,
# loaded eagerly in the module's DatInit, i.e. before ``main``) and libzstd
# (loaded lazily by the binary-cache client on the first ckZstd payload). Keep
# the Nim compile-time search path scrubbed -- an absolute ``/nix/store`` path
# baked into .rodata survives the stage-time store relocation and breaks the
# installed system -- but thread the runtime loader path into the ELF/Mach-O so
# clean shells and SSH sessions work.
#
# This is the ONLY thing that makes those sonames resolvable off the dev shell.
# The dev shell's LD_LIBRARY_PATH is not available to a ``repro`` on the far
# side of an SSH transport (sshd does not propagate it into a non-interactive
# session, which is how the M71 remote-apply phases invoke ``repro home
# __receive-bundle`` on the target host), to a CI step that is not wrapped in
# ``nix develop``, or to an installed ``repro`` -- flake.nix deliberately
# refuses to inject a loader search path into the installed wrapper (arbitrary
# user build actions inherit the wrapper environment) and patches the same
# directories into the packaged binaries' RPATH instead.
#
# ``tests/integration/t_repro_runtime_dlopen_without_library_path.nim`` is the
# gate: it runs the built binary with the loader search-path variables removed
# from the child environment, so this threading silently disappearing is a test
# failure rather than a remote-only outage.
#
# ``mapfile -t X < <(producer)`` reports the status of MAPFILE, never of the
# producer: a producer that dies half way through yields a short list and a
# zero exit, and ``repro`` then links without the rpaths that make its two
# dlopen'd libraries resolvable off the dev shell. The failure would surface
# only on a remote host, which is exactly the case the gate above exists to
# prevent. Route the producer through a file so its status is checked.
require_package_prefix CLINGO_PREFIX
require_package_prefix ZSTD_PREFIX
if [ -z "${CLINGO_PREFIX:-}" ]; then
  for d in /nix/store/*-clingo-*; do
    if [ -d "$d/lib" ]; then
      CLINGO_PREFIX="$d"
      break
    fi
  done
fi
repro_runtime_passl_out="build/nimcache/.repro_runtime_passl"
runtime_host_prefixes=(
  /opt/homebrew/opt/clingo
  /usr/local/opt/clingo
  /opt/homebrew/opt/zstd
  /usr/local/opt/zstd
)
if [ "${package_build}" = 1 ]; then
  runtime_host_prefixes=()
fi
if ! runtime_passl_for_libraries \
    libclingo.so libclingo.dylib libzstd.so.1 libzstd.1.dylib -- \
    "${CLINGO_PREFIX:-}" \
    "${ZSTD_PREFIX:-}" \
    "${runtime_host_prefixes[@]+"${runtime_host_prefixes[@]}"}" \
    > "${repro_runtime_passl_out}"; then
  echo "error: computing the runtime library search path for 'reprobuild' failed." >&2
  echo "       Linking without it would produce a binary whose libclingo /" >&2
  echo "       libzstd dlopen resolves only inside this dev shell." >&2
  exit 2
fi
mapfile -t repro_runtime_passl < "${repro_runtime_passl_out}"

# Mach-O load commands live in a fixed-size header pad decided at LINK time,
# and every `-Wl,-rpath,<dir>` above consumes part of it. Packaging then adds
# MORE LC_RPATH entries after the fact (flake.nix's postFixup replays the
# packaged runtime library dirs through install_name_tool), which fails with
# "larger updated load commands do not fit ... the program must be relinked"
# once the pad is exhausted. Reserving the maximum pad at link time is the
# standard remedy and costs only header bytes, so ask for it on every darwin
# link rather than tuning it per binary as the rpath set grows.
darwin_headerpad=()
if [ "${REPRO_HOST_PLATFORM}" = "darwin" ]; then
  darwin_headerpad=("--passL:-Wl,-headerpad_max_install_names")
fi

# The build/bin helpers tests check with repro_test_support/fresh_binary
# (§13 decisions 65 and its round-6 amendment in the ReproOS Add-On Mode
# spec: the add-on's and the Evidence sink's test helpers). Each gets a
# dependency list (scripts/write_helper_deps.sh), in one of two named modes:
#
#   REPRO_BUILD_APPS_HELPER_DEPS=write  write each list; a failure to write
#                                       one fails the build. The default on
#                                       Linux (the writer traces the
#                                       compiler with strace).
#   REPRO_BUILD_APPS_HELPER_DEPS=none   write none, and REMOVE any list a
#                                       previous build left, so a test that
#                                       runs these helpers refuses them (the
#                                       guard stays fail-closed). For builds
#                                       that run no such test: the Nix
#                                       package (nix/pkgs/by-name/re/
#                                       reprobuild/package.nix) sets it. The
#                                       default elsewhere than Linux, where
#                                       the writer cannot trace.
#
# The mode is printed; any other value is refused.
HELPER_DEPS_APPS="repro-evidence-sink repro-binary-cache"
if [ -z "${REPRO_BUILD_APPS_HELPER_DEPS:-}" ]; then
  if [ "$(uname -s)" = Linux ]; then REPRO_BUILD_APPS_HELPER_DEPS=write
  else REPRO_BUILD_APPS_HELPER_DEPS=none; fi
fi
case "${REPRO_BUILD_APPS_HELPER_DEPS}" in
  write)
    echo "build_apps: helper dependency lists: write (${HELPER_DEPS_APPS})" >&2 ;;
  none)
    echo "build_apps: helper dependency lists: none (REPRO_BUILD_APPS_HELPER_DEPS=none); removing any old list, so tests that run ${HELPER_DEPS_APPS} from build/bin refuse them" >&2
    for helper in ${HELPER_DEPS_APPS}; do
      rm -f "build/nimcache/${helper}/${helper}.deps"
    done ;;
  *)
    echo "build_apps: REPRO_BUILD_APPS_HELPER_DEPS must be 'write' or 'none', not '${REPRO_BUILD_APPS_HELPER_DEPS}'" >&2
    exit 2 ;;
esac
while read -r name path extra_flags; do
  name="${name%$'\r'}"
  path="${path%$'\r'}"
  extra_flags="${extra_flags%$'\r'}"
  case "${name}" in
    ""|\#*) continue ;;
  esac
  # extra_flags is the optional third field of apps/entrypoints.txt — used
  # to opt individual binaries into per-entrypoint nim defines without
  # forking the loop (e.g. -d:reproProviderMode for the direct provider).
  # shellcheck disable=SC2206
  extra_flag_array=(${extra_flags})
  # Only ssl entrypoints get OpenSSL's captured -L back (see openssl_passl
  # above); every other entrypoint's nim invocation is unchanged.
  ssl_passl=()
  for f in ${extra_flag_array[@]+"${extra_flag_array[@]}"}; do
    case "$f" in
      --define:ssl|-d:ssl)
        ssl_passl=(${openssl_passl[@]+"${openssl_passl[@]}"})
        break
        ;;
    esac
  done
  runtime_passl=()
  case "${name}" in
    # The ENGINE, not the thin client on `repro`. This is the binary whose
    # `repro_solver` / cache paths dlopen libclingo and libzstd by leaf name,
    # so it is the one that needs the runtime search path baked into its
    # RPATH. Naming the wrong entrypoint here does not fail the build: it
    # produces an engine whose dlopen resolves only inside this dev shell and
    # fails on the user's machine, which is the same defect the
    # `runtime_passl_for_libraries` failure above refuses to ship.
    #
    # The graph helper image (`reprobuild-helper`) runs the engine's own
    # helper commands from the same sources, so it links the same dlopen
    # sites and needs the same search path.
    reprobuild|reprobuild-helper)
      runtime_passl=(${repro_runtime_passl[@]+"${repro_runtime_passl[@]}"})
      ;;
  esac
  # Both spellings, because Nim appends ``.exe`` on Windows (see
  # resolve_built_binary); the one that does not exist is skipped.
  artifacts=("build/bin/${name}" "build/bin/${name}.exe")
  # The helpers a test runs from build/bin get their dependency list beside
  # the build (scripts/write_helper_deps.sh, below): repro_test_support/
  # fresh_binary reads it to refuse a binary older than any source it was
  # compiled from (a test must never report on an old build).
  # A guarded helper is built without the user's Nim configuration
  # ($XDG_CONFIG_HOME/nim), which is no source of the tree and which its
  # dependency list cannot describe (ReproOS Add-On Mode spec §13 decision
  # 142); the same flag goes to scripts/write_helper_deps.sh below, which
  # records it. For the same reason it is built without Nim's default
  # nimble paths (--noNimblePath): the installed nim.cfg puts
  # ``$home/.nimble/pkgs2`` and ``/opt/nimble/pkgs2`` on the search path,
  # host-global directories that any ``nimble install`` on the machine
  # changes. Every module a helper imports comes from this tree or its
  # develop set (``--path``); with the nimble directories on the path, an
  # unrelated install there refused every helper as built from a changed
  # listing (run 53, 2026-11-16), and a package there could have supplied
  # an import the tree does not.
  helper_flags=()
  case " ${HELPER_DEPS_APPS} " in
    *" ${name} "*) helper_flags=(--skipUserCfg --noNimblePath) ;;
  esac
  entrypoint_status=0
  (
    unset_clingo_searchpath
    nim c \
      ${helper_flags[@]+"${helper_flags[@]}"} \
      ${nim_mode_flags[@]+"${nim_mode_flags[@]}"} \
      ${extra_flag_array[@]+"${extra_flag_array[@]}"} \
      ${ssl_passl[@]+"${ssl_passl[@]}"} \
      ${runtime_passl[@]+"${runtime_passl[@]}"} \
      ${darwin_headerpad[@]+"${darwin_headerpad[@]}"} \
      --nimcache:"build/nimcache/${name}" \
      --out:"build/bin/${name}" \
      "${path}"
  ) || entrypoint_status=$?
  if [ "${entrypoint_status}" -ne 0 ]; then
    # Move whatever was there before off its canonical name. ``nim c``
    # leaves the previous binary untouched when it fails, and that leftover
    # is the thing that lets a broken build keep answering yes to "is
    # build/bin/<name> there?". It is set aside as ``.stale`` rather than
    # deleted, so a failure from outside the tree does not destroy the
    # developer's last working tool.
    set_aside_note="$(set_aside_previous_build "${artifacts[@]}")"
    record_failure "${name}: 'nim c ${path}' exited ${entrypoint_status} (compile or link failure); ${set_aside_note}"
    # Keep going. The next entrypoint's failure is worth knowing about in the
    # same run, and every entrypoint that is NOT rebuilt from here on has to be
    # accounted for by the sweep below rather than left silently stale.
    continue
  fi
  if built_binary="$(resolve_built_binary "${name}")"; then
    if verify_fresh_artifact "${built_binary}" "${name}"; then
      clear_set_aside_build "${artifacts[@]}"
      case " ${HELPER_DEPS_APPS} " in
        *" ${name} "*)
          if [ "${REPRO_BUILD_APPS_HELPER_DEPS}" = write ] && ! (unset_clingo_searchpath
                bash scripts/write_helper_deps.sh "${name}" "${path}" \
                  ${helper_flags[@]+"${helper_flags[@]}"} \
                  ${nim_mode_flags[@]+"${nim_mode_flags[@]}"} \
                  ${extra_flag_array[@]+"${extra_flag_array[@]}"}); then
            record_failure "${name}: built, but its dependency list (scripts/write_helper_deps.sh) could not be written; a test will refuse the binary. On a host that denies ptrace (strace cannot run), build with REPRO_BUILD_APPS_HELPER_DEPS=none (see CONTRIBUTING.md); the tests that run this helper then refuse it"
          fi
          ;;
      esac
    else
      # verify_fresh_artifact has already recorded the failure; this line only
      # says where the artifact it refused went. Deliberately not a second
      # ``FAILED:`` line, so each entrypoint is counted once.
      echo "build_apps: ${name}: $(set_aside_previous_build "${artifacts[@]}")" >&2
    fi
  else
    record_failure "${name}: 'nim c ${path}' exited 0 but produced no build/bin/${name}"
  fi
done < apps/entrypoints.txt
abort_if_failed

# Keep the standalone bootstrap byte-for-byte aligned with the graph's
# ``reprobuild.apps.reprobuild-nix-daemon`` edge. The daemon is a shipped
# executable support artifact rather than a Nim entrypoint, so it is not
# listed in apps/entrypoints.txt and must be staged explicitly.
#
# Staging pins the build environment's Python into the helper's shebang, which
# is what a POSIX host running Nix needs. Windows has no Nix for the helper to
# drive and provisions no Python (env.ps1: "`python3` ... NOT provisioned by
# default -- none is required to build repro"), so there the helper is copied
# as it is, the way it always was. Mirrors the
# ``reprobuild.apps.reprobuild-nix-daemon`` edge in repro.nim.
if [ "${REPRO_HOST_PLATFORM}" = windows ]; then
  mkdir -p build/bin
  cp -f tools/reprobuild-nix-daemon/reprobuild-nix-daemon \
    build/bin/reprobuild-nix-daemon
  chmod +x build/bin/reprobuild-nix-daemon
else
  python3 scripts/stage_nix_daemon.py \
    tools/reprobuild-nix-daemon/reprobuild-nix-daemon \
    build/bin/reprobuild-nix-daemon
fi
verify_fresh_artifact \
  "build/bin/reprobuild-nix-daemon" "reprobuild-nix-daemon staging" ||
  abort_if_failed

# The sandbox launcher (apps/reprobuild-sandbox-launcher/launcher.c) is plain
# C with its own build script, not a Nim entrypoint, so it is built here
# explicitly. It ships beside `repro` because the `linux.addOnTool` driver
# resolves it from the engine's own directory (`addOnToolLauncherPath` in
# repro_elevation/posix_system_driver.nim) and refuses to write a wrapper
# when it is absent; the Nix package installs every build/bin/* file, so this
# one step puts it beside `repro` in `just build`'s tree, in the package and in
# the release bundle. The
# cross build for another Linux CPU (scripts/cross/build_linux_cross.sh)
# builds it with the target's compiler. Linux only: the launcher's namespace
# setup is Linux-specific and the Windows stub is exercised by its own tests.
if [ "${REPRO_HOST_PLATFORM}" = linux ]; then
  bash apps/reprobuild-sandbox-launcher/build.sh \
    --out build/bin/reprobuild-sandbox-launcher ||
    record_failure "reprobuild-sandbox-launcher: apps/reprobuild-sandbox-launcher/build.sh failed"
  verify_fresh_artifact \
    "build/bin/reprobuild-sandbox-launcher" "reprobuild-sandbox-launcher" ||
    abort_if_failed
fi

# The Windows launcher (apps/repro-launcher/repro_launcher.nim). `repro home
# apply` copies it into every command of a home-profile generation and takes
# it only from beside the engine's own image (`launcherBinaryCandidates` in
# libs/repro_home_apply/src/repro_home_apply/materialize_launchers.nim), so it
# is built into build/bin beside `repro`, which the release archive and the
# MSI copy. Not a row of apps/entrypoints.txt: every row is compiled on every
# host, and the launcher is a Windows program that refuses to compile anywhere
# else. Mirrors the `reprobuild.apps.repro-launcher` edge in repro.nim,
# including the vendored hash backend that keeps its imports to what Windows
# ships.
if [ "${REPRO_HOST_PLATFORM}" = windows ]; then
  # Both spellings, because Nim appends ``.exe`` on Windows (see
  # resolve_built_binary). Spelled from the image's own name on a line of
  # its own, which is how the test of the images root
  # (t_installed_images_are_named_by_their_content) finds the images this
  # script stages.
  launcher_artifacts=(
    "build/bin/repro-launcher"{,.exe}
  )
  launcher_status=0
  (
    unset_clingo_searchpath
    nim c \
      ${nim_mode_flags[@]+"${nim_mode_flags[@]}"} \
      --define:reproVendoredHash \
      --nimcache:build/nimcache/repro-launcher \
      --out:build/bin/repro-launcher \
      apps/repro-launcher/repro_launcher.nim
  ) || launcher_status=$?
  if [ "${launcher_status}" -ne 0 ]; then
    record_failure "repro-launcher: 'nim c apps/repro-launcher/repro_launcher.nim' exited ${launcher_status} (compile or link failure); $(set_aside_previous_build "${launcher_artifacts[@]}")"
  elif launcher_binary="$(resolve_built_binary repro-launcher)"; then
    if verify_fresh_artifact "${launcher_binary}" "repro-launcher"; then
      clear_set_aside_build "${launcher_artifacts[@]}"
    else
      # verify_fresh_artifact has recorded the failure; this says where the
      # artifact it refused went, as the entrypoint loop does.
      echo "build_apps: repro-launcher: $(set_aside_previous_build "${launcher_artifacts[@]}")" >&2
    fi
  else
    record_failure "repro-launcher: 'nim c apps/repro-launcher/repro_launcher.nim' exited 0 but produced no build/bin/repro-launcher"
  fi
  abort_if_failed
fi

# Build the shared DSL runtime DLL — the Tier 1 artifact described in
# reprobuild-specs/Provider-Compile-Tiering.md. Per-project provider
# compiles eventually link against this library instead of statically
# embedding the ~5000-line DSL+runtime surface.
#
# The DLL is consumed by provider binaries which are themselves built
# with `--define:reproProviderMode`, so the DLL must also compile with
# that define to expose the provider-mode-only runtime procs.
mkdir -p build/lib
case "${REPRO_HOST_PLATFORM}" in
  windows)
    dll_ext="dll" ;;
  darwin)
    dll_ext="dylib" ;;
  *)
    dll_ext="so" ;;
esac
dsl_runtime_status=0
(
  # Same /nix/store .rodata-bake guard as the entrypoints loop above.
  unset_clingo_searchpath
  nim c \
    ${nim_mode_flags[@]+"${nim_mode_flags[@]}"} \
    ${darwin_headerpad[@]+"${darwin_headerpad[@]}"} \
    --app:lib \
    --threads:on \
    --mm:orc \
    --define:reproProviderMode \
    --define:reproProviderRuntimeDll \
    --nimcache:build/nimcache/repro-project-dsl-runtime-dll \
    --out:"build/lib/librepro_project_dsl_runtime.new.${dll_ext}" \
    libs/repro_project_dsl_runtime_dll/src/repro_project_dsl_runtime_entry.nim
) || dsl_runtime_status=$?
dsl_runtime_lib="build/lib/librepro_project_dsl_runtime.${dll_ext}"
if [ "${dsl_runtime_status}" -ne 0 ]; then
  # Same reasoning as the entrypoints: a provider that links against a DSL
  # runtime left over from an earlier build is a wrong artifact, not a
  # partial one — so it leaves the canonical name, and is kept as ``.stale``
  # for the same reason the binaries are.
  record_failure "librepro_project_dsl_runtime: 'nim c --app:lib' exited ${dsl_runtime_status}; $(set_aside_previous_build "${dsl_runtime_lib}")"
  abort_if_failed
fi
if ! verify_fresh_artifact \
  "build/lib/librepro_project_dsl_runtime.new.${dll_ext}" \
  "librepro_project_dsl_runtime"; then
  echo "build_apps: librepro_project_dsl_runtime: $(set_aside_previous_build "${dsl_runtime_lib}")" >&2
  abort_if_failed
fi
if [ -f "build/lib/librepro_project_dsl_runtime.${dll_ext}" ]; then
  mv -f "build/lib/librepro_project_dsl_runtime.${dll_ext}" "build/lib/librepro_project_dsl_runtime.${dll_ext}.old" || true
fi
mv -f "build/lib/librepro_project_dsl_runtime.new.${dll_ext}" "build/lib/librepro_project_dsl_runtime.${dll_ext}"
verify_fresh_artifact \
  "build/lib/librepro_project_dsl_runtime.${dll_ext}" \
  "librepro_project_dsl_runtime publish" || abort_if_failed
clear_set_aside_build "${dsl_runtime_lib}"

# Windows runtime-DLL staging: the blocks below copy each dlopen'd library next
# to the built binaries so LoadLibrary resolves it from the .exe's own
# directory. clingo is unconditionally fatal (module-init dlopen -- see below);
# libzstd and sqlite3 are loaded lazily by specific subcommands, so a dev build
# without them is usable and only warns. A RELEASE build must not ship in that
# state, so release.yml sets REPRO_REQUIRE_WINDOWS_RUNTIME_DLLS=1 to promote
# those warnings to hard errors. scripts/verify_release.sh independently
# enforces the same set against the packaged archive.
windows_dll_staging_problem() {
  if [ "${REPRO_REQUIRE_WINDOWS_RUNTIME_DLLS:-0}" = "1" ]; then
    echo "error: $1" >&2
    echo "       (REPRO_REQUIRE_WINDOWS_RUNTIME_DLLS=1 -- a release build must be self-contained)" >&2
    exit 1
  fi
  echo "warning: $1" >&2
}

# The Windows architecture the images this build produces are for, read from
# the compiler that builds them ("Nim Compiler Version x [Windows: arm64]").
# Not from $PROCESSOR_ARCHITECTURE: Git for Windows' bash runs as x64 under
# emulation on Windows on Arm and reports AMD64 there (measured on the hosted
# windows-11-arm image, 2026-11-16). reprobuild-pm Distribution-And-Packaging.md
# §7.1.
windows_target_arch() {
  case "${WINDOWS_DIY_ARCH_OVERRIDE:-}" in
    x64|X64) echo x64; return ;;
    arm64|ARM64) echo arm64; return ;;
  esac
  if nim --version 2>/dev/null | head -n 1 | grep -q '\[Windows: arm64\]'; then
    echo arm64
  else
    echo x64
  fi
}

# The PE/COFF Machine field of $1 as four hex digits (8664 x64, aa64 ARM64),
# or empty when it is not a PE image.
# https://learn.microsoft.com/windows/win32/debug/pe-format#machine-types
windows_pe_machine() {
  local lfanew sig
  lfanew="$(od -An -tu4 -j 60 -N 4 "$1" 2>/dev/null | tr -d ' ')"
  [ -n "${lfanew}" ] || return 0
  sig="$(od -An -tx4 -j "${lfanew}" -N 4 "$1" 2>/dev/null | tr -d ' ')"
  [ "${sig}" = "00004550" ] || return 0
  od -An -tx2 -j "$((lfanew + 4))" -N 2 "$1" 2>/dev/null | tr -d ' '
}

# Copy a runtime DLL into build/bin only when it is of the build's own machine:
# an x64 libzstd.dll beside ARM64 images loads nowhere, and a silent wrong-arch
# copy is worse than a missing one. Returns non-zero (after reporting) when the
# source is of another machine.
stage_windows_dll() {
  local src="$1" dest="$2" want got
  case "$(windows_target_arch)" in
    arm64) want=aa64 ;;
    *) want=8664 ;;
  esac
  got="$(windows_pe_machine "${src}")"
  if [ "${got}" != "${want}" ]; then
    windows_dll_staging_problem "${src} is a PE image for machine ${got:-?}, not this build's ${want}; not staged as ${dest}"
    return 1
  fi
  if [ ! "${src}" -ef "${dest}" ]; then
    cp -f "${src}" "${dest}"
  fi
}

# MR4 -- Windows self-containment: stage clingo.dll next to repro.exe
# so the Nim ``{.dynlib: "clingo.dll".}`` FFI in
# ``libs/repro_solver/src/repro_solver/clingo_bindings.nim`` resolves
# from the executable's own directory at LoadLibrary time. Without this
# step, ``repro.exe`` running in a fresh pwsh (env.ps1 not sourced)
# crashes at module init with ``could not load: clingo.dll`` because
# Win32's LoadLibrary searches the .exe's dir, then the system dirs,
# then PATH -- and only env.ps1 puts the conda-forge clingo bin dir on
# PATH.
#
# Source resolution policy (no hardcoded ``D:\metacraft-dev-deps`` --
# the env.ps1 install root is not the canonical store): locate the
# clingo.exe sibling on PATH at build time (``command -v clingo.exe``
# works under MSYS / Git Bash, and env.ps1 always co-locates
# clingo.exe with clingo.dll per the conda-forge layout). The
# ``windows/ensure-clingo.ps1`` provisioner downloads the same conda
# package on every install, so the DLL bytes are stable across hosts.
#
# This step FAILS the build when it cannot find clingo, and deliberately so.
# It used to warn and continue, on the reasoning that ``repro.exe`` still
# builds. It does -- but it does not RUN: the dynlib block is resolved at
# module init, before ``main``, so a repro.exe without clingo.dll beside it
# has no working subcommand at all, not even ``--version``. Warning here
# meant a release could be cut, packaged, "verified", and published in that
# state (the release smoke test inherited the build host's PATH, where a
# hand-provisioned C:\clingo satisfied the loader that the archive could not
# -- see scripts/verify_release.sh). Failing at the staging step puts the
# error where the missing input actually is.
#
# M3-style stdlib package resolution (a ``packages/clingo.nim`` entry consumed
# by the engine's tool-provisioning store) is still the durable follow-up.
case "${REPRO_HOST_PLATFORM}" in
  windows)
    # Prefer the provisioner's own install dir when env.ps1 exported it: it is
    # the pinned, checksummed copy. Fall back to PATH so a hand-provisioned
    # host (or one whose clingo came from elsewhere) still builds.
    clingo_src_dll=""
    if [ -n "${REPRO_WINDOWS_CLINGO_DIR:-}" ] &&
       [ -f "${REPRO_WINDOWS_CLINGO_DIR}/clingo.dll" ]; then
      clingo_src_dll="${REPRO_WINDOWS_CLINGO_DIR}/clingo.dll"
    else
      clingo_exe="$(command -v clingo.exe 2>/dev/null || true)"
      if [ -n "${clingo_exe}" ]; then
        candidate="$(dirname "${clingo_exe}")/clingo.dll"
        if [ -f "${candidate}" ]; then
          clingo_src_dll="${candidate}"
        else
          echo "error: clingo.exe found at ${clingo_exe} but its sibling clingo.dll is missing at ${candidate}." >&2
        fi
      fi
    fi
    if [ -z "${clingo_src_dll}" ]; then
      echo "error: cannot stage clingo.dll next to repro.exe -- no clingo found." >&2
      echo "       repro_solver dlopens clingo.dll at module init, so a repro.exe" >&2
      echo "       built without it aborts before main on every invocation." >&2
      echo "       Fix: run '. .\\env.ps1' (which provisions the pinned conda-forge" >&2
      echo "       clingo via windows/ensure-clingo.ps1), or point" >&2
      echo "       REPRO_WINDOWS_CLINGO_DIR at a directory containing clingo.dll." >&2
      exit 1
    fi
    stage_windows_dll "${clingo_src_dll}" build/bin/clingo.dll || exit 1
    echo "Staged clingo.dll from ${clingo_src_dll} -> build/bin/clingo.dll"
    ;;
esac

# Windows-Runner-Binary-Cache-Deploy M3a -- Windows self-containment for the
# binary-cache client CLI: stage libzstd.dll next to the built binaries so the
# Nim ``{.dynlib: "libzstd.dll".}`` FFI in
# ``libs/repro_binary_cache_client/src/repro_binary_cache_client/decompress.nim``
# resolves from the executable's own directory at LoadLibrary time (the
# streaming substitute path decompresses zstd frames via dlopen, not a
# DT_NEEDED/import-lib dependency). The substitute path now ships inside
# ``repro.exe`` as the ``repro cache substitute`` subcommand (the standalone
# ``repro-binary-cache-client`` binary was retired). Without this, a
# fresh-shell ``repro.exe cache substitute`` crashes the first time it
# hits a zstd-compressed payload with ``could not load: libzstd.dll`` because
# Win32's LoadLibrary searches the .exe's dir, then system dirs, then PATH --
# and only a provisioned dev shell puts libzstd.dll on PATH.
#
# Source resolution policy (mirrors the clingo.dll block above -- no hardcoded
# store path): locate ``zstd.exe`` on PATH at build time (``command -v
# zstd.exe`` works under MSYS2 / Git Bash) and stage its co-located
# libzstd.dll. Two layouts are probed: the MSYS2 ``mingw64`` pacman package
# (``mingw-w64-x86_64-zstd``) co-locates ``libzstd.dll`` with ``zstd.exe`` in
# the same ``bin`` dir; the facebook/zstd win64 release (the reprobuild
# ``packages/zstd.nim`` tarball, stripComponents=1) puts ``zstd.exe`` at the
# prefix root with ``libzstd.dll`` under a sibling ``dll/`` subdir. When
# neither is found we WARN rather than fail -- the binaries still build; the
# client just won't self-load a compressed payload until zstd is provisioned.
case "${REPRO_HOST_PLATFORM}" in
  windows)
    zstd_exe="$(command -v zstd.exe 2>/dev/null || true)"
    # windows-aarch64: the pinned arm64 DLL env.ps1 installed
    # (windows/ensure-runtime-dlls.ps1) comes first.
    if [ -n "${REPRO_WINDOWS_RUNTIME_DLL_DIR:-}" ] &&
       [ -f "${REPRO_WINDOWS_RUNTIME_DLL_DIR}/libzstd.dll" ]; then
      if stage_windows_dll "${REPRO_WINDOWS_RUNTIME_DLL_DIR}/libzstd.dll" build/bin/libzstd.dll; then
        echo "Staged libzstd.dll from ${REPRO_WINDOWS_RUNTIME_DLL_DIR} -> build/bin/libzstd.dll"
      fi
      zstd_exe=""
    elif [ -n "${zstd_exe}" ]; then
      zstd_src_dir="$(dirname "${zstd_exe}")"
      zstd_src_dll=""
      if [ -f "${zstd_src_dir}/libzstd.dll" ]; then
        zstd_src_dll="${zstd_src_dir}/libzstd.dll"
      elif [ -f "${zstd_src_dir}/dll/libzstd.dll" ]; then
        # facebook/zstd win64 release layout (packages/zstd.nim tarball).
        zstd_src_dll="${zstd_src_dir}/dll/libzstd.dll"
      fi
      if [ -n "${zstd_src_dll}" ]; then
        if stage_windows_dll "${zstd_src_dll}" build/bin/libzstd.dll; then
          echo "Staged libzstd.dll from ${zstd_src_dll} -> build/bin/libzstd.dll"
        fi
      else
        windows_dll_staging_problem "zstd.exe on PATH at ${zstd_exe} but no sibling libzstd.dll (checked ${zstd_src_dir}/libzstd.dll and ${zstd_src_dir}/dll/libzstd.dll); repro.exe cache substitute will fail to decompress payloads in a clean shell"
      fi
    else
      # TODO(Windows zstd provisioning): once a windows/ensure-zstd.ps1
      # provisioner lands (analogous to the referenced ensure-clingo.ps1), it
      # should put zstd.exe + libzstd.dll on PATH so this staging step resolves.
      # Until then, a build host without zstd on PATH stages nothing and only
      # warns. Intended source: MSYS2 ``pacman -S mingw-w64-x86_64-zstd`` (bin/
      # co-located) or the facebook/zstd v1.5.6 win64 release used by
      # libs/repro_dsl_stdlib/.../packages/zstd.nim.
      windows_dll_staging_problem "zstd.exe not on PATH; cannot stage libzstd.dll next to repro.exe -- provision zstd (MSYS2 mingw-w64-x86_64-zstd) first"
    fi
    ;;
esac

# Windows-Runner-Binary-Cache-Deploy M3b -- Windows self-containment for the
# binary-cache client CLI's SQLITE dependency: stage sqlite3_64.dll next to
# the built binaries so the Nim ``{.dynlib: "(sqlite3_64|sqlite3|sqlite3_32).dll".}``
# FFI in
# ``libs/repro_local_store/src/repro_local_store/sqlite3_binding.nim``
# resolves from the executable's own directory at LoadLibrary time. The
# ``repro cache`` dispatch links ``repro_local_store`` (via repro.exe), so it
# HARD-REQUIRES this dynlib even for ``derive-key`` -- without it a fresh-shell
# ``repro.exe cache derive-key`` crashes at module init with
# ``could not load: (sqlite3_64|sqlite3|sqlite3_32).dll`` because Win32's
# LoadLibrary searches the .exe's dir, then system dirs, then PATH -- and only
# a provisioned dev shell puts the Nim ``dist`` dir on PATH.
#
# Source resolution policy (mirrors the libzstd.dll / clingo.dll blocks above
# -- no hardcoded store path): the Windows Nim distribution SHIPS
# ``sqlite3_64.dll`` inside its own tree (under the Nim root's ``bin`` dir or a
# sibling ``dist``/``dlls`` dir). Locate ``nim.exe`` on PATH at build time
# (``command -v nim.exe`` works under MSYS2 / Git Bash) and probe the same-dir
# and sibling ``dist``/``dlls`` layouts for the DLL. As a fallback also probe
# the DLL directly on PATH (``command -v sqlite3_64.dll`` succeeds when the
# Nim bin dir is on PATH). When none is found we WARN rather than fail -- the
# binaries still build; the client just won't self-load its sqlite dynlib
# until it is provisioned.
#
# IMPORTANT (Linux/MinGW cross-build): sqlite3_64.dll is a Windows PE that only
# exists inside a *Windows* Nim install. A Linux host cross-building for MinGW
# has no such DLL to stage, so this whole ``case`` arm is Windows-only and is a
# no-op on Linux (guarded by ``uname -s``). The PRODUCTION seed's
# sqlite3_64.dll is therefore captured from the GUEST's Nim install (the M3b
# approach (b) seed: it is copied out of ``C:\dev-deps\nim\...`` next to the
# guest-built repro.exe), NOT synthesised on Linux. This
# build-time staging covers the from-source Windows build path (install-
# reprobuild.ps1 on the guest), so a guest-side ``build_apps.sh`` run drops
# sqlite3_64.dll next to repro.exe reproducibly.
case "${REPRO_HOST_PLATFORM}" in
  windows)
    sqlite_src_dll=""
    nim_exe="$(command -v nim.exe 2>/dev/null || true)"
    if [ -n "${REPRO_WINDOWS_RUNTIME_DLL_DIR:-}" ] &&
       [ -f "${REPRO_WINDOWS_RUNTIME_DLL_DIR}/sqlite3_64.dll" ]; then
      # windows-aarch64: the pinned arm64 sqlite (windows/ensure-runtime-dlls.ps1).
      sqlite_src_dll="${REPRO_WINDOWS_RUNTIME_DLL_DIR}/sqlite3_64.dll"
    elif [ -n "${nim_exe}" ]; then
      nim_bin_dir="$(dirname "${nim_exe}")"
      nim_root_dir="$(dirname "${nim_bin_dir}")"
      for cand in \
        "${nim_bin_dir}/sqlite3_64.dll" \
        "${nim_root_dir}/dist/sqlite3_64.dll" \
        "${nim_root_dir}/dlls/sqlite3_64.dll" \
        "${nim_root_dir}/bin/sqlite3_64.dll"; do
        if [ -f "${cand}" ]; then
          sqlite_src_dll="${cand}"
          break
        fi
      done
    fi
    if [ -z "${sqlite_src_dll}" ]; then
      # Fallback: the DLL itself on PATH (Nim's dist dir on PATH).
      sqlite_on_path="$(command -v sqlite3_64.dll 2>/dev/null || true)"
      if [ -n "${sqlite_on_path}" ]; then
        sqlite_src_dll="${sqlite_on_path}"
      fi
    fi
    if [ -n "${sqlite_src_dll}" ]; then
      if [ ! "${sqlite_src_dll}" -ef build/bin/sqlite3_64.dll ]; then
        stage_windows_dll "${sqlite_src_dll}" build/bin/sqlite3_64.dll || true
        stage_windows_dll "${sqlite_src_dll}" build/bin/sqlite3.dll || true
        echo "Staged sqlite3_64.dll and sqlite3.dll from ${sqlite_src_dll} -> build/bin/"
      fi
    else
      # TODO(Windows sqlite provisioning): the Windows Nim distribution ships
      # sqlite3_64.dll in its own tree; ensure-nim.ps1's provisioned Nim under
      # C:\dev-deps\nim carries it. If a future build host strips it, a
      # windows/ensure-sqlite.ps1 provisioner (analogous to ensure-clingo /
      # the referenced ensure-zstd TODO) should put sqlite3_64.dll on PATH so
      # this staging step resolves. Until then a build host without it stages
      # nothing and only warns. Intended source: the guest's Nim install
      # (dist/sqlite3_64.dll), which is exactly where the M3b production seed's
      # sqlite3_64.dll was captured from.
      windows_dll_staging_problem "sqlite3_64.dll not found near nim.exe or on PATH; cannot stage it next to repro.exe -- repro cache will fail 'could not load: sqlite3_64.dll' in a clean shell until Nim's dist sqlite dll is provisioned"
    fi
    ;;
esac

# Windows self-containment, TLS library half: stage libssl-3-x64.dll and
# libcrypto-3-x64.dll next to the engine.
#
# The `--define:ssl` entry points (the engine, repro-binary-cache,
# repro-harvest-apt) load OpenSSL through Nim's `std/openssl`, which binds it
# with `{.dynlib: "(libssl-3-x64|...).dll".}` -- a LoadLibrary by name at
# module init, not an import the linker records. So exactly as with clingo.dll
# and sqlite3_64.dll, a build/bin without them works only where the CALLER's
# PATH happens to hold an OpenSSL, and an engine run from a clean environment
# (a dev shell's minimal PATH, a service, the integration tests) dies at
# start-up with
#
#   could not load: libssl-3-x64.dll
#
# Measured on the Windows workstation at agents b668bea7f: every engine this
# script built failed that way under `repro exec`'s minimal PATH until the
# two DLLs were copied in by hand.
#
# Source resolution policy (mirrors the blocks above -- no hardcoded store
# path), in the order that keeps the staged DLLs the build's OWN OpenSSL:
#   1. `$REPRO_WINDOWS_OPENSSL_DIR/bin` (what ensure-openssl.ps1 exports, and
#      what windows/stage-release-dlls.ps1 stages a release from);
#   2. the install whose `lib` dir is on `$LIBRARY_PATH` -- env.ps1 exports
#      ensure-openssl.ps1's `lib` there for the link, and its runtime DLLs sit
#      in the sibling `bin`;
#   3. the directory of `openssl.exe` on PATH;
#   4. the DLLs themselves on PATH.
#
# The DLL names carry the Windows architecture (OpenSSL's mingw targets name
# them libssl-3-x64.dll / libssl-3-arm64.dll); windows_target_arch reads it
# from the compiler (reprobuild-pm Distribution-And-Packaging.md §7.1, W4).
case "${REPRO_HOST_PLATFORM}" in
  windows)
    ssl_arch="$(windows_target_arch)"
    libssl_dll="libssl-3-${ssl_arch}.dll"
    libcrypto_dll="libcrypto-3-${ssl_arch}.dll"
    openssl_bin_dir=""
    openssl_candidates=()
    if [ -n "${REPRO_WINDOWS_OPENSSL_DIR:-}" ]; then
      openssl_candidates+=("${REPRO_WINDOWS_OPENSSL_DIR}/bin")
    fi
    if [ -n "${LIBRARY_PATH:-}" ]; then
      IFS=';' read -r -a library_path_entries <<<"${LIBRARY_PATH}"
      for entry in "${library_path_entries[@]}"; do
        [ -n "${entry}" ] && openssl_candidates+=("$(dirname "${entry}")/bin")
      done
    fi
    openssl_exe="$(command -v openssl.exe 2>/dev/null || true)"
    if [ -n "${openssl_exe}" ]; then
      openssl_candidates+=("$(dirname "${openssl_exe}")")
    fi
    libssl_on_path="$(command -v ${libssl_dll} 2>/dev/null || true)"
    if [ -n "${libssl_on_path}" ]; then
      openssl_candidates+=("$(dirname "${libssl_on_path}")")
    fi
    for cand in ${openssl_candidates[@]+"${openssl_candidates[@]}"}; do
      if [ -f "${cand}/${libssl_dll}" ] && [ -f "${cand}/${libcrypto_dll}" ]; then
        openssl_bin_dir="${cand}"
        break
      fi
    done
    if [ -n "${openssl_bin_dir}" ]; then
      for dll in ${libssl_dll} ${libcrypto_dll}; do
        if [ ! "${openssl_bin_dir}/${dll}" -ef "build/bin/${dll}" ]; then
          stage_windows_dll "${openssl_bin_dir}/${dll}" "build/bin/${dll}" || true
        fi
      done
      echo "Staged ${libssl_dll} and ${libcrypto_dll} from ${openssl_bin_dir} -> build/bin/"
    else
      windows_dll_staging_problem "${libssl_dll} / ${libcrypto_dll} not found (REPRO_WINDOWS_OPENSSL_DIR, LIBRARY_PATH's OpenSSL, openssl.exe on PATH, PATH); cannot stage them next to the engine -- it will fail 'could not load: ${libssl_dll}' in a clean environment until OpenSSL is provisioned (windows/ensure-openssl.ps1)"
    fi
    ;;
esac

# Windows self-containment, HTTPS half: stage cacert.pem next to repro.exe.
#
# Nim's ``net.newContext(CVerifyPeer)`` delegates to
# ``std/ssl_certs.scanSSLCertificates``, which on Windows looks in exactly two
# places, in this order:
#
#   1. ``getAppDir() / "cacert.pem"``  -- beside the executable
#   2. ``cacert.pem`` in each ``PATH`` entry
#
# and nothing else. In particular it does NOT read ``SSL_CERT_FILE``: that is
# only consulted for ``CVerifyPeerUseEnvVars``, which reprobuild does not pass.
# Setting SSL_CERT_FILE therefore looks like a fix and is not -- measured on
# win-ci-bare-001, 2026-08-19, where it changed nothing.
#
# Without (1), whether HTTPS works depends on whether the CALLER's PATH happens
# to contain a directory holding a cacert.pem -- typically Nim's own bin dir.
# That makes it work for a developer and fail for a service. Observed exactly
# that: `repro deploy-agent` succeeded by hand and failed every 10 minutes from
# its SYSTEM scheduled task with
#
#   repro deploy-agent: tick failed: No SSL/TLS CA certificates found.
#
# The box had not self-converged since the loop was installed, and nothing said
# so -- the task simply recorded exit 1 on a schedule. Staging the bundle beside
# the binary removes the dependency on the caller's environment entirely.
case "${REPRO_HOST_PLATFORM}" in
  windows)
    cacert_src=""
    nim_exe="$(command -v nim.exe 2>/dev/null || true)"
    if [ -n "${nim_exe}" ]; then
      nim_bin_dir="$(dirname "${nim_exe}")"
      nim_root_dir="$(dirname "${nim_bin_dir}")"
      for cand in \
        "${nim_bin_dir}/cacert.pem" \
        "${nim_root_dir}/dist/cacert.pem" \
        "${nim_root_dir}/bin/cacert.pem"; do
        if [ -f "${cand}" ]; then
          cacert_src="${cand}"
          break
        fi
      done
    fi
    if [ -n "${cacert_src}" ]; then
      if [ ! "${cacert_src}" -ef build/bin/cacert.pem ]; then
        cp -f "${cacert_src}" build/bin/cacert.pem
        echo "Staged cacert.pem from ${cacert_src} -> build/bin/"
      fi
    else
      windows_dll_staging_problem "cacert.pem not found near nim.exe; cannot stage it next to repro.exe -- every HTTPS fetch (cache substitute, deploy-agent manifest poll) will fail with 'No SSL/TLS CA certificates found.' unless the caller's PATH happens to contain one"
    fi
    ;;
esac

# ---------------------------------------------------------------------------
# Closing sweep: every binary this script is responsible for, re-checked as a
# set.
#
# The per-step checks above each cover the step that ran. This one covers the
# steps that DIDN'T — an entrypoint the loop never reached, an artifact a later
# staging step clobbered, a binary someone deleted mid-run. It is the check
# that makes the final verdict a statement about the whole of build/bin rather
# than about the last thing that happened to be compiled.
#
# Deliberately NOT swept: the Windows runtime DLLs staged above. Their
# fail-vs-warn policy is a policy — libzstd, sqlite3 and cacert.pem are loaded
# by specific subcommands and a dev build without them is usable, which is why
# they warn unless REPRO_REQUIRE_WINDOWS_RUNTIME_DLLS=1 promotes them. Sweeping
# them here would quietly override that and turn an intentional skip into a
# failure.
# ---------------------------------------------------------------------------
while read -r name _path _extra_flags; do
  name="${name%$'\r'}"
  case "${name}" in
    ""|\#*) continue ;;
  esac
  if swept_binary="$(resolve_built_binary "${name}")"; then
    verify_fresh_artifact "${swept_binary}" "${name} (final sweep)" || true
  else
    record_failure "${name} (final sweep): build/bin/${name} is missing at the end of a build that was about to report success"
  fi
done < apps/entrypoints.txt
verify_fresh_artifact \
  "build/bin/reprobuild-nix-daemon" "reprobuild-nix-daemon (final sweep)" || true
if [ "${REPRO_HOST_PLATFORM}" = linux ]; then
  verify_fresh_artifact \
    "build/bin/reprobuild-sandbox-launcher" \
    "reprobuild-sandbox-launcher (final sweep)" || true
fi
if [ "${REPRO_HOST_PLATFORM}" = windows ]; then
  if swept_binary="$(resolve_built_binary repro-launcher)"; then
    verify_fresh_artifact "${swept_binary}" "repro-launcher (final sweep)" ||
      true
  else
    record_failure "repro-launcher (final sweep): build/bin/repro-launcher is missing at the end of a build that was about to report success"
  fi
fi
verify_fresh_artifact \
  "build/lib/librepro_project_dsl_runtime.${dll_ext}" \
  "librepro_project_dsl_runtime (final sweep)" || true
if [ "${REPRO_DEFER_SHIM_PUBLISH:-0}" = "1" ]; then
  # The publish was deliberately deferred; the staged library is the artifact
  # this run is answerable for.
  verify_fresh_artifact \
    "build/lib/tmp/librepro_monitor_shim.${dll_ext}" \
    "monitor shim, staged (final sweep)" || true
else
  verify_fresh_artifact \
    "build/lib/librepro_monitor_shim.${dll_ext}" \
    "monitor shim (final sweep)" || true
fi
abort_if_failed

echo "build_apps: OK — every entrypoint in apps/entrypoints.txt, the DSL runtime library, and the monitor shim were rebuilt by this run."
