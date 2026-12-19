#!/usr/bin/env bash
# t_a3_bootstrap_key_file_follows_output.sh — a bootstrap phase's key file
# stands beside an output that exists.
#
# A phase that builds on an earlier phase takes that phase's cache key from
# the key file beside its output, <out>/.cache-key.hex, and a missing key
# file stops it (recipes/cache/CACHE-KEY-SCHEMA.md, "Determination rules per
# R4-R9 phase"). So a phase writes its key file once the output beside it is
# complete, after its build or with a restored cache hit, and no sooner:
#
#   * a phase whose build clears its output directory (tcc-shim's layout
#     step does) still leaves its key for the phase after it (tinycc-mes);
#   * each R7 phase derives its key on the key files that wired phases
#     write, and needs no other: a key file nothing writes would stop it;
#   * a build that finished and a restored cache hit each leave the key
#     they derived;
#   * a run that stops before its build finishes leaves no key file, and
#     drops the one an earlier run left there, with or without the cache
#     client.
#
# Each case runs a phase script itself, from a scratch copy of the recipe
# tree, on stand-in inputs. Between them they cover each wiring shape: the
# auto-wired one (tcc-shim, tinycc-mes), the hand-wired R4 one (hex0) and
# the R7 one, whose output prefix is a fixed /tmp path (each R7 phase: its
# copy runs with /tmp moved into the scratch directory). The generator's
# --check holds every wired script to the same order without running it.
#
# Starts a binary-cache server for the restored hit. No compiler. Linux only.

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

SCRATCH="$(mktemp -d -t rbc-key-file-XXXXXX)"
trap 'a2_stop_server; rm -rf "$SCRATCH"' EXIT
mkdir -p "$SCRATCH/home"

CHAIN_REL="recipes/bootstrap/tcc-chain"
SCRIPTS_REL="$CHAIN_REL/scripts"
KEY_TCC="1111111111111111111111111111111111111111111111111111111111111111"
KEY_MES="2222222222222222222222222222222222222222222222222222222222222222"
KEY_DEP="3333333333333333333333333333333333333333333333333333333333333333"
KEY_STALE="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

# make_tree <dir> [no-cli]: a scratch copy of the phase scripts and the cache
# scripts, laid out like the repository so each script's path arithmetic
# finds cache-helper.sh, and through it the CLI, inside the copy. With
# no-cli the copy has no CLI: its phases build without the cache.
make_tree() {
  local tree="$1"
  mkdir -p "$tree/$CHAIN_REL" "$tree/recipes/cache" "$tree/build/test-bin"
  cp -R "$REPO_ROOT/$SCRIPTS_REL" "$tree/$CHAIN_REL/"
  cp -R "$REPO_ROOT/recipes/cache/scripts" "$tree/recipes/cache/"
  if [[ "${2:-}" != "no-cli" ]]; then
    ln -s "$CLI_BIN" "$tree/build/test-bin/$(basename "$CLI_BIN")"
  fi
}

# Every run starts from an empty environment plus these; REPRO_CACHE_DISABLE=1
# keeps the cache from being consulted or published to, but not the key from
# being derived.
RUN=(env -i PATH="$PATH" HOME="$SCRATCH/home" REPRO_CACHE_DISABLE=1)

# logged_key <log> <prefix>: the key a run printed as "<prefix> cache-entry-key=".
logged_key() {
  awk -v p="$2 cache-entry-key=" '
    index($0, p) == 1 { k = substr($0, length(p) + 1) }
    END { if (length(k) == 64 && k ~ /^[0-9a-f]+$/) print k }' "$1"
}

is_key() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }

failures=()
expect_key_file() {
  local file="$1" key="$2" what="$3"
  if [[ ! -f "$file" ]]; then
    failures+=("$what: no key file beside its output")
  elif [[ "$(cat "$file")" != "$key" ]]; then
    failures+=("$what: the key file holds $(cat "$file"), the run derived $key")
  else
    echo "ok: $what: the key file beside its output holds the key it derived"
  fi
}
expect_no_key_file() {
  local file="$1" what="$2"
  if [[ -e "$file" ]]; then
    failures+=("$what: a key file is left beside its output: $(cat "$file")")
  else
    echo "ok: $what: no key file is left beside its output"
  fi
}

TREE="$SCRATCH/tree"
make_tree "$TREE"
S="$TREE/$SCRIPTS_REL"
NOCLI="$SCRATCH/tree-without-cli"
make_tree "$NOCLI" no-cli

# --- tcc-shim, whose build clears its output, hands its key to tinycc-mes ---
C="$SCRATCH/chain"
mkdir -p "$C/vendor" "$C/build/tcc/bin" "$C/build/tcc/lib" \
  "$C/build/mes/share/mes-0.27.1/include"
printf 'tinycc-bootstrappable stand-in\n' > "$C/vendor/tinycc-bootstrappable.tar.gz"
printf 'tinycc-mes stand-in\n' > "$C/vendor/tinycc-mes.tar.gz"
for f in bin/tcc lib/libc.a lib/libgetopt.a lib/libtcc1.a lib/crt1.o lib/crti.o lib/crtn.o; do
  printf 'stand-in %s\n' "$f" > "$C/build/tcc/$f"
done
printf '/* stand-in */\n' > "$C/build/mes/share/mes-0.27.1/include/stdio.h"
printf '%s\n' "$KEY_TCC" > "$C/build/tcc/.cache-key.hex"
printf '%s\n' "$KEY_MES" > "$C/build/mes/.cache-key.hex"

# tcc-shim through its layout step: the script as it is, up to the step that
# clears the shim directory and lays it out afresh, then its own postlude.
# The build steps it skips only add files to the shim.
SHIM_SCRIPT="$S/build-tcc-shim.sh"
wipe_line="$(grep -n -x 'rm -rf "\$SHIM_ABS"' "$SHIM_SCRIPT" | cut -d: -f1)"
if [[ -z "$wipe_line" ]] \
    || ! sed -n "$((wipe_line + 1))p" "$SHIM_SCRIPT" | grep -q '^mkdir -p "\$SHIM_ABS/bin"'; then
  a2_fail "setup: build-tcc-shim.sh no longer clears \$SHIM_ABS and lays it out afresh; point this case at a phase whose build clears its output"
fi
{
  sed -n "1,$((wipe_line + 1))p" "$SHIM_SCRIPT"
  echo 'echo "[tcc-shim] the remaining build steps are skipped here"'
  sed -n '/^# ---- A3 P5 cache postlude/,/^# ---- \/A3 P5 cache postlude/p' "$SHIM_SCRIPT"
} > "$S/build-tcc-shim.through-layout.sh"
if ! grep -q 'cache_phase_publish' "$S/build-tcc-shim.through-layout.sh"; then
  a2_fail "setup: build-tcc-shim.sh has no auto-wired postlude"
fi

if ! "${RUN[@]}" bash "$S/build-tcc-shim.through-layout.sh" \
    "$C/vendor" "$C/build" "$C/shim" > "$SCRATCH/tcc-shim.log" 2>&1; then
  cat "$SCRATCH/tcc-shim.log" >&2
  a2_fail "setup: tcc-shim through its layout step failed"
fi
K_SHIM="$(logged_key "$SCRATCH/tcc-shim.log" "[cache] tcc-shim")"
if ! is_key "$K_SHIM"; then
  cat "$SCRATCH/tcc-shim.log" >&2
  a2_fail "setup: tcc-shim's identity block derived no key"
fi
expect_key_file "$C/shim/.cache-key.hex" "$K_SHIM" \
  "tcc-shim, whose layout step clears its output directory"

"${RUN[@]}" bash "$S/build-tinycc-mes.sh" "$C/vendor" "$C/shim" \
  "$C/build/mes/share/mes-0.27.1" "$C/tinycc-mes" > "$SCRATCH/tinycc-mes.log" 2>&1 || true
K_TMES="$(logged_key "$SCRATCH/tinycc-mes.log" "[cache] tinycc-mes")"
if is_key "$K_TMES"; then
  echo "ok: tinycc-mes derives its key on tcc-shim's key file ($K_TMES)"
else
  failures+=("tinycc-mes derived no key on tcc-shim's output: $(grep -m 1 'cache-helper.sh:' "$SCRATCH/tinycc-mes.log" || tail -n 1 "$SCRATCH/tinycc-mes.log")")
fi
# The stand-in shim has none of the files tinycc-mes builds with, so its run
# stops right after its identity block.
expect_no_key_file "$C/tinycc-mes/.cache-key.hex" \
  "tinycc-mes, a run that stops after its identity block"

# --- hex0 (hand-wired R4): a finished build, a stopped run, no client ---
H="$SCRATCH/hex0"
# The seed stands in for hex0-seed: it "assembles" hex0 by copying its source.
mkdir -p "$H/vendor" "$H/src/stage0-posix/AMD64" "$H/vendor-incomplete" \
  "$H/src-incomplete/stage0-posix"
printf '#!/bin/sh\ncp "$1" "$2"\n' > "$H/vendor/hex0-seed.AMD64.bin"
printf 'hex0 stand-in source\n' > "$H/src/stage0-posix/AMD64/hex0_AMD64.hex0"
tar -czf "$H/vendor/minimal-bootstrap-sources.tar.gz" -C "$H/src" stage0-posix
# Sources without hex0_AMD64.hex0: the build stops after the identity block.
cp "$H/vendor/hex0-seed.AMD64.bin" "$H/vendor-incomplete/"
printf 'no AMD64 sources\n' > "$H/src-incomplete/stage0-posix/README"
tar -czf "$H/vendor-incomplete/minimal-bootstrap-sources.tar.gz" \
  -C "$H/src-incomplete" stage0-posix

if ! "${RUN[@]}" bash "$S/build-hex0.sh" "$H/vendor" "$H/out-built" \
    > "$SCRATCH/hex0-built.log" 2>&1 || [[ ! -f "$H/out-built/hex0" ]]; then
  cat "$SCRATCH/hex0-built.log" >&2
  a2_fail "setup: hex0 on stand-in inputs did not build"
fi
K_HEX0="$(logged_key "$SCRATCH/hex0-built.log" "[build-hex0]")"
is_key "$K_HEX0" || a2_fail "setup: hex0's identity block derived no key"
expect_key_file "$H/out-built/.cache-key.hex" "$K_HEX0" "hex0, a build that finished"

mkdir -p "$H/out-stopped"
printf '%s\n' "$KEY_STALE" > "$H/out-stopped/.cache-key.hex"
if "${RUN[@]}" bash "$S/build-hex0.sh" "$H/vendor-incomplete" "$H/out-stopped" \
    > "$SCRATCH/hex0-stopped.log" 2>&1; then
  a2_fail "setup: hex0 finished on sources without hex0_AMD64.hex0"
fi
if ! is_key "$(logged_key "$SCRATCH/hex0-stopped.log" "[build-hex0]")"; then
  cat "$SCRATCH/hex0-stopped.log" >&2
  a2_fail "setup: the stopped hex0 run stopped before its identity block"
fi
expect_no_key_file "$H/out-stopped/.cache-key.hex" \
  "hex0, a run that stops after its identity block, over an earlier run's key file"

mkdir -p "$H/out-stopped-without-cli"
printf '%s\n' "$KEY_STALE" > "$H/out-stopped-without-cli/.cache-key.hex"
if "${RUN[@]}" bash "$NOCLI/$SCRIPTS_REL/build-hex0.sh" "$H/vendor-incomplete" \
    "$H/out-stopped-without-cli" > "$SCRATCH/hex0-without-cli.log" 2>&1; then
  a2_fail "setup: hex0 finished on sources without hex0_AMD64.hex0"
fi
expect_no_key_file "$H/out-stopped-without-cli/.cache-key.hex" \
  "hex0 without the cache client, a run that stops, over an earlier run's key file"

# --- the R7 phases: fixed /tmp prefixes, earlier phases by fixed path ---
# Each R7 phase runs from a copy of its script with every /tmp/ path moved
# under a scratch root, so it reads and writes only the scratch directory,
# on stand-in archives that are no archives: it stops right after its
# identity block. The root holds a key file in each output directory a
# wired phase writes one into, and no other: gcc 15.2's, glibc's and
# binutils-final's (build-gcc-15.2.sh, build-glibc.sh and
# build-binutils-tcc.sh write them, given those output directories), and
# each R7 phase's own prefix.
R7_PHASES=()
R7_WRITTEN=(r5-build/gcc152 r6-build/glibc r5-build/binutils-final)
for script in "$S"/build-*.sh; do
  out="$(sed -n 's#^__R7_OUT_ABS="/tmp/\(.*\)"$#\1#p' "$script")"
  if [[ -n "$out" ]]; then
    R7_PHASES+=("$(basename "$script")")
    R7_WRITTEN+=("$out")
  fi
done
if (( ${#R7_PHASES[@]} < 6 )); then
  a2_fail "setup: found ${#R7_PHASES[@]} R7 phase scripts, expected at least 6"
fi

# r7_root <root>: the stand-in archives and cc wrapper the R7 phases read,
# and the key files wired phases write, afresh.
r7_root() {
  local root="$1" name archive dir
  mkdir -p "$root/r7-src" "$root/r7-build/wrapper/bin"
  printf '#!/bin/sh\nexit 1\n' > "$root/r7-build/wrapper/bin/gcc-glibc"
  for name in "${R7_PHASES[@]}"; do
    for archive in $(grep -o '/tmp/r7-src/[^"[:space:]]*' "$S/$name" | sort -u); do
      printf 'stand-in, not an archive\n' > "$root/${archive#/tmp/}"
    done
  done
  for dir in "${R7_WRITTEN[@]}"; do
    mkdir -p "$root/$dir"
    printf '%s\n' "$KEY_DEP" > "$root/$dir/.cache-key.hex"
  done
}

# r7_run <tree> <root> <script>: run <tree>'s copy of <script> with each
# /tmp/ path moved under <root>.
r7_run() {
  local copy="$1/$SCRIPTS_REL/${3%.sh}.scratch.sh"
  sed "s#/tmp/#$2/#g" "$1/$SCRIPTS_REL/$3" > "$copy"
  "${RUN[@]}" bash "$copy"
}

R="$SCRATCH/r7"
for name in "${R7_PHASES[@]}"; do
  r7_root "$R"
  pkg="$(sed -n 's/^ *--package-name=\([^ ]*\) .*/\1/p' "$S/$name" | head -n 1)"
  own="$(sed -n 's#^__R7_OUT_ABS="/tmp/\(.*\)"$#\1#p' "$S/$name")"
  if r7_run "$TREE" "$R" "$name" > "$SCRATCH/$name.log" 2>&1; then
    a2_fail "setup: $name finished on a stand-in archive"
  fi
  K_R7="$(logged_key "$SCRATCH/$name.log" "[cache] $pkg")"
  if is_key "$K_R7"; then
    echo "ok: $name derives its key on the key files wired phases write ($K_R7)"
  else
    failures+=("$name derived no key on the key files wired phases write: $(grep -m 1 'cache-helper.sh:' "$SCRATCH/$name.log" || tail -n 1 "$SCRATCH/$name.log")")
  fi
  expect_no_key_file "$R/$own/.cache-key.hex" \
    "$name (R7 shape), a run that stops after its identity block, over an earlier run's key file"
done

R="$SCRATCH/r7-without-cli"
r7_root "$R"
if r7_run "$NOCLI" "$R" build-bash.sh > "$SCRATCH/bash-without-cli.log" 2>&1; then
  a2_fail "setup: build-bash.sh finished on a stand-in archive"
fi
expect_no_key_file "$R/r7-build/bash/.cache-key.hex" \
  "build-bash.sh (R7 shape) without the cache client, a run that stops, over an earlier run's key file"

# --- hex0 restored from the cache leaves the key it derived ---
a2_start_server
"${RUN[@]}" REPRO_BINARY_CACHE_KEY_PATH="$SCRATCH/producer.key" \
  REPRO_BINARY_CACHE_CERT_PATH="$SCRATCH/producer.cert" \
  "$CLI_BIN" gen-key > /dev/null
CACHED=(env -i PATH="$PATH" HOME="$SCRATCH/home"
  REPRO_BINARY_CACHE_URL="$A2_BASE_URL"
  REPRO_BINARY_CACHE_KEY_PATH="$SCRATCH/producer.key"
  REPRO_BINARY_CACHE_CERT_PATH="$SCRATCH/producer.cert"
  REPRO_LOCAL_STORE="$SCRATCH/client-store")
mkdir -p "$SCRATCH/client-store"
if ! "${CACHED[@]}" bash "$S/build-hex0.sh" "$H/vendor" "$H/out-published" \
    > "$SCRATCH/hex0-published.log" 2>&1; then
  cat "$SCRATCH/hex0-published.log" >&2
  a2_fail "setup: hex0 with the cache did not build"
fi
K_PUB="$(logged_key "$SCRATCH/hex0-published.log" "[build-hex0]")"
expect_key_file "$H/out-published/.cache-key.hex" "$K_PUB" \
  "hex0, a build that finished and published"
if ! "${CACHED[@]}" bash "$S/build-hex0.sh" "$H/vendor" "$H/out-restored" \
    > "$SCRATCH/hex0-restored.log" 2>&1 \
    || ! grep -q '^\[cache hit\] hex0 from cache' "$SCRATCH/hex0-restored.log"; then
  cat "$SCRATCH/hex0-published.log" "$SCRATCH/hex0-restored.log" >&2
  a2_fail "setup: the second hex0 run was not restored from the cache"
fi
K_HIT="$(logged_key "$SCRATCH/hex0-restored.log" "[build-hex0]")"
if [[ "$K_HIT" != "$K_PUB" ]]; then
  a2_fail "setup: the restored run derived $K_HIT, the published one $K_PUB"
fi
expect_key_file "$H/out-restored/.cache-key.hex" "$K_HIT" "hex0, a restored cache hit"

if (( ${#failures[@]} > 0 )); then
  for f in "${failures[@]}"; do
    echo "FAIL: $f" >&2
  done
  exit 1
fi

a2_ok "t_a3_bootstrap_key_file_follows_output — a bootstrap phase's key file stands beside a finished or restored output, and only there"
