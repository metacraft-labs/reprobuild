#!/bin/sh
set -e
# ---- A3 P5 cache prelude (auto-wired) ----
# Hardcoded-prefix R7+ wiring: prefix derived from --prefix= line.
__R7_OUT_ABS="/tmp/r7-build/libxcrypt"
# The key file names the finished output beside it: a restored cache
# hit or the postlude writes it, so drop an earlier run's key first.
rm -f "$__R7_OUT_ABS/.cache-key.hex"
__R7_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd 2>/dev/null || echo "")"
if [ -n "$__R7_REPO_ROOT" ] && [ -f "$__R7_REPO_ROOT/recipes/cache/scripts/cache-helper.sh" ]; then
  # shellcheck source=/dev/null
  . "$__R7_REPO_ROOT/recipes/cache/scripts/cache-helper.sh"
  if cache_repro_binary_cache_client_bin >/dev/null 2>&1; then
    OUT_ABS="$__R7_OUT_ABS"
    mkdir -p "$OUT_ABS"
    # The identity covers what reaches the build: each --input's content,
    # the environment (cache-helper.sh) and each earlier phase's key, whose
    # missing key file stops the build rather than drop the dependency.
    cache_phase_prepare "${BASH_SOURCE[0]}" "$OUT_ABS" \
      --package-name=libxcrypt \
      --package-version=4.4.36 \
      --toolchain-name=gcc-wrapper \
      --toolchain-version=1.0 \
      --input="/tmp/r7-src/libxcrypt-4.5.2.tar.xz" \
      --input="/tmp/r7-build/wrapper/bin/gcc-glibc" \
      --dep-key-file="/tmp/r5-build/gcc152/.cache-key.hex" \
      --dep-key-file="/tmp/r6-build/glibc/.cache-key.hex" \
      --dep-key-file="/tmp/r5-build/binutils-final/.cache-key.hex" \
      || exit $?
    echo "[cache] libxcrypt cache-entry-key=${CACHE_KEY_HEX}"
    if [ "${CACHE_HIT}" = "1" ]; then
      if [ -d "$OUT_ABS/prefix" ]; then
        cp -a "$OUT_ABS/prefix/." "$OUT_ABS/"
        rm -rf "$OUT_ABS/prefix"
        echo "${CACHE_KEY_HEX}" > "$OUT_ABS/.cache-key.hex"
        echo "[cache hit] libxcrypt from cache"
        exit 0
      fi
      rm -rf "$OUT_ABS/prefix"
    fi
  fi
fi
# ---- /A3 P5 cache prelude --------------------
export SOURCE_DATE_EPOCH=1735689600 LC_ALL=C TZ=UTC
export PATH=/tmp/r7-build/wrapper/bin:/tmp/r5-build/binutils-final/bin:/usr/bin:/bin
cd /tmp/r7-src
rm -rf libxcrypt-4.5.2
tar xf libxcrypt-4.5.2.tar.xz
cd libxcrypt-4.5.2
export CC=/tmp/r7-build/wrapper/bin/gcc-glibc
./configure \
  --prefix=/tmp/r7-build/libxcrypt \
  --disable-static \
  --enable-hashes=strong,glibc \
  --enable-obsolete-api=glibc \
  --disable-failure-tokens \
  >/tmp/r7-build/libxcrypt-configure.log 2>&1
echo "configure rc=$?"
make -j$(nproc) >/tmp/r7-build/libxcrypt-make.log 2>&1
echo "make rc=$?"
make install >/tmp/r7-build/libxcrypt-install.log 2>&1
echo "install rc=$?"
ls /tmp/r7-build/libxcrypt/lib /tmp/r7-build/libxcrypt/include 2>&1

# ---- A3 P5 cache postlude (auto-wired) ----
if [ -n "${CACHE_KEY_HEX:-}" ]; then
  cache_phase_publish "${OUT_ABS}" || true
  echo "${CACHE_KEY_HEX}" > "${OUT_ABS}/.cache-key.hex"
fi
# ---- /A3 P5 cache postlude -------------------
