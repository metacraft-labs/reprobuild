#!/usr/bin/env bash
# t_a3_bootstrap_key_covers_patches_and_env.sh — a bootstrap phase's cache
# key covers every input that reaches its build, not only its build script.
#
# Two cache entries that are not interchangeable at runtime must not share
# one key (recipes/cache/CACHE-KEY-SCHEMA.md, "Hard invariants"), so every
# input that can change the bytes a phase publishes must change its key. Per
# "Determination rules per R4-R9 phase" in the same document:
#
#   * the provider revision covers the build script AND every recipe file it
#     consumes: the patches it applies and the vendored archives it unpacks;
#   * every environment value that reaches the build enters the identity by
#     value;
#   * a phase that builds on an earlier phase takes that phase's key, and a
#     missing key file for it is an error, not an omitted dependency.
#
# The subject is the binutils phase (build-binutils-tcc.sh): it unpacks a
# vendored archive, applies two patches and builds on the tinycc-musl phase.
# The test runs a scratch copy of the script ITSELF, so every key below comes
# from the script's own identity block and cache-helper.sh, through the CLI's
# `derive-key`. The build never starts: the stand-in tinycc-musl output holds
# only its key file, so the script stops at its input check right after its
# identity block has derived the key and printed it. A run that stops there
# writes no <out>/.cache-key.hex (that file names a finished output), and
# drops one an earlier run left behind.
#
# Pure key derivation: no server, no publish, no compiler. Linux only.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

CLI_BIN="$REPO_ROOT/build/test-bin/repro_binary_cache_client_cli.exe"
if [[ ! -f "$CLI_BIN" ]]; then
  CLI_BIN="$REPO_ROOT/build/test-bin/repro_binary_cache_client_cli"
fi
if [[ ! -f "$CLI_BIN" ]]; then
  a2_fail "CLI binary missing; build it with:
  nim c -o:build/test-bin/repro_binary_cache_client_cli libs/repro_binary_cache_client/tests/repro_binary_cache_client_cli.nim"
fi

SCRATCH="$(mktemp -d -t rbc-bootstrap-key-XXXXXX)"
trap 'rm -rf "$SCRATCH"' EXIT

CHAIN_REL="recipes/bootstrap/tcc-chain"
PATCH_REL="$CHAIN_REL/recipes/binutils/patches/fix-tinycc-attribute.patch"
ARCHIVE_REL="$CHAIN_REL/vendor/binutils-2.46.0.tar.xz"
SCRIPT_REL="$CHAIN_REL/scripts/build-binutils-tcc.sh"
TINYCC_KEY_A="0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
TINYCC_KEY_B="fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

# make_tree <dir>: a scratch copy of the recipe tree the binutils phase reads,
# laid out like the repository, so the script's own path arithmetic finds
# cache-helper.sh and the CLI inside the copy.
make_tree() {
  local tree="$1"
  # Only the files the phase reads: a checkout's fetched vendor/ archives
  # and build/ outputs (gitignored, and gigabytes) stay where they are.
  mkdir -p "$tree/$CHAIN_REL/recipes/binutils" "$tree/$CHAIN_REL/vendor" \
    "$tree/recipes/cache" "$tree/build/test-bin"
  cp -R "$REPO_ROOT/$CHAIN_REL/scripts" "$tree/$CHAIN_REL/"
  cp -R "$REPO_ROOT/$CHAIN_REL/recipes/binutils/patches" \
    "$tree/$CHAIN_REL/recipes/binutils/"
  cp -R "$REPO_ROOT/recipes/cache/scripts" "$tree/recipes/cache/"
  ln -s "$CLI_BIN" "$tree/build/test-bin/$(basename "$CLI_BIN")"
  # The vendored archive is fetched into vendor/, never committed: a stand-in
  # with fixed bytes plays its part, since only its content reaches the key.
  printf 'binutils-2.46.0 stand-in archive bytes\n' > "$tree/$ARCHIVE_REL"
  # The earlier phase as the identity block sees it: tinycc-musl's output
  # directory with its key file and none of its binaries.
  mkdir -p "$tree/tinycc-musl"
  printf '%s\n' "$TINYCC_KEY_A" > "$tree/tinycc-musl/.cache-key.hex"
}

# run_binutils <tree> [NAME=value ...]: run the tree's build-binutils-tcc.sh
# into <tree>/out-binutils, as it is, under an empty environment plus PATH,
# HOME, REPRO_CACHE_DISABLE=1 (no lookup, no publish) and the given
# assignments. The run's output is kept in <tree>/derive.log.
run_binutils() {
  local tree="$1"; shift
  mkdir -p "$tree/out-binutils"
  env -i PATH="$PATH" HOME="${HOME:-/tmp}" REPRO_CACHE_DISABLE=1 "$@" \
    bash "$tree/$SCRIPT_REL" \
      "$tree/$CHAIN_REL/vendor" \
      "$tree/$CHAIN_REL/recipes/binutils/patches" \
      "$tree/tinycc-musl" \
      "$tree/out-binutils" > "$tree/derive.log" 2>&1 || true
}

# derive <tree> [NAME=value ...]: run_binutils into an empty output directory.
# Prints the key its identity block derived, or nothing when it derived none.
derive() {
  local tree="$1"; shift
  rm -rf "$tree/out-binutils"
  run_binutils "$tree" "$@"
  sed -n 's/^\[cache\] binutils cache-entry-key=\([0-9a-f]\{64\}\)$/\1/p' \
    "$tree/derive.log" | tail -n 1
}

# flip_one_byte <file>: change exactly one byte, in the middle of the file.
flip_one_byte() {
  local file="$1" size offset old new
  size="$(wc -c < "$file")"
  offset=$(( size / 2 ))
  old="$(dd if="$file" bs=1 skip="$offset" count=1 2>/dev/null)"
  if [[ "$old" == "X" ]]; then new="Y"; else new="X"; fi
  cp "$file" "$file.orig"
  printf '%s' "$new" | dd of="$file" bs=1 seek="$offset" count=1 conv=notrunc 2>/dev/null
  if [[ "$(cmp -l "$file.orig" "$file" | wc -l)" -ne 1 ]]; then
    a2_fail "setup: the edit of $file did not change exactly one byte"
  fi
  rm -f "$file.orig"
}

is_key() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

failures=()
expect_differs() {
  local what="$1" key="$2"
  if ! is_key "$key"; then
    failures+=("$what: the identity block derived no key (see the log below)")
  elif [[ "$key" == "$K0" ]]; then
    failures+=("$what left the key unchanged: $key")
  else
    echo "ok: $what changes the key ($key)"
  fi
}

TREE_A="$SCRATCH/a"
make_tree "$TREE_A"
K0="$(derive "$TREE_A")"
if ! is_key "$K0"; then
  cat "$TREE_A/derive.log" >&2
  a2_fail "setup: the binutils identity block derived no key in an unchanged tree"
fi

# The run above stopped at the input check, before its build: it must not
# leave a key file that names an output it never produced.
if [[ -e "$TREE_A/out-binutils/.cache-key.hex" ]]; then
  failures+=("a run that stopped before its build finished left a .cache-key.hex beside its output")
else
  echo "ok: a run that stops before its build finishes writes no key file"
fi
# Nor may it keep the key an earlier run left there.
printf '%s\n' "$TINYCC_KEY_B" > "$TREE_A/out-binutils/.cache-key.hex"
run_binutils "$TREE_A"
if [[ -e "$TREE_A/out-binutils/.cache-key.hex" ]]; then
  failures+=("an earlier run's .cache-key.hex survived a run that stopped before its build finished")
else
  echo "ok: a run drops the key file an earlier run left beside its output"
fi
echo "K0 (unchanged tree)         = $K0"

# Determinism and location independence: an identical tree at another path
# derives the same key (the key names content, not where a checkout lives).
TREE_B="$SCRATCH/elsewhere/b"
make_tree "$TREE_B"
K_B="$(derive "$TREE_B")"
if [[ "$K_B" != "$K0" ]]; then
  cat "$TREE_B/derive.log" >&2
  a2_fail "an identical tree at another path derived another key:
    K0=$K0
    K_B=$K_B"
fi
echo "ok: an identical tree at another path derives K0"

# Control: an edit to the script body flips the key.
TREE_S="$SCRATCH/script"
make_tree "$TREE_S"
sed 's/--disable-nls/--enable-nls/' "$TREE_S/$SCRIPT_REL" > "$TREE_S/script.new"
cat "$TREE_S/script.new" > "$TREE_S/$SCRIPT_REL"
if cmp -s "$REPO_ROOT/$SCRIPT_REL" "$TREE_S/$SCRIPT_REL"; then
  a2_fail "setup: the control edit did not change the script"
fi
K_S="$(derive "$TREE_S")"
if ! is_key "$K_S" || [[ "$K_S" == "$K0" ]]; then
  cat "$TREE_S/derive.log" >&2
  a2_fail "control: an edit to the script body did not change the key (K=$K_S)"
fi
echo "ok: control: an edit to the script body changes the key ($K_S)"

# The earlier phase's key enters the key.
printf '%s\n' "$TINYCC_KEY_B" > "$TREE_B/tinycc-musl/.cache-key.hex"
K_DEP="$(derive "$TREE_B")"
if ! is_key "$K_DEP" || [[ "$K_DEP" == "$K0" ]]; then
  cat "$TREE_B/derive.log" >&2
  a2_fail "another tinycc-musl key did not change the binutils key (K=$K_DEP)"
fi
echo "ok: the tinycc-musl key enters the binutils key"

# One byte of a patch the script applies.
TREE_P="$SCRATCH/patch"
make_tree "$TREE_P"
flip_one_byte "$TREE_P/$PATCH_REL"
K_P="$(derive "$TREE_P")"
expect_differs "a one-byte edit of fix-tinycc-attribute.patch" "$K_P"
LOG_P="$TREE_P/derive.log"

# One byte of the vendored archive the script unpacks.
TREE_V="$SCRATCH/archive"
make_tree "$TREE_V"
flip_one_byte "$TREE_V/$ARCHIVE_REL"
K_V="$(derive "$TREE_V")"
expect_differs "a one-byte edit of binutils-2.46.0.tar.xz" "$K_V"
LOG_V="$TREE_V/derive.log"

# Environment values that reach the build: a CFLAGS the caller sets, and a
# SOURCE_DATE_EPOCH, which the script only defaults and which is printed into
# the SHA256SUMS file the phase publishes.
K_CFLAGS="$(derive "$TREE_A" CFLAGS=-O1)"
expect_differs "CFLAGS=-O1 in the environment" "$K_CFLAGS"
LOG_CFLAGS="$(cat "$TREE_A/derive.log")"
K_SDE="$(derive "$TREE_A" SOURCE_DATE_EPOCH=1)"
expect_differs "SOURCE_DATE_EPOCH=1 in the environment" "$K_SDE"

# The earlier phase's key file is missing: key derivation must fail, not
# derive a key without the dependency.
rm -f "$TREE_A/tinycc-musl/.cache-key.hex"
K_NODEP="$(derive "$TREE_A")"
if [[ -n "$K_NODEP" ]]; then
  failures+=("with tinycc-musl's .cache-key.hex missing, the identity block still derived a key, without the dependency: $K_NODEP")
elif ! grep -q "earlier-phase key file .*/tinycc-musl/.cache-key.hex is missing" "$TREE_A/derive.log"; then
  cat "$TREE_A/derive.log" >&2
  failures+=("with tinycc-musl's .cache-key.hex missing, the run failed for another reason than the missing key file")
else
  echo "ok: a missing tinycc-musl key file fails key derivation:"
  grep -i -E 'cache-key|missing|error' "$TREE_A/derive.log" | head -3 | sed 's/^/    /'
fi

# A phase never takes its own key file for an earlier phase's: here the
# tinycc-musl directory the binutils phase is handed is its own output
# directory, with a key file in it.
TREE_O="$SCRATCH/own"
make_tree "$TREE_O"
mkdir -p "$TREE_O/out-binutils"
printf '%s\n' "$TINYCC_KEY_A" > "$TREE_O/out-binutils/.cache-key.hex"
env -i PATH="$PATH" HOME="${HOME:-/tmp}" REPRO_CACHE_DISABLE=1 \
  bash "$TREE_O/$SCRIPT_REL" \
    "$TREE_O/$CHAIN_REL/vendor" \
    "$TREE_O/$CHAIN_REL/recipes/binutils/patches" \
    "$TREE_O/out-binutils" \
    "$TREE_O/out-binutils" > "$TREE_O/derive.log" 2>&1 || true
K_OWN="$(sed -n 's/^\[cache\] binutils cache-entry-key=\([0-9a-f]\{64\}\)$/\1/p' "$TREE_O/derive.log")"
if [[ -n "$K_OWN" ]]; then
  failures+=("with its own output directory for tinycc-musl's, the identity block derived a key on its own key file: $K_OWN")
elif ! grep -q "out-binutils/.cache-key.hex is this phase's own key file" "$TREE_O/derive.log"; then
  cat "$TREE_O/derive.log" >&2
  failures+=("with its own output directory for tinycc-musl's, the run failed without naming its own key file")
else
  echo "ok: a phase's own key file is refused as an earlier phase's"
fi

if (( ${#failures[@]} > 0 )); then
  echo "--- derive log, one-byte patch edit:" >&2
  cat "$LOG_P" >&2
  echo "--- derive log, one-byte archive edit:" >&2
  cat "$LOG_V" >&2
  echo "--- derive log, CFLAGS=-O1:" >&2
  printf '%s\n' "$LOG_CFLAGS" >&2
  for f in "${failures[@]}"; do
    echo "FAIL: $f" >&2
  done
  exit 1
fi

a2_ok "t_a3_bootstrap_key_covers_patches_and_env — the binutils phase key covers its patches, its archive, its environment and its earlier phase"
