#!/usr/bin/env bash
# cache-helper.sh — ReproOS-Generations-And-Foreign-Packages A3 P2 shell glue.
#
# Sourced (NOT executed) by the R4-R9 build-*.sh scripts. Exposes:
#
#   cache_lookup_and_substitute <entry-key-hex> <out-prefix>
#       Returns 0 if the binary cache materialised the prefix at
#       <out-prefix> (no rebuild needed). Returns 1 on miss; the
#       caller proceeds with the actual build.
#
#   cache_publish <entry-key-hex> <prefix>
#       Packages + signs + uploads <prefix> as the entry's payload.
#       Failure here is logged but does NOT abort the build (the
#       output is already on disk; cache upload is best-effort).
#
#   cache_repro_binary_cache_client_bin
#       Echoes the absolute path to the CLI binary, building it on
#       first call if missing. Other scripts can rely on the binary
#       being present after one invocation.
#
# Environment variables (read on each call):
#   REPRO_BINARY_CACHE_URL        — default http://localhost:7878
#   REPRO_BINARY_CACHE_KEY_PATH   — required for cache_publish
#   REPRO_BINARY_CACHE_CERT_PATH  — required for cache_publish
#   REPRO_LOCAL_STORE             — default ~/.local/share/repro/local-store
#   REPRO_CACHE_DRY_RUN           — when "1", cache_phase_prepare prints the
#                                    lookup result, then returns 2: no build
#                                    product was produced. Use cache_lookup
#                                    directly for lookup-only diagnostics.
#   REPRO_CACHE_DISABLE           — when "1", "true" or "yes" (case and
#                                    surrounding whitespace ignored),
#                                    lookups are forced to miss and
#                                    publishes are no-ops. Any other value,
#                                    including "0", leaves both on. Useful
#                                    for smoke-testing the build path.
#
# Environment values in the key: cache_phase_prepare enters into the cache
# key the value of each variable that cache_build_env_flags names: the
# variables in CACHE_BUILD_ENV_VARS, the exported variables that
# CACHE_BUILD_ENV_PATTERNS matches and each --env=<NAME> the phase passes.
# No other variable is in the key, even one the build reads.

# Resolve the repo root from the sourcing script's $BASH_SOURCE.
_cache_helper_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_cache_repo_root="$(cd "${_cache_helper_dir}/../../.." && pwd)"

cache_repro_binary_cache_client_bin() {
  local bin="${_cache_repo_root}/build/test-bin/repro_binary_cache_client_cli.exe"
  if [[ ! -x "$bin" && ! -f "$bin" ]]; then
    bin="${_cache_repo_root}/build/test-bin/repro_binary_cache_client_cli"
  fi
  if [[ ! -x "$bin" && ! -f "$bin" ]]; then
    printf 'cache-helper.sh: CLI binary missing; build it with:\n' >&2
    printf '  nim c -o:build/test-bin/repro_binary_cache_client_cli.exe \\\n' >&2
    printf '    libs/repro_binary_cache_client/tests/repro_binary_cache_client_cli.nim\n' >&2
    return 1
  fi
  printf '%s\n' "$bin"
}

# --- internal: sha256 of a file path (for provider-revision derivation) ---
cache_helper_sha256_file() {
  local path="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$path" | awk '{print $NF}'
  else
    printf 'cache-helper.sh: no sha256sum/shasum/openssl on PATH\n' >&2
    return 1
  fi
}
export -f cache_helper_sha256_file

# --- internal: sha256 of standard input ---
cache_helper_sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 | awk '{print $NF}'
  else
    printf 'cache-helper.sh: no sha256sum/shasum/openssl on PATH\n' >&2
    return 1
  fi
}

# --- internal: is REPRO_CACHE_DISABLE set? ---
# Mirrors ``binaryCacheDisabled`` in
# libs/repro_binary_cache_client/src/repro_binary_cache_client/caches_config.nim,
# the one reading every in-process path uses; this shell helper cannot call
# it, so it repeats it. Keep the two identical:
# libs/repro_binary_cache_client/tests/t_repro_cache_disable_has_one_reading.nim
# checks that they agree.
cache_helper_disabled() {
  local value="${REPRO_CACHE_DISABLE:-}"
  # Strip surrounding whitespace, then fold ASCII case.
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  value="$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')"
  case "$value" in
    1|true|yes) return 0 ;;
    *) return 1 ;;
  esac
}

cache_lookup_and_substitute() {
  local hex="$1" outPrefix="$2"
  if cache_helper_disabled; then
    return 1
  fi
  local bin
  bin="$(cache_repro_binary_cache_client_bin)" || return 1
  if "$bin" substitute "$hex" "$outPrefix" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

cache_publish() {
  local hex="$1"; shift
  local prefix="$1"; shift
  if cache_helper_disabled; then
    return 0
  fi
  if [[ -z "${REPRO_BINARY_CACHE_KEY_PATH:-}" ||
        -z "${REPRO_BINARY_CACHE_CERT_PATH:-}" ]]; then
    printf '[cache] publish skipped (key/cert env vars not set)\n' >&2
    return 0
  fi
  local bin
  bin="$(cache_repro_binary_cache_client_bin)" || return 1
  # Remaining args are forwarded as identity flags (--package-name=...,
  # --dep=..., --option=key=val, etc.); the caller threads in the same
  # values it used to compute <hex>.
  if "$bin" publish "$hex" "$prefix" "$@"; then
    return 0
  else
    printf '[cache] publish failed for %s\n' "$hex" >&2
    return 1
  fi
}

# Diagnostic: print "hit" / "miss" without touching the local store.
cache_lookup() {
  local hex="$1"
  local bin
  bin="$(cache_repro_binary_cache_client_bin)" || return 1
  "$bin" lookup "$hex"
}

# ---------------------------------------------------------------------------
# Higher-level helpers used by the R4-R9 build-*.sh scripts.
# ---------------------------------------------------------------------------

# cache_derive_key <identity-flag>...
#
# Echoes the derived 64-char entry-key hex to stdout. Returns the
# CLI's exit code so the caller can detect a malformed flag block.
cache_derive_key() {
  local bin
  bin="$(cache_repro_binary_cache_client_bin)" || return 1
  "$bin" derive-key "$@"
}

# cache_provider_revision <build-script-path> [<input-file>...]
#
# Echoes the provider revision of a phase: the sha256 of a manifest that
# names the build script's sha256 and then, in the order given, the
# basename and sha256 of every recipe file the build consumes (a patch it
# applies, a vendored archive it unpacks, a helper script it runs). An edit
# to any of them flips the key, not only an edit to the script. Basenames,
# not paths: the revision names content, so two checkouts of one tree at
# different paths derive the same key. A missing or unreadable input is an
# error, never an omission.
cache_provider_revision() {
  local script_path="$1"; shift
  local digest input manifest
  if [[ ! -f "$script_path" || ! -r "$script_path" ]]; then
    printf 'cache-helper.sh: build script %s is missing or unreadable\n' \
      "$script_path" >&2
    return 1
  fi
  digest="$(cache_helper_sha256_file "$script_path")" || return 1
  [[ -n "$digest" ]] || return 1
  manifest="reprobuild-bootstrap-provider-revision-v1"$'\n'
  manifest+="script ${digest}"$'\n'
  for input in "$@"; do
    if [[ ! -f "$input" || ! -r "$input" ]]; then
      printf 'cache-helper.sh: input %s is missing or unreadable; its content is part of the cache key\n' \
        "$input" >&2
      return 1
    fi
    digest="$(cache_helper_sha256_file "$input")" || return 1
    [[ -n "$digest" ]] || return 1
    manifest+="input ${input##*/} ${digest}"$'\n'
  done
  printf '%s' "$manifest" | cache_helper_sha256_stdin
}

# cache_default_host_identity_flags <build-script-path> [<input-file>...]
#
# Populates an exported `CACHE_HOST_IDENTITY_FLAGS` bash array with the
# host-detected toolchain-identity components and the provider revision
# every R4-R9 phase needs:
#   --toolchain-host-ldso=<...>
#   --toolchain-extra=host_gcc=<...>
#   --provider-revision=<cache_provider_revision of the script and inputs>
#
# The caller appends its phase-specific identity (--package-name, etc.)
# before invoking ``cache_derive_key`` / ``cache_publish``. Returns
# non-zero when the provider revision cannot be computed.
cache_default_host_identity_flags() {
  local script_path="$1"; shift
  local host_gcc_version="${REPRO_HOST_GCC_VERSION:-$(gcc --version 2>/dev/null | head -1 | awk '{print $NF}')}"
  local host_ldso_abi="${REPRO_HOST_LDSO_ABI:-glibc-host}"
  local prov_rev
  prov_rev="$(cache_provider_revision "$script_path" ${@+"$@"})" || return 1
  [[ -n "$prov_rev" ]] || return 1
  CACHE_HOST_IDENTITY_FLAGS=(
    --toolchain-host-ldso="${host_ldso_abi}"
    --toolchain-extra="host_gcc=${host_gcc_version:-unknown}"
    --provider-revision="${prov_rev}"
  )
  export CACHE_HOST_IDENTITY_FLAGS
}

# The environment variables whose values can reach an R4-R9 build through
# the environment its script inherits: the compiler, linker, archiver and
# other tool selections and the flags that autoconf, make, gcc and binutils
# read, the reproducibility pins every script defaults (SOURCE_DATE_EPOCH,
# LC_ALL, TZ), make's own flags, and the variables that move an install
# (DESTDIR), filter an unpack (TAR_OPTIONS) or set the run path a link
# records (LD_RUN_PATH). `cache_build_env_flags` enters each one that is
# SET by value, and with them each EXPORTED variable whose name one of
# CACHE_BUILD_ENV_PATTERNS matches. A phase names any further variable its
# build reads with `--env=<NAME>` (the kernel's KBUILD_BUILD_* and LLVM,
# for two). A variable that none of these names reaches the build without
# entering its key (recipes/cache/CACHE-KEY-SCHEMA.md, "Known gaps").
#
# Deliberately absent: PATH, LD_LIBRARY_PATH, LD_PRELOAD, HOME, PERL5LIB,
# PYTHONPATH and the like locate the host's tools rather than configure the
# build, differ between hosts and checkouts, and the host toolchain is
# identified by --toolchain-host-ldso and host_gcc instead; LANG and the
# other LC_* never reach a build, because every script sets LC_ALL before
# building; KEEP_WORK only keeps a scratch directory; the REPRO_* variables
# steer lookup and publish, not the build.
CACHE_BUILD_ENV_VARS=(
  AR AS CC CPP CXX CXXCPP LD NM OBJCOPY OBJDUMP RANLIB READELF STRIP
  ARFLAGS ASFLAGS CFLAGS CPPFLAGS CXXFLAGS LDFLAGS LIBS
  CC_FOR_BUILD CFLAGS_FOR_BUILD CPPFLAGS_FOR_BUILD CXXFLAGS_FOR_BUILD
  LDFLAGS_FOR_BUILD CFLAGS_FOR_TARGET CXXFLAGS_FOR_TARGET LDFLAGS_FOR_TARGET
  BUILD_CC
  CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH GCC_EXEC_PREFIX
  COMPILER_PATH LD_RUN_PATH
  PKG_CONFIG PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR
  CONFIG_SITE CONFIG_SHELL
  AWK SED GREP EGREP FGREP M4 BISON YACC YFLAGS LEX MAKEINFO PERL PYTHON
  INSTALL MKDIR_P
  MAKE MAKEFLAGS MFLAGS GNUMAKEFLAGS
  DESTDIR TAR_OPTIONS POSIXLY_CORRECT
  SOURCE_DATE_EPOCH LC_ALL TZ
)

# The families of variables that no list can name one by one, as extended
# regular expressions matched against the name of each EXPORTED variable:
# the autoconf cache values (ac_cv_*, gl_cv_*, lt_cv_*, libc_cv_* and the
# like), which configure takes for its answer instead of probing; the
# build- and target-tool selections and flags (AR_FOR_TARGET,
# CC_FOR_TARGET and the like); and the settings a Nix cc or bintools
# wrapper on PATH applies to every compile and link (NIX_CFLAGS_COMPILE,
# NIX_LDFLAGS, NIX_HARDENING_ENABLE and their role-suffixed forms). The
# rest of NIX_* (NIX_BUILD_TOP, NIX_BUILD_CORES, NIX_STORE, ...) does not
# change what a build produces, and NIX_BUILD_TOP differs in every shell.
CACHE_BUILD_ENV_PATTERNS=(
  '^[A-Za-z0-9_]*_cv_[A-Za-z0-9_]+$'
  '^[A-Za-z0-9_]+_FOR_(BUILD|TARGET)$'
  '^NIX_(CFLAGS|CXXSTDLIB|LDFLAGS|HARDENING_ENABLE|ENFORCE_NO_NATIVE|ENFORCE_PURITY|DONT_SET_RPATH|NO_SELF_RPATH|DYNAMIC_LINKER|SET_BUILD_ID|IGNORE_LD_THROUGH_GCC|CC_WRAPPER_TARGET|BINTOOLS_WRAPPER_TARGET)'
)

# cache_build_env_pattern_names
#
# Prints the name of each exported variable that one of
# CACHE_BUILD_ENV_PATTERNS matches, one per line. The names come from
# `env -0`, the environment the build's own processes inherit, and not
# from `compgen -e`: a bash built without readline, like a Nix stdenv's,
# has no compgen.
cache_build_env_pattern_names() {
  local entry name pattern
  if ! env -0 >/dev/null; then
    printf 'cache-helper.sh: env -0 cannot list the environment\n' >&2
    return 1
  fi
  while IFS= read -r -d '' entry; do
    name="${entry%%=*}"
    [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    for pattern in "${CACHE_BUILD_ENV_PATTERNS[@]}"; do
      if [[ "$name" =~ $pattern ]]; then
        printf '%s\n' "$name"
        break
      fi
    done
  done < <(env -0)
}

# cache_build_env_flags [<NAME>...]
#
# Populates `CACHE_BUILD_ENV_FLAGS` with one `--option=env.<NAME>=<value>`
# per variable that is set among CACHE_BUILD_ENV_VARS, the exported
# variables CACHE_BUILD_ENV_PATTERNS matches and the given names: the value
# enters the key, not only the name. An unset variable adds nothing; one
# set to the empty string adds an empty value, because unset and empty do
# not build alike (autoconf defaults an unset CFLAGS to `-g -O2`, and an
# empty one to nothing).
cache_build_env_flags() {
  local name matched seen=" "
  local names=( "${CACHE_BUILD_ENV_VARS[@]}" )
  matched="$(cache_build_env_pattern_names)" || return 1
  while IFS= read -r name; do
    if [[ -n "$name" ]]; then
      names+=( "$name" )
    fi
  done <<< "$matched"
  CACHE_BUILD_ENV_FLAGS=()
  for name in "${names[@]}" ${@+"$@"}; do
    if [[ ! "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
      printf 'cache-helper.sh: --env=%s is not an environment variable name\n' \
        "$name" >&2
      return 1
    fi
    [[ "$seen" == *" $name "* ]] && continue
    seen+="$name "
    if [[ -n "${!name+set}" ]]; then
      CACHE_BUILD_ENV_FLAGS+=( "--option=env.${name}=${!name}" )
    fi
  done
}

# cache_phase_dep_key <key-file> [<this-phase-out-dir>]
#
# Echoes the entry key an earlier phase recorded in <key-file> (the
# `.cache-key.hex` its build script writes beside its output). Fails, naming
# the file, when it is missing, unreadable or not a 64-hex key: a phase
# whose earlier phase cannot be identified has no key, and a key derived
# without that phase would be shared by builds made on different ones. Also
# refuses this phase's own key file, which is never an earlier phase's. It
# is told by its directory, not by the file: the prelude has already dropped
# this phase's own key file by the time the key is derived.
cache_phase_dep_key() {
  local key_file="$1" out_dir="${2:-}" key="" key_dir="" own_dir=""
  if [[ -n "$out_dir" && "${key_file##*/}" == ".cache-key.hex" ]]; then
    key_dir="$(cd "$(dirname "$key_file")" 2>/dev/null && pwd -P)" || key_dir=""
    own_dir="$(cd "$out_dir" 2>/dev/null && pwd -P)" || own_dir=""
  fi
  if [[ -n "$key_dir" && "$key_dir" == "$own_dir" ]]; then
    printf 'cache-helper.sh: earlier-phase key file %s is this phase'"'"'s own key file, not an earlier phase'"'"'s\n' \
      "$key_file" >&2
    return 1
  fi
  if [[ ! -f "$key_file" || ! -r "$key_file" ]]; then
    printf 'cache-helper.sh: earlier-phase key file %s is missing; build that phase with the cache wiring first (its script writes the file), since a key derived without it would not identify what this phase builds on\n' \
      "$key_file" >&2
    return 1
  fi
  IFS= read -r key < "$key_file" || [[ -n "$key" ]] || {
    printf 'cache-helper.sh: earlier-phase key file %s is empty\n' "$key_file" >&2
    return 1
  }
  key="${key//[[:space:]]/}"
  if [[ ! "$key" =~ ^[0-9a-fA-F]{64}$ ]]; then
    printf 'cache-helper.sh: earlier-phase key file %s does not hold a 64-hex entry key\n' \
      "$key_file" >&2
    return 1
  fi
  printf '%s\n' "$key"
}

# cache_default_platform_flags
#
# Populates exported `CACHE_PLATFORM_FLAGS` with the host-detected
# platform identity. R4-R9 are linux/x86_64/gnu under the bootstrap
# chain, but having the auto-detection means the same scripts work
# under sandbox testing on Windows / macOS.
cache_default_platform_flags() {
  local host_os host_abi
  case "$(uname -s)" in
    Linux*) host_os=linux ; host_abi=gnu ;;
    Darwin*) host_os=darwin ; host_abi="" ;;
    MINGW*|MSYS*|CYGWIN*) host_os=windows ; host_abi=msvc ;;
    *) host_os=linux ; host_abi=gnu ;;
  esac
  CACHE_PLATFORM_FLAGS=(
    --platform-cpu=x86_64
    --platform-os="${host_os}"
    --platform-abi="${host_abi}"
    --platform-libc=
  )
  export CACHE_PLATFORM_FLAGS
}

# cache_phase_prepare <script-path> <out-dir> [<flag>...]
#
# Encodes the prelude pattern shared by every R4-R9 build-*.sh script
# (its identity block). The caller passes:
#   - the build script's own path (its content enters the provider revision)
#   - the output directory the build produces under
#   - the package-identity flags (--package-name=..., --package-version=...,
#     --toolchain-name=..., --option=..., etc.), passed to the CLI as given;
#   - and the phase-input flags, which this helper resolves itself:
#       --input=<file>         a recipe file the build consumes: a patch it
#                              applies, a vendored archive it unpacks, a
#                              helper script it runs. Its content enters the
#                              provider revision (cache_provider_revision).
#       --env=<NAME>           an environment variable this phase's build
#                              reads beyond CACHE_BUILD_ENV_VARS and
#                              CACHE_BUILD_ENV_PATTERNS; its value enters
#                              the key (cache_build_env_flags).
#       --dep-key-file=<file>  the .cache-key.hex of an earlier phase the
#                              build uses; the key it holds becomes --dep.
#                              A missing or malformed file is an error
#                              (cache_phase_dep_key), never a dropped --dep.
#
# Returns non-zero, with a diagnostic and without setting CACHE_KEY_HEX,
# when the key cannot be derived: a missing input or earlier-phase key
# file, or a refused flag. A caller must stop then rather than build and
# publish under a key that does not cover what it builds; the identity
# blocks end the call with `|| exit $?`. Returns 2 under
# REPRO_CACHE_DRY_RUN=1 (see the header).
#
# Sets globals:
#   CACHE_KEY_HEX      the derived entry-key hex (64-char)
#   CACHE_HIT          1 if the cache hit + the prefix is on disk; 0 otherwise.
#   CACHE_PHASE_FLAGS  the resolved identity flags, for cache_phase_publish.
#
# The build-script body checks `[[ "$CACHE_HIT" == "1" ]]` and exits 0
# when set. Otherwise it builds, then calls `cache_phase_publish`.
#
# Written without relying on `set -e`: the identity blocks call it as
# `cache_phase_prepare ... || exit $?`, which suspends errexit inside it,
# so every step checks its own status.
cache_phase_prepare() {
  local script_path="$1"; shift
  local out_dir="$1"; shift
  local arg dep_key
  local id_flags=() inputs=() extra_env=()
  for arg in "$@"; do
    case "$arg" in
      --input=*) inputs+=( "${arg#--input=}" ) ;;
      --env=*) extra_env+=( "${arg#--env=}" ) ;;
      --dep-key-file=*)
        dep_key="$(cache_phase_dep_key "${arg#--dep-key-file=}" "$out_dir")" \
          || return 1
        id_flags+=( --dep="$dep_key" )
        ;;
      --provider-revision=*)
        # The provider revision is this helper's to compute: a phase that
        # passed its own would cover less than the inputs it consumes.
        printf 'cache-helper.sh: cache_phase_prepare computes --provider-revision itself; pass --input=<file> for each recipe file the build consumes\n' >&2
        return 1
        ;;
      *) id_flags+=( "$arg" ) ;;
    esac
  done
  cache_default_host_identity_flags "$script_path" ${inputs[@]+"${inputs[@]}"} \
    || return 1
  cache_default_platform_flags
  cache_build_env_flags ${extra_env[@]+"${extra_env[@]}"} || return 1
  local all_flags=(
    "${CACHE_PLATFORM_FLAGS[@]}"
    "${CACHE_HOST_IDENTITY_FLAGS[@]}"
    ${CACHE_BUILD_ENV_FLAGS[@]+"${CACHE_BUILD_ENV_FLAGS[@]}"}
    ${id_flags[@]+"${id_flags[@]}"}
  )
  local key
  key="$(cache_derive_key "${all_flags[@]}")" || {
    printf 'cache-helper.sh: derive-key refused the identity of %s\n' \
      "$script_path" >&2
    return 1
  }
  if [[ -z "$key" ]]; then
    printf 'cache-helper.sh: derive-key printed no entry key for %s\n' \
      "$script_path" >&2
    return 1
  fi
  CACHE_KEY_HEX="$key"
  CACHE_PHASE_FLAGS=( "${all_flags[@]}" )
  CACHE_HIT=0
  if [[ "${REPRO_CACHE_DRY_RUN:-0}" == "1" ]]; then
    cache_lookup "${CACHE_KEY_HEX}" || true
    # A build caller must not report success without its declared product.
    # Keep lookup diagnostics available, but abort a cacheable build invocation.
    printf 'cache dry-run cannot produce declared outputs\n' >&2
    return 2
  fi
  if cache_lookup_and_substitute "${CACHE_KEY_HEX}" "${out_dir}/prefix"; then
    CACHE_HIT=1
  fi
  export CACHE_KEY_HEX CACHE_HIT CACHE_PHASE_FLAGS
}

# cache_phase_publish <prefix-path>
#
# Publishes the build's realized prefix using the identity-flag block
# CACHE_PHASE_FLAGS captured by `cache_phase_prepare`. The publish is
# best-effort: a failure is logged but does NOT abort the build.
cache_phase_publish() {
  local prefix="$1"
  if [[ -z "${CACHE_KEY_HEX:-}" || -z "${CACHE_PHASE_FLAGS:-}" ]]; then
    echo "[cache] cache_phase_publish called without cache_phase_prepare" >&2
    return 1
  fi
  cache_publish "${CACHE_KEY_HEX}" "${prefix}" "${CACHE_PHASE_FLAGS[@]}" \
    || echo "[cache] cache publish skipped/failed for ${CACHE_KEY_HEX}" >&2
}
