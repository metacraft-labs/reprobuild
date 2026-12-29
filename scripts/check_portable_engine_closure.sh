#!/usr/bin/env bash
# Refuse a Linux-only module in the engine's macOS or Windows closure.
#
#   bash scripts/check_portable_engine_closure.sh              # the gate
#   bash scripts/check_portable_engine_closure.sh --os=macosx  # one target
#
# WHAT IT GUARDS. `apps/repro/repro.nim` is ONE source tree built for
# three operating systems. A library whose modules bind Linux-only headers
# -- `repro_addon/linux_fs.nim` imports `<sys/vfs.h>` and issues the btrfs
# subvolume ioctls -- type-checks on every platform, because a
# `{.importc, header.}` binding is not resolved until the C compiler sees
# it. So `nim check` is green, every Linux test passes, the Linux CI job is
# green, and the breakage appears only when somebody compiles for macOS or
# Windows:
#
#     @prepro_addon@slinux_fs.nim.c:9:10: fatal error:
#       'sys/vfs.h' file not found
#
# THE INCIDENT. `ace9462f32` ("isolate Linux add-on imports from portable
# dispatch") put the add-on imports in `repro_cli_support/infra.nim` behind
# `when defined(linux)` and recorded in its own message that
# "Windows-target generated C now excludes the Linux add-on closure" --
# checked by hand, at that commit, and nowhere again. `63757c8dd8`, the
# next day, added `import repro_addon/addon_apply` to
# `repro_cli_support/deploy_agent.nim`, which is in the same image. The
# add-on closure was back, 24 generated C files of it, and the first thing
# to notice was a Mac that could not run `home-switch` at all, several pins
# downstream of the commit that broke it.
#
# A hand check that is not a gate protects exactly one commit. This is the
# gate.
#
# HOW. Nim will generate C for a foreign target on any host: it is the C
# compiler, not Nim, that needs the target's headers. `--compileOnly`
# stops before that compiler runs, so a Linux box can answer the question
# this gate asks -- WHICH NIM MODULES does the macOS engine compile -- for
# both non-Linux targets, in the Linux lint job, on every commit. It is
# therefore a strictly WIDER check than a macOS build would be, and it
# needs no macOS runner. It is NOT a substitute for one: it proves the
# Linux-only closure is absent, not that the result links or runs. Build
# the real thing on a Mac before moving a pin.
#
# SCOPE, and what it does not cover. The engine entry point only, not all
# of `apps/entrypoints.txt`: the engine carries every CLI surface, so it is
# the image that reaches the most code and the one that broke, and the
# others are subsets of its library set. About a minute.
#
# Both non-Linux targets. `--os:windows` from a Linux host needs
# `config.nims` to join its `--path` entries with the HOST separator -- in
# NimScript `std/os` follows the target, and until it did the compile died at
# `apps/repro/repro.nim(58, 8) Error: cannot open file: repro_cli_support`
# before any module was resolved (measured on reprobuild `5294fe2fdd`), so
# this gate ran for macOS only. Two Windows-only breaks then reached
# `agents` with it green: `269fd0da9b` read a process stream without
# importing std/streams (a Nim error this codegen now reports), and
# `5dfbf471d3` called POSIX `realpath` (a C error no codegen reports).
#
# THE OTHER WINDOWS APPS. "The others are subsets of its library set" does
# not hold for the cargo edge: `repro-rustc-wrapper`, `repro-rustc-launcher`
# and `repro-cargo-shim` compile `repro_cargo_edge`'s run and plan modules,
# which the engine does not import. `4e5e84b4bd` bound a build script's exit status only under
# `when defined(posix)` and read it below the `when`, so the wrapper did
# not compile for Windows, every Windows build of `agents` failed at
# `scripts/build_apps.sh`, and this gate stayed green. So those
# apps get a `nim check --os:windows` with their own flags from
# apps/entrypoints.txt: a Nim-level check (an undeclared name, a missing
# import), about half a minute for both, not the closure or C stages
# above. A Windows check of every entry point, not only these, is still
# missing.
#
# THE WINDOWS C STAGE. For the second class, the generated Windows C is
# also compiled, syntax only, by a MinGW-w64 gcc
# (scripts/check_windows_generated_c.py): MinGW's headers are what reject a
# POSIX binding, and they are the headers the real Windows build uses. The
# compiler is the dev shell's REPRO_WINDOWS_CC; outside the shell the gate
# refuses rather than skipping the stage. About fifteen seconds.
#
# THE MACOS C STAGE. No macOS headers here, but one class of macOS-only C
# error needs none: Nim's `uint` and C's `size_t` are one type on 64-bit
# Linux and two on macOS, so a `size_t *` parameter declared as `var uint`
# fails only there. scripts/check_macos_generated_c.py gives the integer
# types their macOS definitions and compiles the generated C, syntax only,
# with the dev shell's C compiler ($CC, else `cc`).
set -euo pipefail

cd -- "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

# The entry point whose closure is checked, and the module that MUST be in
# it. The sentinel is the positive control: it is the module whose
# unguarded import caused the incident above, so if it ever leaves the
# engine's closure this gate has lost its subject and must say so rather
# than pass on an empty or unread dependency list.
readonly ENTRY_POINT='apps/repro/repro.nim'
readonly SENTINEL='libs/repro_cli_support/src/repro_cli_support/deploy_agent.nim'

# The generated file the macOS C stage must have read: repro_peer_cache/tls.nim
# calls C functions that take a `size_t *`. Nim writes `/` as `@s`.
readonly MACOS_C_SENTINEL='repro_peer_cache@stls.nim.c'

# Linux-only source roots, each with the reason it cannot cross. Add a row
# when a library grows a Linux-only binding; do not add one to silence a
# failure -- the failure means a portable caller imported it unguarded,
# and the fix is `when defined(linux):` at that import, as
# `repro_cli_support/infra.nim` and `.../deploy_agent.nim` both do.
# Entry points outside the engine's library set, by their name in
# apps/entrypoints.txt (see THE OTHER WINDOWS APPS above).
readonly WINDOWS_CHECKED_APPS=(repro-rustc-wrapper repro-rustc-launcher repro-cargo-shim)

readonly LINUX_ONLY_ROOTS=(
  'libs/repro_addon/:ReproOS add-on mode: statfs(2) and the btrfs subvolume ioctls via <sys/vfs.h> (repro_addon/linux_fs.nim), plus the dpkg ownership ledger'
)

targets=(macosx windows)
if [[ $# -gt 0 ]]; then
  case "$1" in
    --os=*) targets=("${1#--os=}") ;;
    *) printf 'check_portable_engine_closure: unknown argument: %s\n' "$1" >&2
       exit 2 ;;
  esac
fi

# Same source-path resolver the app build and the `nim check` sweep use;
# without it a sibling package does not resolve when its checkout is absent
# and the dev shell supplies it from the Nix store. See
# scripts/check_nim_sources.sh.
# shellcheck source=scripts/source_paths.sh
source scripts/source_paths.sh
CLI_SPEC_SRC="$(resolve_cli_spec_src)"
ENTRYPOINTS_SRC="$(resolve_entrypoints_src)"
EXEC_PROTOCOLS_SRC="$(resolve_exec_protocols_src)"
CONFUTILS_SRC="$(resolve_confutils_src)"
BEARSSL_SRC="$(resolve_bearssl_src)"
export CLI_SPEC_SRC ENTRYPOINTS_SRC EXEC_PROTOCOLS_SRC CONFUTILS_SRC BEARSSL_SRC

mkdir -p build/nimcache

# Serial, not concurrent like the `nim check` sweep: each codegen peaks
# near 3 GiB, and two targets at once have no deadline worth 6 GiB of a
# lint job's headroom.
failures=()
for target in "${targets[@]}"; do
  cache="build/nimcache/portable-closure-${target}"
  log="${cache}.log"
  rm -rf "${cache}"
  mkdir -p "${cache}"
  printf 'check_portable_engine_closure: generating %s sources for --os:%s\n' \
    "${ENTRY_POINT}" "${target}"
  # The defines are the engine's own, from apps/entrypoints.txt: the
  # closure depends on them (`--define:ssl` compiles in the TLS paths), so
  # a check without them would examine a different program.
  # `--genScript:on` is what writes the `.deps` file this gate reads (and
  # implies `--compileOnly`); `--genDeps` is a deprecated alias for it.
  if ! nim c --compileOnly --noLinking:on --genScript:on \
       --os:"${target}" \
       --define:ssl --define:reproVendoredHash \
       --nimcache:"${cache}" \
       "${ENTRY_POINT}" >"${log}" 2>&1; then
    tail -40 "${log}" >&2
    failures+=("--os:${target}: nim could not generate sources (full log: ${log})")
    continue
  fi

  deps="${cache}/$(basename "${ENTRY_POINT}" .nim).deps"
  if [[ ! -s "${deps}" ]]; then
    failures+=("--os:${target}: no dependency list at ${deps}; --genDeps wrote nothing, so this target was NOT checked")
    continue
  fi

  # The control, before the verdict: a dependency list that does not name
  # the sentinel is not evidence of a clean closure.
  if ! grep -qF "${SENTINEL}" "${deps}"; then
    failures+=("--os:${target}: ${SENTINEL} is absent from ${deps}, so this gate no longer has its subject; re-aim it before trusting a pass")
    continue
  fi

  for row in "${LINUX_ONLY_ROOTS[@]}"; do
    root="${row%%:*}"
    reason="${row#*:}"
    # Count, then list: the diagnostic names the modules, because "the
    # add-on closure is back" is not actionable and "these four modules
    # are, reached from this import" is.
    mapfile -t offenders < <(grep -F "/${root}" "${deps}" | sed "s|^$PWD/||" | LC_ALL=C sort)
    if (( ${#offenders[@]} )); then
      printf 'check_portable_engine_closure: %s compiles %d module(s) from %s for --os:%s\n' \
        "${ENTRY_POINT}" "${#offenders[@]}" "${root}" "${target}" >&2
      printf '  %s\n' "${offenders[@]}" >&2
      printf '  %s is Linux-only: %s\n' "${root}" "${reason}" >&2
      printf '  Put the import behind `when defined(linux):` at the call site, as\n' >&2
      printf '  repro_cli_support/infra.nim and .../deploy_agent.nim do, and keep the\n' >&2
      printf '  branch that uses it inside the same `when`.\n' >&2
      failures+=("--os:${target}: ${#offenders[@]} module(s) from ${root} in the portable engine")
    fi
  done

  # The C stages, after the closure verdict: a Linux-only module would fail
  # here too, but less legibly than the diagnostic above.
  if [[ "${target}" == macosx ]]; then
    printf 'check_portable_engine_closure: checking the --os:macosx C for pointer types\n'
    if ! python3 ./scripts/check_macos_generated_c.py "${cache}" "${CC:-cc}" \
         "${MACOS_C_SENTINEL}"; then
      failures+=("--os:macosx: the generated C passes a pointer of a type that macOS rejects, or could not be checked; see the diagnostics above")
    fi
  fi
  if [[ "${target}" == windows ]]; then
    if [[ -z "${REPRO_WINDOWS_CC:-}" || ! -x "${REPRO_WINDOWS_CC}" ]]; then
      if [[ -n "${REPRO_WINDOWS_CC:-}" && "${REPRO_WINDOWS_CC}" == /nix/store/* && ! -e "${REPRO_WINDOWS_CC}" ]]; then
        failures+=("--os:windows: REPRO_WINDOWS_CC ('${REPRO_WINDOWS_CC}') names a store path that no longer exists, so the generated C was NOT compiled: the Nix garbage collector removed it after this shell was entered. Enter the shell through a profile (\`nix develop --profile <path>\`, as scripts/pre_commit_lint.sh does) so its closure is rooted")
      else
        failures+=("--os:windows: REPRO_WINDOWS_CC ('${REPRO_WINDOWS_CC:-}') is not an executable MinGW-w64 gcc, so the generated C was NOT compiled; run inside the dev shell (\`nix develop\`), which provides it")
      fi
      continue
    fi
    printf 'check_portable_engine_closure: compiling the --os:windows C with %s\n' \
      "${REPRO_WINDOWS_CC}"
    if ! python3 ./scripts/check_windows_generated_c.py "${cache}" "${REPRO_WINDOWS_CC}"; then
      failures+=("--os:windows: the generated C does not compile with MinGW-w64; see the diagnostics above")
    fi
  fi
done

for target in "${targets[@]}"; do
  [[ "${target}" == windows ]] || continue
  for app in "${WINDOWS_CHECKED_APPS[@]}"; do
    # The row is `<name> <path> <flags...>`; the flags are the app's own,
    # so the check sees the program the release build compiles.
    row="$(awk -v n="${app}" '$1 == n { $1 = ""; sub(/^ /, ""); print; exit }' apps/entrypoints.txt)"
    if [[ -z "${row}" ]]; then
      failures+=("--os:windows: ${app} is not in apps/entrypoints.txt, so it was NOT checked; re-aim WINDOWS_CHECKED_APPS")
      continue
    fi
    read -r -a argv <<<"${row}"
    printf 'check_portable_engine_closure: nim check --os:windows %s\n' "${argv[0]}"
    log="build/nimcache/portable-check-windows-${app}.log"
    if ! nim check --hints:off --os:windows "${argv[@]:1}" "${argv[0]}" \
         >"${log}" 2>&1; then
      grep -E 'Error:' "${log}" | tail -20 >&2 || tail -40 "${log}" >&2
      failures+=("--os:windows: ${argv[0]} does not compile (full log: ${log})")
    fi
  done
done

if (( ${#failures[@]} )); then
  printf 'check_portable_engine_closure: FAILED\n' >&2
  printf '  %s\n' "${failures[@]}" >&2
  exit 1
fi
printf 'check_portable_engine_closure: %s compiles no Linux-only module for %s.\n' \
  "${ENTRY_POINT}" "${targets[*]}"
if [[ " ${targets[*]} " == *" windows "* ]]; then
  printf 'check_portable_engine_closure: %s type-check for --os:windows.\n' \
    "${WINDOWS_CHECKED_APPS[*]}"
fi
