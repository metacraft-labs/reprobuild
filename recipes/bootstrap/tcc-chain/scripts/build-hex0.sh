#!/bin/bash
# build-hex0.sh — Phase 2 (R4a): build the hex0 binary from the
# hex0-seed + hex0_AMD64.hex0 source.
#
# Inputs (resolved from script args, defaults wired for repo-relative use):
#   $1 = vendor dir (containing hex0-seed.AMD64.bin + minimal-bootstrap-sources.tar.gz)
#   $2 = output dir (will be created if missing)
#
# Output:
#   $2/hex0           — the hex0 binary
#   $2/hex0.sha256    — text record of the sha256
#
# Env determinism flags (caller may pre-set; defaults are wired):
#   SOURCE_DATE_EPOCH=1735689600 LC_ALL=C TZ=UTC
#
# A3 P3 cache-wiring: the script consults the binary cache before
# running the build. On hit, the prefix bytes are materialised at
# $OUT and the build is skipped. On miss, after the build, the
# prefix is published. See ``recipes/cache/scripts/cache-helper.sh``.

set -euo pipefail

# A recipe invokes this script as a cacheable build action. A lookup-only run
# cannot satisfy its output contract; use cache-helper.sh for cache diagnostics.
if [[ "${REPRO_CACHE_DRY_RUN:-0}" == "1" ]]; then
  echo "[bootstrap] REPRO_CACHE_DRY_RUN=1 cannot produce declared outputs" >&2
  exit 2
fi

: "${SOURCE_DATE_EPOCH:=1735689600}"
: "${LC_ALL:=C}"
: "${TZ:=UTC}"
export SOURCE_DATE_EPOCH LC_ALL TZ

VENDOR="${1:?usage: build-hex0.sh <vendor-dir> <out-dir>}"
OUT="${2:?usage: build-hex0.sh <vendor-dir> <out-dir>}"

VENDOR_ABS="$(cd "$VENDOR" && pwd)"
mkdir -p "$OUT"
OUT_ABS="$(cd "$OUT" && pwd)"

echo "[build-hex0] VENDOR_ABS=$VENDOR_ABS"
echo "[build-hex0] OUT_ABS=$OUT_ABS"

# ---- A3 P3 cache prelude ---------------------------------------------------
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_repo_root="$(cd "${_script_dir}/../../../.." && pwd)"
# shellcheck source=/dev/null
source "${_repo_root}/recipes/cache/scripts/cache-helper.sh"

# The key file names the finished output beside it: a restored cache
# hit or the postlude writes it, so drop an earlier run's key first.
rm -f "${OUT_ABS}/.cache-key.hex"
if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then
  # The identity covers what reaches the build: each --input's content and
  # the environment (cache-helper.sh). hex0 builds on no earlier phase.
  cache_phase_prepare "${BASH_SOURCE[0]}" "${OUT_ABS}" \
    --package-name=hex0 \
    --package-version=stage0-posix-Release_1.9.1 \
    --toolchain-name=stage0-posix \
    --toolchain-version=Release_1.9.1 \
    --input="${VENDOR_ABS}/hex0-seed.AMD64.bin" \
    --input="${VENDOR_ABS}/minimal-bootstrap-sources.tar.gz" \
    || exit $?
  echo "[build-hex0] cache-entry-key=${CACHE_KEY_HEX}"
  if [[ "${CACHE_HIT}" == "1" ]]; then
    if [[ -f "${OUT_ABS}/prefix/hex0" ]]; then
      mv "${OUT_ABS}/prefix/hex0" "${OUT_ABS}/hex0"
      rm -rf "${OUT_ABS}/prefix"
      sha256sum "${OUT_ABS}/hex0" | awk '{print $1}' > "${OUT_ABS}/hex0.sha256"
      echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"
      echo "[cache hit] hex0 from cache; sha256=$(cat "${OUT_ABS}/hex0.sha256")"
      exit 0
    fi
    echo "[build-hex0] cache hit produced unexpected prefix shape; rebuilding"
    rm -rf "${OUT_ABS}/prefix"
  else
    echo "[build-hex0] cache miss; proceeding with build."
  fi
fi
# ---- /A3 P3 cache prelude --------------------------------------------------

WORK="$(mktemp -d -t reproos-r4a-hex0-XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
echo "[build-hex0] WORK=$WORK"

# Stage seed + source
cp "$VENDOR_ABS/hex0-seed.AMD64.bin" "$WORK/hex0-seed"
chmod +x "$WORK/hex0-seed"

tar -xzf "$VENDOR_ABS/minimal-bootstrap-sources.tar.gz" -C "$WORK"
SRC="$WORK/stage0-posix"

if [ ! -f "$SRC/AMD64/hex0_AMD64.hex0" ]; then
  echo "[build-hex0] ERROR: expected $SRC/AMD64/hex0_AMD64.hex0 missing" >&2
  exit 1
fi

echo "[build-hex0] running hex0-seed against $SRC/AMD64/hex0_AMD64.hex0"
"$WORK/hex0-seed" "$SRC/AMD64/hex0_AMD64.hex0" "$OUT_ABS/hex0"
chmod +x "$OUT_ABS/hex0"

sha256sum "$OUT_ABS/hex0" | awk '{print $1}' > "$OUT_ABS/hex0.sha256"
echo "[build-hex0] hex0 sha256: $(cat "$OUT_ABS/hex0.sha256")"
echo "[build-hex0] hex0 size:   $(stat -c %s "$OUT_ABS/hex0")"

# ---- A3 P3 cache postlude ---------------------------------------------------
if [[ -n "${CACHE_KEY_HEX:-}" ]]; then
  cache_phase_publish "${OUT_ABS}/hex0"
  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"
fi
# ---- /A3 P3 cache postlude --------------------------------------------------
