#!/usr/bin/env bash
# Build and run the netFetch egress proxy's fuzz target (SEC-865 evidence).
#
#   tests/fuzz/run_net_proxy_fuzz.sh <seconds> <work dir>
#
# Builds tests/fuzz/net_proxy_fuzz.c with libFuzzer, ASan and UBSan (clang,
# from the dev shell), seeds the corpus from tests/fuzz/net_proxy_seeds/, and
# runs for <seconds> with every finding written to <work dir>/artifacts. The
# corpus the run grew stays in <work dir>/corpus. Exits non-zero when the
# fuzzer found a crash, a sanitizer report or a failed property.
set -euo pipefail
secs=${1:?seconds}
work=${2:?work dir}
here=$(cd "$(dirname "$0")" && pwd)
c=$here/../../libs/repro_build_engine/c
mkdir -p "$work/corpus" "$work/artifacts"
cp -n "$here"/net_proxy_seeds/* "$work/corpus/" 2>/dev/null || true
clang -g -O1 -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined \
  -I"$c" "$here/net_proxy_fuzz.c" "$c/net_http_head.c" "$c/net_destinations.c" \
  -o "$work/net_proxy_fuzz"
echo "built $work/net_proxy_fuzz with $(clang --version | head -1)"
"$work/net_proxy_fuzz" -max_total_time="$secs" -max_len=8192 -timeout=10 \
  -print_final_stats=1 -artifact_prefix="$work/artifacts/" "$work/corpus" \
  2>&1 | tee "$work/fuzz.log" | grep -E "^#[0-9]+ +(pulse|DONE|INITED)|ERROR|SUMMARY|property failed|stat::" || true
status=${PIPESTATUS[0]}
echo "corpus: $(ls "$work/corpus" | wc -l) inputs; artifacts: $(ls "$work/artifacts" | wc -l)"
exit "$status"
