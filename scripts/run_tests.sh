#!/usr/bin/env bash
set -euo pipefail
# Bootstrap-And-Self-Build B5: the legacy shell loop is compressed to
# project-DSL graph steps. ``.#apps`` builds binaries, ``.#test-helpers``
# builds helpers, and ``.#test-builds`` compiles every test with the HCR
# flags baked into the edges. The runquota sibling build and final test runner
# stay shell-shaped until typed-tool resolver coverage reaches those helpers.
mkdir -p build build/nimcache test-logs
# Protocol evidence describes one execution, never a reusable build artifact.
# test-logs/suite-finished.json is the end-of-script marker written just
# before the final exit (see write_suite_finished_marker); a previous run's
# copy must never vouch for this one, so it goes before anything is built.
rm -rf test-logs/results test-logs/parallel-run.json test-logs/suite-finished.json
mkdir -p test-logs/results
repo_root="$(pwd -P)"
# Two variables an agent or operator shell may carry, and which the suite must
# not inherit. GIT_OPTIONAL_LOCKS=0 stops a plain `git status` writing the
# index, which tests rely on it doing. REPROBUILD_PACKAGES_ROOT replaces the
# whole catalog search, at recipe compile time too, so a test's fixture catalog
# is never reached; a test that needs one sets it for itself.
unset GIT_OPTIONAL_LOCKS REPROBUILD_PACKAGES_ROOT
# Keep large suite scratch off /tmp and outside the checkout; some tests build
# "outside workspace" fixtures and scan ancestors for repo markers.
cache_home="${XDG_CACHE_HOME:-${HOME:-}/.cache}"
[[ -n "${cache_home}" && "${cache_home}" != "/.cache" ]] || cache_home="${repo_root}/../.cache"
test_tmp_parent="${REPROBUILD_TEST_TMPDIR:-${cache_home}/reprobuild-test-tmp}"
[[ -n "${test_tmp_parent}" && "${test_tmp_parent}" != "/" ]] || {
  echo "refusing unsafe REPROBUILD_TEST_TMPDIR: ${test_tmp_parent}" >&2
  exit 1
}
test_tmp_parent="$(mkdir -p "${test_tmp_parent}" && cd "${test_tmp_parent}" && pwd -P)"
if [[ "${test_tmp_parent}" == "${repo_root}" || "${test_tmp_parent}" == "${repo_root}"/* ]]; then
  echo "refusing REPROBUILD_TEST_TMPDIR inside checkout: ${test_tmp_parent}" >&2
  exit 1
fi
# The scratch slot is per-CHECKOUT, not one shared name. It used to be
# ".../current" for every run, and the next line deletes it unconditionally:
# two concurrent runs — the normal state on this host — therefore raced, the
# second run's startup deleting the first run's live TMPDIR out from under an
# in-flight compiler. That other sessions already work around this by hand is
# visible in the parent directory itself, whose siblings (exclmeasure, iso,
# mut, n2-run, ...) are hand-set REPROBUILD_TEST_TMPDIR values.
#
# Keyed on a checksum of the absolute checkout path rather than its basename:
# the slot has to stay SHORT because a unix socket bound under TMPDIR must fit
# sun_path — 104 bytes on macOS, 108 on Linux, the terminating NUL included,
# and only 92 on macOS where Nim's std/net binds or dials the path — and two
# worktrees can share a basename anyway. The result is ~50 characters against
# the old 47. That leaves a fixture only ~40 bytes for its own nesting and
# socket name on macOS, which is NOT enough for every fixture (the engine
# RunQuota fixtures measured 105), so the slot length is not what keeps a
# socket bindable: a fixture binding a RunQuota endpoint under its own scratch
# root must take it from repro_test_support.runquotaRendezvousDir, which moves
# the endpoint to a short private directory when the root would overflow.
# The `rm -rf` is kept — every run still starts from empty scratch — but now
# only ever deletes the scratch of the checkout that owns it.
test_tmp_slot="$(printf '%s' "${repo_root}" | cksum | cut -d' ' -f1)"
test_tmp_root="${test_tmp_parent%/}/${test_tmp_slot}"
# Tests leave read-only trees behind on purpose (immutable store prefixes,
# install mirrors). Make the old scratch writable first, or `rm -rf` refuses
# and the run ends before it starts.
if [[ -d "${test_tmp_root}" ]]; then
  chmod -R u+w "${test_tmp_root}" 2>/dev/null || true
fi
rm -rf "${test_tmp_root}"
mkdir -p "${test_tmp_root}"
export TMPDIR="${test_tmp_root}" TMP="${test_tmp_root}" TEMP="${test_tmp_root}"
# Fence the invoking user's real home against home-resource drivers. Between
# b9d193fee and 8d8418a1e the m71 and m83 home-apply tests wrote PATH blocks
# into the real ~/.bashrc of every host that ran this suite, and passed
# (reprobuild-pm issue 2026-10-20-home-apply-tests-wrote-path-blocks-into-
# the-real-users-bashrc.md). With REPRO_TEST_HOME_FENCE set, any driver write
# inside these homes raises (libs/repro_home_resources test_home_fence.nim),
# except under the suite scratch and this checkout. Both normally live inside
# the home: the scratch is allowed through TMPDIR and REPRO_TEST_HOME_FENCE_ALLOW,
# and the checkout because many home-apply tests keep their fixture homes under
# build/test-tmp. Neither holds the user's own dotfiles. Both $HOME and the
# passwd home are fenced: code that resolves the home from the account rather
# than from $HOME must be caught as well. A fence the caller set is kept.
# The lists are read by Nim with its PathSep (';' on Windows), and under
# Git Bash / MSYS the paths must be native ones, hence fence_path.
fence_sep=":"
fence_path() { printf '%s' "$1"; }
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*)
    fence_sep=";"
    if command -v cygpath >/dev/null 2>&1; then
      fence_path() { cygpath -w "$1"; }
    fi
    ;;
esac
if [[ -z "${REPRO_TEST_HOME_FENCE:-}" ]]; then
  fence_homes=""
  [[ -n "${HOME:-}" ]] && fence_homes="$(fence_path "${HOME}")"
  account_home=""
  if command -v getent >/dev/null 2>&1; then
    account_home="$(getent passwd "$(id -un)" 2>/dev/null | cut -d: -f6 || true)"
  elif [[ "$(uname -s)" == "Darwin" ]] && command -v dscl >/dev/null 2>&1; then
    account_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null |
      awk '{print $2}' || true)"
  fi
  if [[ -n "${account_home}" ]]; then
    account_home="$(fence_path "${account_home}")"
    if [[ "${account_home}" != "${fence_homes}" ]]; then
      fence_homes="${fence_homes:+${fence_homes}${fence_sep}}${account_home}"
    fi
  fi
  if [[ -n "${fence_homes}" ]]; then
    export REPRO_TEST_HOME_FENCE="${fence_homes}"
  fi
fi
REPRO_TEST_HOME_FENCE_ALLOW="$(fence_path "${test_tmp_parent}")${fence_sep}$(fence_path "${repo_root}")${REPRO_TEST_HOME_FENCE_ALLOW:+${fence_sep}${REPRO_TEST_HOME_FENCE_ALLOW}}"
export REPRO_TEST_HOME_FENCE_ALLOW
echo "run_tests.sh: home fence REPRO_TEST_HOME_FENCE=${REPRO_TEST_HOME_FENCE:-<none>}"
# Print the mapping: a numeric slot is not self-describing, and a developer
# looking for a run's scratch should not have to re-derive the checksum.
echo "run_tests.sh: scratch TMPDIR=${test_tmp_root} (checkout ${repo_root})"
# A preload that is not our monitor shim turns every monitored edge into a
# monitor loss and the whole suite into a silent red; see the lib for the
# measurement. Removed here, before anything is built or run.
# shellcheck source=scripts/lib/foreign_preload.sh
source scripts/lib/foreign_preload.sh
foreign_preload_guard "$@"

if [[ "${REPROBUILD_TEST_WARM_REUSE:-0}" != "1" ]]; then
  rm -rf build/test-bin
fi
mkdir -p build/test-bin
# shellcheck source=scripts/source_paths.sh
source scripts/source_paths.sh
# shellcheck source=scripts/monitor_shim_probe.sh
source scripts/monitor_shim_probe.sh
# shellcheck source=scripts/test_parallelism.sh
source scripts/test_parallelism.sh
# REFUSE OUTSIDE THE DEV SHELL, and refuse on the thing that actually differs.
#
# Run from a shell that never entered this repository's dev shell, this script
# used to proceed. It resolved a DIFFERENT compiler and announced it as a pass --
#   check_toolchain_dlopen: ok (/nix/store/...-nim-wrapper-2.2.4/bin/nim ...)
# where the dev shell supplies the CodeTracer Nim fork -- and then died several
# minutes later on
#   repro build: error: Failed to connect or spawn reprobuild-nix-daemon
# which names the daemon, an area with its own open defects, rather than the
# shell. Measured 2026-09-22: eight wasted minutes and a misdirected debugging
# lead.
#
# The check is on the RESOLVED COMPILER, deliberately, because the obvious
# alternatives are vacuous here:
#   * IN_NIX_SHELL is `impure` in BOTH shells on this host -- it discriminates
#     nothing, and a check that cannot fail is worse than none;
#   * BEARSSL_SRC is unset outside the dev shell, but lines below already
#     scavenge one out of /nix/store, so it is not load-bearing either.
# The compiler is what the suite's whole toolchain premise rests on, so that is
# what gets asserted.
#
# Windows DIY has no Nix dev shell and supplies its own toolchain, so the
# requirement is scoped to the platforms where the flake provides one.
# REPROBUILD_SKIP_DEV_SHELL_CHECK=1 is the documented escape for a deliberately
# different toolchain; it is not a way to silence a mistake.
#
# The remedy it prints is the repository's own entry point, `repro exec`,
# which activates exactly the dev environment `repro.nim`'s `devEnv:` declares
# (its own develop set of sibling overrides, not every same-named sibling a
# generic flake-override plugin would substitute). The language-convention
# toolchains are the opt-in `test-toolchains` activity, which is why the hint
# names it: without it those cases skip rather than fail.
repro_dev_env_hint() {
  printf '  Run it through the repository'"'"'s dev environment:\n' >&2
  printf '      repro exec -- just test\n' >&2
  printf '  or, with the language-convention toolchains (Go, Rust, .NET, ...):\n' >&2
  printf '      repro exec --activity=test-toolchains -- just test\n' >&2
  printf '  (`./build/bin/repro` after `just bootstrap` if the installed repro lags.)\n' >&2
}
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|Windows_NT) ;;
  *)
    if [[ "${REPROBUILD_SKIP_DEV_SHELL_CHECK:-0}" != "1" ]]; then
      resolved_nim="$(command -v nim 2>/dev/null || true)"
      if [[ -z "${resolved_nim}" ]]; then
        printf 'run_tests.sh: refusing: no `nim` on PATH.\n' >&2
        printf '  This suite needs the CodeTracer Nim fork from the dev environment.\n' >&2
        repro_dev_env_hint
        printf '  To override: REPROBUILD_SKIP_DEV_SHELL_CHECK=1\n' >&2
        exit 1
      fi
      resolved_nim_real="$(readlink -f "${resolved_nim}" 2>/dev/null || printf '%s' "${resolved_nim}")"
      if [[ "${resolved_nim_real}" != *nim-fork* ]]; then
        printf 'run_tests.sh: refusing: `nim` is not the CodeTracer fork.\n' >&2
        printf '  resolved: %s\n' "${resolved_nim_real}" >&2
        printf '  version:  %s\n' "$("${resolved_nim}" --version 2>/dev/null | head -1)" >&2
        printf '  The suite is built and asserted against the fork; a stock Nim\n' >&2
        printf '  compiles a different program.\n' >&2
        repro_dev_env_hint
        printf '  To override: REPROBUILD_SKIP_DEV_SHELL_CHECK=1\n' >&2
        exit 1
      fi
    fi
    ;;
esac

# Test runs exercise user-facing CLI latency gates, so the app bootstrap and
# graph-owned app rebuilds must use optimized binaries by default. Developers
# can still opt into debug apps explicitly with REPROBUILD_BUILD_MODE=debug.
export REPROBUILD_BUILD_MODE="${REPROBUILD_BUILD_MODE:-release}"

# The suite tests THIS checkout, so its engine must read this checkout's
# libs/. The engine prefers an ambient REPROBUILD_SOURCE_ROOT over its own
# location, and `repro exec` run from another checkout's build exports that
# checkout's root — a whole suite run once compiled every provider against a
# different worktree's libs/ that way. Pin it; say so when it overrides one.
if [[ -n "${REPROBUILD_SOURCE_ROOT:-}" &&
      "$(cd "${REPROBUILD_SOURCE_ROOT}" 2>/dev/null && pwd -P)" != "${repo_root}" ]]; then
  echo "run_tests: REPROBUILD_SOURCE_ROOT named ${REPROBUILD_SOURCE_ROOT}; testing ${repo_root} instead" >&2
fi
export REPROBUILD_SOURCE_ROOT="${repo_root}"
# Marks a gate run. A test that needs a built `build/bin/repro` fails instead
# of skipping when this is set: step 1 below bootstraps it, so its absence in
# a gate run is a defect, not a missing optional prerequisite.
export REPROBUILD_GATE_RUN=1

# Tests must not depend on the developer's persistent action cache. Large or
# stale user-level metadata can dominate memory use in daemon-hosted cache-hit
# evidence reconstruction, so give this run a clean, reproducible cache root.
export REPROBUILD_ACTION_CACHE_ROOT="$(pwd)/build/test-action-cache"
if [[ "${REPROBUILD_TEST_WARM_REUSE:-0}" != "1" ]]; then
  rm -rf "${REPROBUILD_ACTION_CACHE_ROOT}"
fi
mkdir -p "${REPROBUILD_ACTION_CACHE_ROOT}"

# Use only dev-shell runtime libraries; never scan stale /nix/store closures.
runtime_lib_dirs=()
for candidate in ${CLINGO_LIB:-} ${ZSTD_LIB:-}; do
  if [[ -d "${candidate}" ]]; then
    runtime_lib_dirs+=("${candidate}")
  fi
done
if [[ ${#runtime_lib_dirs[@]} -gt 0 ]]; then
  runtime_lib_path="$(IFS=:; printf '%s' "${runtime_lib_dirs[*]}")"
  export DYLD_LIBRARY_PATH="${runtime_lib_path}:${DYLD_LIBRARY_PATH:-}"
  export DYLD_FALLBACK_LIBRARY_PATH="${runtime_lib_path}:${DYLD_FALLBACK_LIBRARY_PATH:-}"
  export LD_LIBRARY_PATH="${runtime_lib_path}:${LD_LIBRARY_PATH:-}"
fi
if [[ -z "${REPRO_TEST_ADAPTERS_SRC:-}" &&
      -f "../reprobuild-test-adapters/src/repro_test_adapters/test_runner.nim" ]]; then
  export REPRO_TEST_ADAPTERS_SRC="$(cd ../reprobuild-test-adapters/src && pwd)"
fi
if [[ -z "${TEST_CERTIFICATES_TOOLS_SRC:-}" &&
      -f "../test-certificates-tools/src/test_certificates.nim" ]]; then
  export TEST_CERTIFICATES_TOOLS_SRC="$(cd ../test-certificates-tools/src && pwd)"
fi
if [[ -z "${REPRO_CT_TEST_RUNNER_SRC:-}" &&
      -f "../reprobuild-ct-test-runner/libs/ct_test_runner_adapter/src/ct_test_runner_adapter.nim" ]]; then
  export REPRO_CT_TEST_RUNNER_SRC="$(cd ../reprobuild-ct-test-runner && pwd)"
fi
if [[ -z "${BEARSSL_SRC:-}" ]]; then
  BEARSSL_SRC="$(find /nix/store -maxdepth 1 -type d -name '*nim-bearssl-*' -print -quit 2>/dev/null || true)"
  if [[ -n "${BEARSSL_SRC}" ]]; then
    export BEARSSL_SRC
  fi
fi
shm_queue_src="$(resolve_shm_queue_src)"
export SHM_QUEUE_SRC="${shm_queue_src}"
CLI_SPEC_SRC="$(resolve_cli_spec_src)"
export CLI_SPEC_SRC
ENTRYPOINTS_SRC="$(resolve_entrypoints_src)"
export ENTRYPOINTS_SRC
CONFUTILS_SRC="$(resolve_confutils_src)"
export CONFUTILS_SRC

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|Windows_NT)
    exe_ext=".exe"
    ;;
  *)
    exe_ext=""
    ;;
esac

# Use an isolated daemon endpoint/state dir so auto-launched daemons do not
# leak into the developer's per-user daemon across test runs.
REPRO_TEST_DAEMON_DIR="$(mktemp -d "${TMPDIR:-/tmp}/repro-test-daemon.XXXXXX")"
export REPRO_DAEMON_STATE_DIR="${REPRO_TEST_DAEMON_DIR}/state"
mkdir -p "${REPRO_DAEMON_STATE_DIR}"
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|Windows_NT)
    export REPRO_DAEMON_ENDPOINT="\\\\.\\pipe\\repro-daemon-test-$$"
    ;;
  *)
    export REPRO_DAEMON_ENDPOINT="${REPRO_TEST_DAEMON_DIR}/d.sock"
    ;;
esac
# WHICH runquotad THE SUITE USES (POSIX). The suite uses the host's daemon when
# there is one, so its builds draw on the host's one budget instead of a
# whole budget of their own (scripts/lib/runquota_test_endpoint.sh decides and
# says why; REPRO_TEST_RUNQUOTA=auto|host|private overrides). Only where no
# host service answers does the run get a per-user endpoint directory of its
# own: on a host with no RunQuota service every `repro` adopts or starts ONE
# runquotad per user, on a well-known socket that outlives the invocation, and
# a `repro` built from the tree under test would adopt
# the developer's own daemon and, being another build, ask it to make way.
# Tests of RunQuota itself name their own endpoint either way. Under /tmp, not
# TMPDIR: the socket path must fit sun_path.
# shellcheck source=scripts/lib/runquota_test_endpoint.sh
. "${repo_root}/scripts/lib/runquota_test_endpoint.sh"
# shellcheck source=scripts/lib/test_process_memory_limit.sh
. "${repo_root}/scripts/lib/test_process_memory_limit.sh"
REPRO_TEST_RUNQUOTA_DIR=""
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*|Windows_NT)
    ;;
  *)
    repro_test_runquota_decide || exit 2
    if [[ "${REPRO_TEST_RUNQUOTA_MODE}" == private ]]; then
      REPRO_TEST_RUNQUOTA_DIR="$(mktemp -d /tmp/repro-test-rq.XXXXXX)"
      export RUNQUOTA_USER_ENDPOINT_DIR="${REPRO_TEST_RUNQUOTA_DIR}/u"
      # A private run owns its endpoint: a RUNQUOTA_SOCKET or a private
      # RUNQUOTA_ENDPOINT_SCOPE an enclosing `repro exec` published names the
      # CALLER's daemon, and that scope would hold every scratch socket a test
      # names to the owner-only rule.
      unset RUNQUOTA_SOCKET RUNQUOTA_ENDPOINT_SCOPE
    fi
    echo "run_tests: RunQuota: ${REPRO_TEST_RUNQUOTA_MODE} daemon (${REPRO_TEST_RUNQUOTA_REASON})" >&2
    ;;
esac
_repro_test_daemon_cleanup() {
  if [[ -x "build/bin/repro${exe_ext}" ]]; then
    "build/bin/repro${exe_ext}" daemon stop >/dev/null 2>&1 || true
  fi
  rm -rf "${REPRO_TEST_DAEMON_DIR}" 2>/dev/null || true
  # The run's per-user runquotad, if a test started one: stopped rather than
  # left to idle out with its directory gone.
  if [[ -n "${REPRO_TEST_RUNQUOTA_DIR}" ]]; then
    local runquota_cli="${RUNQUOTA_BIN:-$(command -v runquota || true)}"
    if [[ -n "${runquota_cli}" && -S "${RUNQUOTA_USER_ENDPOINT_DIR}/runquotad.sock" ]]; then
      RUNQUOTA_SOCKET="${RUNQUOTA_USER_ENDPOINT_DIR}/runquotad.sock" \
        RUNQUOTA_ENDPOINT_SCOPE=private "${runquota_cli}" daemon stop \
        >/dev/null 2>&1 || true
    fi
    rm -rf "${REPRO_TEST_RUNQUOTA_DIR}" 2>/dev/null || true
  fi
  # N55. This suite runs `.nim` test binaries and nothing else, so every
  # shell gate under tests/integration/ is outside it. Printed from the
  # EXIT trap so it lands whether the run passed, failed or died, and
  # LAST so it is the thing still on screen. It is a notice, never a
  # verdict — it cannot change this script's exit status. `|| true` keeps a
  # broken notice from mattering; stderr is NOT swallowed, so a broken one
  # is visible rather than silently absent. Absolute path: the trap fires
  # from whatever directory the run ended in.
  bash "${repo_root}/scripts/list_standalone_shell_gates.sh" --notice || true
}
trap _repro_test_daemon_cleanup EXIT

# Step 1 (B5): bootstrap ./build/bin/repro from nim when missing.
# Idempotent — the recipe no-ops when the binary already exists.
just bootstrap

# The loader-inertness rules for the preloaded shim: how it is linked
# (``preload_shim_link_without_rpath``) and the verdict on what came out
# (``preload_shim_search_path_findings``).
# shellcheck source=scripts/lib/preloaded_shim_loader.sh
source scripts/lib/preloaded_shim_loader.sh

# Refuse to run the suite with a published shim a preloaded library must not
# be: one with any DT_RUNPATH, or one that carries a C runtime on its search
# path. Called after EVERY step that (re)publishes ``build/lib``'s shim — the
# bootstrap below and the engine's own ``.#test-fixtures`` shim edge — so no
# build path that produces it goes unchecked. The last one is the shim the
# suite actually injects; it was never checked here before, and it is the one
# that carried a runpath to ``<checkout>/outputs/out/lib`` into every monitored
# program of the run.
require_loader_inert_monitor_shim() {
  local stage="$1" shim_to_check shim_findings
  [[ "$(uname -s)" == "Linux" ]] || return 0
  shim_to_check="build/lib/librepro_monitor_shim.so"
  [[ -f "${shim_to_check}" ]] || return 0
  if ! preload_shim_have_elf_tools; then
    echo "monitor shim (${stage}): ${shim_to_check} is present, so every monitored child in this run is preloaded with it, but patchelf and/or readelf is not on PATH and its dynamic section cannot be read. Refused rather than skipped: a shim that carries a DT_RUNPATH or a C runtime loads fine here and kills monitored programs that run on a different one. Run the suite from the dev shell, which provides both." >&2
    return 1
  fi
  shim_findings="$(preload_shim_search_path_findings "${shim_to_check}")"
  [[ -n "${shim_findings}" ]] || return 0
  echo "monitor shim (${stage}):" >&2
  preload_shim_report_search_path_findings "${shim_to_check}" "${shim_findings}"
  return 1
}

# Seed the io-monitor shim for provider compilation on warm checkouts; the
# graph-owned ``.#test-fixtures`` edge verifies the canonical artifact later.
bootstrap_monitor_shim() {
  local io_mon_src="${IO_MON_SRC:-../io-mon}"
  case "${io_mon_src}" in
    */src) io_mon_src="${io_mon_src%/src}" ;;
    *\\src) io_mon_src="${io_mon_src%\\src}" ;;
  esac
  if [[ ! -x "${io_mon_src}/scripts/build_shim.sh" ]]; then
    echo "missing io-mon shim builder at ${io_mon_src}/scripts/build_shim.sh; set IO_MON_SRC" >&2
    return 2
  fi
  # The shim must carry no DT_RUNPATH and no C runtime of its own. This is
  # the same requirement, for the same reason, as the shim build in
  # ``scripts/build_apps.sh`` — the library published here is LD_PRELOADed
  # into compilers, linkers and wrapper scripts that were built elsewhere,
  # and a dev shell's linker wrapper otherwise gives it a DT_RUNPATH (the C
  # runtime it was linked against, and stdenv's ``$out/lib``). See
  # ``preload_shim_link_without_rpath`` in
  # ``scripts/lib/preloaded_shim_loader.sh``; the refusal below, not that
  # function, is the guarantee.
  IO_MON_SHIM_OUT_DIR="$(pwd)/build/lib" \
  IO_MON_SHIM_NIMCACHE_DIR="$(pwd)/build/nimcache/io-mon-shim" \
  IO_MON_BUILD_MODE="${REPROBUILD_BUILD_MODE:-debug}" \
  SHM_QUEUE_SRC="${shm_queue_src}" \
    preload_shim_link_without_rpath \
    bash "${io_mon_src}/scripts/build_shim.sh"
}
printf 'Bootstrapping monitor shim for provider compilation\n' >&2
if [[ "${REPROBUILD_TEST_WARM_REUSE:-0}" == "1" ]] &&
    repro_monitor_shim_available "build/lib"; then
  printf 'Reusing warm monitor shim\n' >&2
else
  bootstrap_monitor_shim > test-logs/monitor-shim-bootstrap.log 2>&1 || {
    echo "monitor shim bootstrap failed; see test-logs/monitor-shim-bootstrap.log" >&2
    exit 1
  }
fi

# A build report is attributable only to the invocation that wrote it; see the
# header of the library for the failure this prevents.
# shellcheck source=scripts/lib/build_report_attribution.sh
source scripts/lib/build_report_attribution.sh

# The published shim must be observationally inert for the loader before the
# suite starts injecting it into every process a build action runs.
#
# Checked on BOTH arms above on purpose. The build arm can regress if the
# opt-out variable ever stops being honoured; the warm-reuse arm can hand the
# suite a library some earlier run left behind. Either way the artifact is
# what decides, exactly as it does in ``scripts/build_apps.sh``.
require_loader_inert_monitor_shim "bootstrap" || exit 1

# Fail fast when the Nim toolchain cannot complete a compile under the monitor
# shim. Every test that builds anything goes through a monitored provider
# compile, so a toolchain library missing from the loader search path takes the
# entire suite down; without this probe the first symptom is an opaque
# "__repro_provider_compile asFailed" hundreds of lines into the run.
bash scripts/check_toolchain_dlopen.sh build/lib

# Step 2: build sibling prerequisites that path-mode tool resolution needs.
runquotad_bin="${RUNQUOTAD_BIN:-}"
runquota_bin="${RUNQUOTA_BIN:-}"
if [[ -z "${runquotad_bin}" ]]; then
  runquotad_bin="$(command -v "runquotad${exe_ext}" 2>/dev/null || true)"
fi
if [[ -z "${runquota_bin}" ]]; then
  runquota_bin="$(command -v "runquota${exe_ext}" 2>/dev/null || true)"
fi
if [[ -x "${runquotad_bin}" && -x "${runquota_bin}" ]]; then
  runquotad_dir="$(cd "$(dirname "${runquotad_bin}")" && pwd)"
  runquota_dir="$(cd "$(dirname "${runquota_bin}")" && pwd)"
  export RUNQUOTAD_BIN="${runquotad_bin}"
  export RUNQUOTA_BIN="${runquota_bin}"
  export PATH="${runquotad_dir}:${runquota_dir}:${PATH}"
else
  runquota_src="${RUNQUOTA_SRC:-}"
  if [[ -d "../runquota" &&
        ( -z "${runquota_src}" || "${runquota_src}" == /nix/store/* ) ]]; then
    runquota_src="../runquota"
  fi
  if [[ -n "${runquota_src}" && -d "${runquota_src}" ]]; then
    runquota_src_abs="$(cd "${runquota_src}" && pwd)"
    export RUNQUOTA_SRC="${runquota_src_abs}"
    if [[ ! -x "${runquota_src_abs}/build/bin/runquotad${exe_ext}" ||
          ! -x "${runquota_src_abs}/build/bin/runquota${exe_ext}" ]]; then
      if [[ "${runquota_src_abs}" == /nix/store/* ]]; then
        echo "RUNQUOTA_SRC points to source-only Nix store path ${runquota_src_abs}; set RUNQUOTAD_BIN/RUNQUOTA_BIN or use a built runquota checkout" >&2
        exit 1
      fi
      printf 'Building prerequisite sibling: %s\n' "${runquota_src_abs}" >&2
      (cd "${runquota_src_abs}" && just build) > test-logs/runquota-build.log 2>&1 || {
        echo "runquota build failed; see test-logs/runquota-build.log" >&2
        exit 1
      }
    fi
    RUNQUOTA_BIN_ABS="$(cd "${runquota_src_abs}/build/bin" && pwd)"
    export RUNQUOTAD_BIN="${RUNQUOTA_BIN_ABS}/runquotad${exe_ext}"
    export RUNQUOTA_BIN="${RUNQUOTA_BIN_ABS}/runquota${exe_ext}"
    export PATH="${RUNQUOTA_BIN_ABS}:${PATH}"
  fi
fi

if [[ -d "../reprobuild-cmake" ]]; then
  bash scripts/build_reprobuild_cmake_prereq.sh "${exe_ext}"
fi

# RunQuota-Observation-Store M20: the SECOND test runner
# (`tools/tap-test-runner`, built on the `reprobuild-test-adapters` contract).
# `tests/integration/t_m20_second_runner_generic_layer.nim` spawns it, so it is
# an INPUT to that test rather than an output of compiling it — a run that
# rebuilt only the test would drive whatever binary happened to be on disk, and
# the test raises rather than skipping when it is absent.
#
# Rebuilt when missing OR older than any of its sources, for the reason the
# M3 fallback runner below carries the same rule: nothing else in the tree
# builds it (it is not a `repro.nim` target and not in apps/entrypoints.txt),
# so an existence-only check would let a stale binary survive every edit to
# the runner or to the adapter package it links.
tap_runner_bin="build/bin/repro_tap_test_runner${exe_ext}"
tap_runner_stale=0
if [[ ! -x "${tap_runner_bin}" ]]; then
  tap_runner_stale=1
else
  while IFS= read -r tap_src; do
    if [[ "${tap_src}" -nt "${tap_runner_bin}" ]]; then
      tap_runner_stale=1
      break
    fi
  done < <(
    find tools/tap-test-runner libs/repro_generic_test_recorder \
      libs/ct_test_interface ../reprobuild-test-adapters/src \
      -name '*.nim' 2>/dev/null
  )
fi
if [[ "${tap_runner_stale}" -eq 1 ]]; then
  printf 'Building M20 second runner: %s\n' "${tap_runner_bin}" >&2
  nim c \
    --threads:on \
    --hints:off \
    --warnings:off \
    --nimcache:build/nimcache/repro_tap_test_runner \
    --out:"${tap_runner_bin}" \
    tools/tap-test-runner/repro_tap_test_runner.nim
fi

# The runner is built once by reprobuild.test_helpers.repro_test_runner in
# the test-helpers collection below, including when another runner executes
# the suite. Its source and transitive inputs are tracked by the graph.
runner_bin="build/bin/repro_test_runner${exe_ext}"

# Step 3: build the apps, helpers, fixtures, and test binaries through the
# engine. Parallelism comes from the host's real capacity — cores AND
# available memory — rather than from the profile of the smallest CI runner;
# see scripts/test_parallelism.sh for the budget and the evidence behind it.
available_cores=$(nproc 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)
available_mem_mb="$(reprobuild_available_memory_mb)"
# Remember whether the build parallelism is ours to manage. An explicit
# REPROBUILD_MAX_PARALLELISM is a statement about the whole run, so the
# execution phase below must not quietly rewrite it.
repro_parallelism_is_default=0
if [[ -z "${REPROBUILD_MAX_PARALLELISM:-}" ]]; then
  repro_parallelism_is_default=1
  export REPROBUILD_MAX_PARALLELISM="$(
    reprobuild_default_test_build_parallelism \
      "${available_cores}" "${available_mem_mb}"
  )"
fi
# The build phase consumes roughly 0.8 GB/min (measured on a CI runner:
# 46 G free at start, 22 G after 31 min) and needs at least ~30 GiB of its own
# headroom. Check it now: a full disk otherwise shows up half an hour later as
# a killed engine with no failure report.
available_disk_mb="$(reprobuild_available_disk_mb build)"
min_free_disk_mb="${REPROBUILD_TEST_MIN_FREE_DISK_MB:-30720}"
printf 'Building apps + test-helpers + test-builds via repro (%s cores, %s MiB memory available, %s MiB disk free (need %s), REPROBUILD_MAX_PARALLELISM=%s)\n' \
  "${available_cores}" "${available_mem_mb:-unknown}" \
  "${available_disk_mb:-unknown}" "${min_free_disk_mb}" \
  "${REPROBUILD_MAX_PARALLELISM}" >&2
reprobuild_require_free_disk build "${min_free_disk_mb}" || exit 1
# A cold action cache has to compile every test binary from scratch. This
# ceiling has now been raised twice by the same observation, because the graph
# keeps growing and the backstop does not: 90m cut a cold run at 969/1168, and
# 4h cut one at 989/1538 (2026-09-12, 32-core host shared with two other
# suite runs). A backstop a legitimate cold run cannot pass turns every such
# run into a false failure.
#
# The evidence for 8h: the cold run that DID complete this collection was still
# running 7h16m after its first action outcome landed, so 4h could never have
# passed it.
#
# This cannot lift a platform ceiling. GitHub-hosted jobs are killed at 6h
# regardless of what this says; there the answer is a warm cache, not a bigger
# number here.
#
# A backstop is not a budget. It bounds an UNWEDGE, so exceeding it means
# "nothing was concluded", never "the build failed" -- see the 124 arm below.
BUILD_TIMEOUT="${REPROBUILD_BUILD_TIMEOUT:-8h}"

# M3 accepts one fragment selector per invocation; loop over collections.
repro_build_collection() {
  local collection="$1"
  # Suite setup uses the local pool gate; dedicated tests cover RunQuota itself.
  local repro_exe="./build/bin/repro${exe_ext}"
  # WINDOWS: run a COPY, and do not "fix" this by naming the copy
  # `repro.exe`. `.#apps` contains the `reprobuild.apps.repro` edge, which
  # relinks `build/bin/repro.exe`, and Windows refuses to open a running
  # image for writing:
  #
  #   ld.exe: cannot open output file .../build/bin/repro.exe: Permission
  #   denied
  #
  # -- measured here, not assumed. So the driver must be a differently
  # named file, and it must not be `build/bin/repro.exe`.
  #
  # For 55 days that was fatal for a second reason: the engine decided
  # whether an image could be spawned with an internal verb by looking at
  # its FILENAME, so the copy was refused and every Windows run died in
  # the build phase with "no `repro` image to spawn it with". The engine
  # now asks the image what it IS (`runThinApp("repro")` -> the mark that
  # `runningImageIsReproCli` reads in repro_cli_support.nim), so a copy
  # under any name is accepted -- which is what makes this line workable
  # rather than a workaround for one platform.
  #
  # Exporting REPRO_PUBLIC_CLI_PATH=./build/bin/repro.exe would also get
  # past the old check, and is the WRONG fix: it points the engine's
  # self-spawn at the very file `.#apps` is relinking, so a monitored
  # action that spawns it mid-link takes the Permission denied above
  # instead. The copy is deliberately the image that runs.
  if [[ -n "${exe_ext}" ]]; then
    cp -f "./build/bin/repro${exe_ext}" "./build/bin/repro_run${exe_ext}"
    repro_exe="./build/bin/repro_run${exe_ext}"
  fi
  local build_status=0
  local report_dir="${REPRO_BUILD_REPORT_DIR_DEFAULT}"
  # Drop any report an EARLIER invocation left at these fixed paths, so that a
  # report present after the build is one THIS build wrote. A killed build
  # (the timeout below is reached often enough to matter) writes none at all,
  # and without this the leftover would be read as if it were this build's.
  # Deliberately not tolerated with ``|| true``. ``set -e`` would not help
  # here — this function is called as ``… || exit 1``, which suppresses it for
  # the whole body — so the failure is returned explicitly: a reset that could
  # not clear the directory stops the run now, with its own diagnostic, rather
  # than spending four hours to produce a report nobody can attribute.
  #
  # The status is REPRO_BUILD_REPORT_UNTRUSTED_STATUS, not a plain 1: the
  # collector below never runs, so test-logs still holds an EARLIER build's
  # archived failure report under this collection's name, and the
  # ``.#test-builds`` caller must not hand that file to
  # drop_failed_test_binaries.py.
  repro_build_report_reset "${report_dir}" \
    || return "${REPRO_BUILD_REPORT_UNTRUSTED_STATUS}"
  # ``--write-report`` keeps the full record for the CI artefact — on EVERY
  # outcome, which is why the collection below is not conditional. The FAILURE
  # report needs no flag: a failed build writes it unasked, which is the whole
  # point of the outcome-dependent persist default.
  timeout --kill-after=30s "${BUILD_TIMEOUT}" \
    "${repro_exe}" build --tool-provisioning=path --daemon=off --no-runquota \
    --write-report "${collection}" \
    || build_status=$?
  if (( build_status == 124 )); then
    # Say what this is, because it has already been misread once: a 2026-09-12
    # run cut here at 989/1538 was reported as twenty-four failed compiles,
    # and two days went into binaries that were sitting on disk, built by the
    # very run whose failures they were said to be.
    printf 'Timed out building %s after %s -- the build did NOT fail, it ran out of wall clock.\n' \
      "${collection}" "${BUILD_TIMEOUT}" >&2
    printf 'No action failed. Raise REPROBUILD_BUILD_TIMEOUT (a cold .#test-builds on a contended\n' >&2
    printf 'host has been measured past 7h) or re-run with REPROBUILD_TEST_WARM_REUSE=1.\n' >&2
  fi
  # Collect on EVERY outcome, success included, and keep this call out of any
  # conditional (tests/unit/test_build_report_attribution.py checks where it
  # sits). It used to sit under ``if (( build_status != 0 ))``, so a
  # successful build archived nothing, the next run's reset deleted the
  # report it had written, and the archive an EARLIER build left under
  # ``test-logs/build-report-<slug>.json`` kept the current name. Measured:
  # a 3,074,899,124-byte ``build-report-__test_builds.json`` dated 2026-09-12
  # was read on 2026-09-23 as the report of that day's successful
  # ``.#test-builds`` runs (reprobuild-pm
  # issues/2026-09-24-successful-build-report-never-archived.md). The
  # collector now removes the collection's earlier archives before it
  # archives this build's, so the name holds this build's report or nothing.
  #
  # Its status is non-zero only when an earlier archive could not be removed
  # or a copy failed, both already announced on stderr. On a SUCCESS it is
  # not propagated: failing a build that succeeded over a log-directory copy
  # would stop the suite for something the build did not do. On a FAILURE it
  # is, as REPRO_BUILD_REPORT_UNTRUSTED_STATUS, because the archived failure
  # report is then not known to be this build's -- an earlier one may have
  # survived under its name -- and the ``.#test-builds`` caller would
  # otherwise delete the binaries THAT build failed to produce. (A timeout
  # keeps its 124, which already stops that caller.) The cost is disk: the
  # success report of a cold ``.#test-builds`` is gigabytes, and it is now
  # copied on every run rather than only on failed ones.
  local collect_status=0
  repro_collect_build_reports "${report_dir}" "${collection}" "test-logs" \
    "${build_status}" || collect_status=$?
  if (( build_status != 0 && build_status != 124 && collect_status != 0 )); then
    return "${REPRO_BUILD_REPORT_UNTRUSTED_STATUS}"
  fi
  return "${build_status}"
}
repro_build_collection ".#apps" || exit 1
repro_build_collection ".#test-helpers" || exit 1
# M2: build canonical test fixtures, including the io-monitor shim.
repro_build_collection ".#test-fixtures" || exit 1
# ``.#test-fixtures`` rebuilt ``build/lib``'s shim through repro.nim's own
# monitor-shim edge, a second build path with its own link environment; check
# the library the suite will actually inject, not only the bootstrap's.
require_loader_inert_monitor_shim "after .#test-fixtures" || exit 1
# The Nix package of THIS tree (`nix build .#default`), which the
# installed-package gates (tests/e2e/m83/t_e2e_nix_package_compiles_profile*)
# run. Built once here instead of once per case: the build runs in the nix
# daemon, outside every case's process group, and concurrent cases waiting on
# it printed nothing until the runner killed them on its idle timeout. A
# separate collection because it can fail for reasons that say nothing about
# the rest of the suite, with its failure re-raised at the end. Linux and
# macOS, where repro.nim declares it.
package_fixtures_status=0
if [[ "$(uname -s)" == "Linux" || "$(uname -s)" == "Darwin" ]]; then
  repro_build_collection ".#test-package-fixtures" || package_fixtures_status=$?
  if (( package_fixtures_status != 0 )); then
    printf '::error:: .#test-package-fixtures failed (exit %d); running the suite, failure re-raised at the end\n' \
      "${package_fixtures_status}" >&2
  fi
fi
# A failed test COMPILE is a failed test, not a reason to run nothing. This
# used to `exit 1` here, so one broken compile cancelled every other case: one
# 22-hour run and one 7-hour run each produced no test results at all for a
# single failed action out of ~1 800. Now the failed actions' binaries are
# deleted (a copy an earlier warm run left would otherwise run as if this
# revision had built it), the rest of the suite runs, and the failure is
# re-raised at the end like the other phases'. When the script cannot tell
# which binaries are stale -- a timeout, no report attributed to this build,
# blocked actions -- it stops, as before.
#
# The failure report read below is the ARCHIVED copy in test-logs, and it is
# this build's or absent: repro_build_collection's collector removes the
# collection's earlier archives before archiving. Before it did, a failed
# build with no attributable report of its own (killed with a status other
# than 124, or dead before planning) left an EARLIER run's archive under this
# name, and the binaries of that run's failures -- not this one's -- were the
# ones deleted. Absent, drop_failed_test_binaries.py finds no usable report
# and the run stops, which is the "cannot tell" arm described above. When the
# earlier archive could NOT be removed (or the out-dir reset failed, so the
# collector never ran), repro_build_collection returns
# REPRO_BUILD_REPORT_UNTRUSTED_STATUS and the run stops without reading it.
test_builds_status=0
repro_build_collection ".#test-builds" || test_builds_status=$?
if (( test_builds_status != 0 )); then
  # 124: timed out. REPRO_BUILD_REPORT_UNTRUSTED_STATUS: the archived failure
  # report may be an earlier build's. Neither may be read for which binaries
  # to delete.
  if (( test_builds_status == 124 \
        || test_builds_status == REPRO_BUILD_REPORT_UNTRUSTED_STATUS )) \
      || ! python3 scripts/drop_failed_test_binaries.py \
      "test-logs/build-failure-report-$(repro_build_report_slug ".#test-builds").json" \
      build/test-bin; then
    exit 1
  fi
  printf '::error:: .#test-builds failed (exit %d); running every test that built, failure re-raised at the end\n' \
    "${test_builds_status}" >&2
fi
# Test-Binary-Grouping M2: `.#test-builds` compiles up to fifty test sources
# into each `t_group_*` binary. A group that did not build -- one member that
# does not compile fails its whole group -- has its members compiled singly
# here, so the failure costs time rather than the other members' coverage, and
# is reported against the member that broke it. A no-op when every group built.
# Its status is re-raised at the end like the build phase's.
group_fallback_status=0
python3 scripts/test_group_fallback.py --root . --bin-dir build/test-bin \
  --repro "./build/bin/repro${exe_ext}" || group_fallback_status=$?

REPROBUILD_BIN_ABS="$(cd build/bin && pwd)"
export PATH="${REPROBUILD_BIN_ABS}:${PATH}"

# THE TESTS DO NOT INHERIT THIS SHELL'S BINARY-CACHE ROUTE (CONTRIBUTING.md,
# "Test fixtures: the binary-cache route is the test's own"): the caller's cache variables go and the cache is switched off, for
# every test this script runs, shell tests and test binaries that do not
# import repro_test_support included (scripts/lib/test_binary_cache_route.sh
# says why both are needed). Done here, after the build phases above, which
# may use the caller's caches as any build does, and before the first test.
# A test that runs a cache of its own opts out for itself.
# shellcheck source=scripts/lib/test_binary_cache_route.sh
. "${repo_root}/scripts/lib/test_binary_cache_route.sh"
repro_test_own_binary_cache_route

# Step 4 (B5): run the Nim binaries via ct-test-runner when available or the
# M3 fallback runner, then the Python tests.
#
# WHY THE NIM PHASE IS FIRST. Both phases enumerate the same ~1500 test
# binaries through the same `--list-json`, and neither could see the other, so
# the suite paid for that enumeration twice in a single run. The runner's pass
# is not optional -- probing IS how it builds its per-case work queue -- so the
# duplicate that can be removed is the Python one. The runner now publishes
# what it probed (`--catalog-write`) and the suite inventory consumes it
# (`REPROBUILD_SUITE_INVENTORY_RUN_CATALOG`), which requires the runner to have
# run first.
#
# The import is validated, never trusted: each binary's size and mtime travel
# with its catalog rows and the inventory re-stats before reusing anything, so
# a binary that moved -- and every binary the document does not cover -- is
# probed by the inventory exactly as before. If the `ct-test-runner` branch is
# taken it writes no catalog at all and the inventory probes everything, which
# is the old behaviour and stays correct.
run_catalog="build/reprobuild-run-catalog.json"
# This run's catalog is written by this run. A leftover from an earlier one
# would be rejected binary-by-binary on size/mtime anyway, but "rejected on
# every entry" and "never present" read very differently in a log.
rm -f "${run_catalog}"

# D6 per-test timeout plus an outer wall-clock backstop for runner wedges.
#
# The backstop has to be longer than a healthy test phase, or it stops being a
# backstop and becomes the thing that ends every run. At 4h it was: a full
# local run on 2026-09-24 (10,432 cases, 8 threads, host load ~100) needed
# 8h17m for its test phase, and an earlier run with the 4h default was
# SIGTERM'd after 1,187 of 10,070 planned cases -- every later case reported
# as never run, whatever it would have done. Per-case wedges are already
# bounded by --test-timeout's hard ceiling below (4x, i.e. 2h), so this
# outer limit only has to catch the runner itself wedging; 24h is ~3x the
# measured phase, leaving room for a slower or busier host.
RUNNER_TIMEOUT="${REPROBUILD_RUNNER_TIMEOUT:-24h}"
# ``--test-timeout`` is a *no-progress* deadline: the runner kills a case only
# after it has produced no output AND its process group has consumed no
# measurable CPU for N seconds. (Output alone was the old rule; it read CPU
# starvation under parallelism as a hang and manufactured false failures.) The
# runner also enforces a hard ceiling of AbsoluteTimeoutMultiplier (4) times
# that value -- see drainAndWaitWithTimeout in
# tools/test-runner/repro_test_runner.nim -- which is what actually stops a
# livelock, since a spinner satisfies the CPU signal forever. So this number
# sets a per-binary wall-clock ceiling of 4x, not of 1x.
#
# At the previous 600 that ceiling was 40 minutes, and the slowest binary in
# the suite needs far longer than that: test-logs/parallel-run.json (a full
# 8-thread run, 6828 cases) records t_e2e_codetracer_in_place_project_file at
# 4861s of case time -- about 81 minutes -- with eleven of the suite's twenty
# five slowest cases inside that one binary. A 40-minute ceiling kills it
# every time, so the first execution phase that ever completes would report a
# timeout rather than a result.
#
# 1800 gives a 2h ceiling, which clears the measured 81 minutes with margin
# and still sits inside RUNNER_TIMEOUT above. It also matches the value the
# runner's own documentation already assumes for the per-test timeout
# (repro_test_runner.nim:531); 600 was a drift away from that intent.
TEST_TIMEOUT="${REPROBUILD_TEST_TIMEOUT:-1800}"

# Execution-phase budget. Concurrency here is multiplicative — a test process
# routinely spawns a nested ``repro build`` — so the host budget is SPLIT
# between test workers and the workers each nested build may use, rather than
# handed to either one whole. ``threads * nested`` never exceeds the budget by
# construction; see scripts/test_parallelism.sh.
#
# The old default was one worker, justified by exactly this nested-build
# concern. It is a real concern and the wrong remedy: at one worker a measured
# run completed 293 of 1183 cases in 3h57m (~16h implied), while the same
# suite at eight workers finished 1183/1183 in ~3h25m. Surrendering thirty-one
# of thirty-two cores is not how you avoid oversubscribing them.
if [[ -z "${REPROBUILD_TEST_THREADS:-}" ]]; then
  REPROBUILD_TEST_THREADS="$(
    reprobuild_default_test_threads "${available_cores}" "${available_mem_mb}"
  )"
fi
if (( repro_parallelism_is_default == 1 )); then
  # Only when the build parallelism was ours to pick. An operator who pinned
  # REPROBUILD_MAX_PARALLELISM meant it for the whole run.
  export REPROBUILD_MAX_PARALLELISM="$(
    reprobuild_default_nested_build_parallelism \
      "${available_cores}" "${available_mem_mb}"
  )"
  # The runner's exclusive phase runs one case at a time with no worker pool,
  # so the per-worker share above is the wrong number for it; it gets the
  # undivided budget instead. Exported under the same guard and for the same
  # reason: a hand-pinned REPROBUILD_MAX_PARALLELISM covers the whole run, and
  # the runner leaves the exclusive phase alone when this is absent.
  export REPROBUILD_EXCLUSIVE_MAX_PARALLELISM="$(
    reprobuild_default_exclusive_build_parallelism \
      "${available_cores}" "${available_mem_mb}"
  )"
fi
printf 'Executing tests with %s worker(s); nested builds get REPROBUILD_MAX_PARALLELISM=%s (exclusive phase: %s)\n' \
  "${REPROBUILD_TEST_THREADS}" "${REPROBUILD_MAX_PARALLELISM}" \
  "${REPROBUILD_EXCLUSIVE_MAX_PARALLELISM:-${REPROBUILD_MAX_PARALLELISM}}" >&2

# Runner selection. Read this together with the note below before assuming a
# `ct-test` on PATH belongs in it.
#
# THIS LOOKUP RESOLVES AN EXECUTOR, NOT A CATALOG. Both branches below hand
# their program a directory of ALREADY COMPILED test binaries and ask it to run
# them. Note that they do NOT agree on the argv, and it is worth knowing which
# one you are reading: the `ct-test-runner` branch passes a `run` verb, while
# the `repro_test_runner` fallback — the branch that is actually taken in this
# workspace, because `command -v ct-test-runner` is nonzero in the dev shell —
# passes no verb at all. `repro_test_runner run …` is in fact an error
# ("unexpected positional: run"). So "the runner protocol" is really two
# closely related ones, and a claim about the verb is only ever about one of
# them.
#
# CodeTracer's canonical `ct test` surface — which the dev shell does provide,
# as `ct-test` — is a different contract from both, and the difference that
# actually decides the question is not the spelling:
#
#   1. input:  `--workspace <source tree>`, not `--bin-dir <compiled dir>`.
#      This one is structural: there is no argv translation, because the two
#      programs are given different KINDS of thing.
#   2. ability: its Nim provider declares `canRunProject/File/Single = false`,
#      so `ct test run` over this repository dispatches every unit and
#      executes none of them, exiting 2 ("no test ran at all"). Measured, not
#      inferred: total 10138, dispatched 10138, executed 0, unrunnable 10136.
#   3. verb:   `ct-test test run …` — a subcommand, unlike either branch here.
#      Listed last because it is the weakest of the three: a verb is the kind
#      of difference a wrapper could paper over, and (2) is why one should not.
#
# So the name is not what stands between this repository and the canonical
# surface; the contract is. The surface IS consumed elsewhere — for discovery
# and per-case addressability, see `libs/ct_test_surface` and
# `tests/integration/t_ct_test_surface_case_addressability.nim`, which locate
# it with their own lookup ($CT_TEST, then `ct-test`, then `ct`) precisely
# because it must not be confused with this one. When `ct test run` gains a
# Nim provider that can execute, this block is where that lands.
# The runner executes every `t_*`/`test_*` executable in --bin-dir; it does
# not read repro_tests.nim. A cold run wiped build/test-bin above, so the
# directory holds exactly what `.#test-builds` declared. A warm run
# (REPROBUILD_TEST_WARM_REUSE=1) kept it, and with it the binaries of tests an
# earlier revision declared and this one no longer does -- which would
# otherwise keep running, from stale bytes, and be counted. Reconcile the
# directory with this revision's declaration before the runner walks it. Run on
# both arms: on a cold run it is a no-op, and a no-op that is exercised is one
# that is known to work.
python3 scripts/prune_undeclared_test_binaries.py --root . --bin-dir build/test-bin >&2
ct_test_runner="${CT_TEST_RUNNER:-}"
if [[ -z "${ct_test_runner}" ]]; then
  ct_test_runner="$(command -v "ct-test-runner${exe_ext}" 2>/dev/null || true)"
fi
#
# The Nim phase's status is CAPTURED rather than allowed to abort the script.
# It used to be the last thing that ran, so `set -e` killing the script here
# cost nothing; now the Python phase is downstream of it, and the same rule
# that already applies to a failing Python module applies to a failing runner:
# a real failure must not also delete the measurement of everything after it.
# The status is re-raised at the very end, so the run still fails.
nim_phase_status=0
if [[ -n "${ct_test_runner}" && -x "${ct_test_runner}" ]]; then
  printf 'Using ct-test-runner: %s (overall timeout %s)\n' \
    "${ct_test_runner}" "${RUNNER_TIMEOUT}" >&2
  # No `--catalog-write`: this is a different program with a different CLI.
  # The inventory below therefore probes for itself on this branch, exactly
  # as it did before the runner learned to publish.
  # The subshell scopes the per-process memory limit to the test phase: a
  # runaway case dies of its own failed allocation, not of the host's OOM killer.
  ( repro_test_apply_process_data_limit || exit $?
    exec timeout --kill-after=30s "${RUNNER_TIMEOUT}" "${ct_test_runner}" run \
      --bin-dir=build/test-bin \
      --summary-json=test-logs/parallel-run.json \
      --results-dir=test-logs/results ) || nim_phase_status=$?
else
  printf 'ct-test-runner not built; falling back to M3 internal runner (overall timeout %s)\n' \
    "${RUNNER_TIMEOUT}" >&2
  # ``runner_bin`` is built unconditionally earlier in this script — the
  # binary is an input to a dozen tests, not just this fallback path, so it
  # cannot be built here without leaving those tests running a stale one on
  # every host that has ct-test-runner.
  #
  # ``--catalog-write`` costs this run nothing: the probe it records has
  # already happened by the time the file is written, and the file is written
  # before the first case executes, so even a runner that later wedges or is
  # cut by RUNNER_TIMEOUT still leaves the inventory a usable catalog.
  ( repro_test_apply_process_data_limit || exit $?
    exec timeout --kill-after=30s "${RUNNER_TIMEOUT}" "${runner_bin}" \
      --no-build \
      --threads=${REPROBUILD_TEST_THREADS} \
      --test-timeout=${TEST_TIMEOUT} \
      --bin-dir=build/test-bin \
      --catalog-write="${run_catalog}" \
      --summary-json=test-logs/parallel-run.json \
      --results-dir=test-logs/results ) || nim_phase_status=$?
fi

# `.#test-builds` has just completed, so every test binary the checked-in
# graph declares is supposed to be on disk. The suite-inventory tests that
# read a per-binary catalog step aside with a loud reason in a partially
# built working tree; HERE a missing binary is a build defect, so tell them
# to refuse instead. Without this the same shortfall would be reported as a
# skip in the one place it must be an error.
#
# Still true after the phase reorder above, and for the same reason: the
# guarantee comes from `.#test-builds` having succeeded, not from the Python
# phase's position relative to the Nim one. Nothing between the two deletes a
# test binary.
# Only when the build really did succeed: after a failed compile the missing
# binary is already reported (above, and re-raised below), and the inventory
# must not turn that one failure into one refusal per inventory case.
if (( test_builds_status == 0 )); then
  export REPROBUILD_SUITE_INVENTORY_REQUIRE_BUILT_TREE=1
fi
# Hand the inventory the catalog the runner just published. Absent, stale or
# unreadable, this is a no-op and the inventory probes as before.
export REPROBUILD_SUITE_INVENTORY_RUN_CATALOG="${run_catalog}"
# A failing module must not hide the modules after it. Under `set -e` a bare
# `python3 "${test_file}"` aborted the whole script: one stale assertion in the
# fifth of eight modules meant three later modules never ran, and the suite
# reported that as a single failure rather than as "nothing after this was
# measured".
#
# Failures are collected and re-raised at the very end of this script, so the
# run still fails -- it just fails after measuring everything it can.
python_failed_modules=()
while IFS= read -r -d '' test_file; do
  if ! python3 "${test_file}"; then
    python_failed_modules+=("${test_file}")
    printf '::error:: python module FAILED: %s (continuing)\n' "${test_file}" >&2
  fi
done < <(
  # Sorted so the module order is the same on every host and in every run;
  # `find` order is filesystem-dependent, which makes "module N of M" in a
  # report mean nothing.
  find tests -type f -name 'test_*.py' -print0 | sort -z
)

# Re-raise both phases' failures. Neither is allowed to suppress the other's
# measurement, and neither is allowed to be forgotten.
suite_status=0
if (( ${#python_failed_modules[@]} > 0 )); then
  printf '\n%d python module(s) failed:\n' "${#python_failed_modules[@]}" >&2
  printf '  %s\n' "${python_failed_modules[@]}" >&2
  suite_status=1
fi
if (( nim_phase_status != 0 )); then
  printf '\nNim test phase exited %d\n' "${nim_phase_status}" >&2
  suite_status="${nim_phase_status}"
fi
if (( test_builds_status != 0 )); then
  printf '\n.#test-builds failed (exit %d); see the NOT BUILT lines above\n' \
    "${test_builds_status}" >&2
  (( suite_status != 0 )) || suite_status="${test_builds_status}"
fi
if (( group_fallback_status != 0 )); then
  printf '\nsingle-file fallback for a failed group test binary failed (exit %d); see the ::error:: lines above\n' \
    "${group_fallback_status}" >&2
  (( suite_status != 0 )) || suite_status="${group_fallback_status}"
fi
if (( package_fixtures_status != 0 )); then
  printf '\n.#test-package-fixtures failed (exit %d); see its build report above\n' \
    "${package_fixtures_status}" >&2
  (( suite_status != 0 )) || suite_status="${package_fixtures_status}"
fi

# The end-of-script marker: written only here, after the Python phase and the
# re-raise above, so its presence means this script reached its end. The
# runner's test-logs/parallel-run.json says the Nim cases reached a verdict,
# but not that the Python modules after them ran; CI's "Declare suite
# coverage" step (scripts/ci_suite_coverage.py --finished-marker) needs both
# before it calls a run a verdict on the code. Removed at the top of this
# script so a stale copy cannot count. Written to a temporary name and
# renamed, so a reader never sees half a document. Failing to write it is
# reported and does not change the exit status: the status is the gate, the
# marker is only evidence that the status is final.
json_string() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '"%s"' "${s}"
}
write_suite_finished_marker() {
  local marker="test-logs/suite-finished.json"
  local modules="" module
  for module in "${python_failed_modules[@]+"${python_failed_modules[@]}"}"; do
    modules+="${modules:+, }$(json_string "${module}")"
  done
  {
    printf '{\n'
    printf '  "schema": "reprobuild.suite-finished.v1",\n'
    printf '  "test_builds_status": %d,\n' "${test_builds_status}"
    printf '  "package_fixtures_status": %d,\n' "${package_fixtures_status}"
    printf '  "nim_phase_status": %d,\n' "${nim_phase_status}"
    printf '  "python_failed_modules": [%s],\n' "${modules}"
    printf '  "suite_status": %d\n' "${suite_status}"
    printf '}\n'
  } > "${marker}.tmp" && mv -f "${marker}.tmp" "${marker}"
}
write_suite_finished_marker \
  || printf '::warning:: could not write test-logs/suite-finished.json\n' >&2
exit "${suite_status}"
