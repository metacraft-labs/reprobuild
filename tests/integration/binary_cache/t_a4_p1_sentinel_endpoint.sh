#!/usr/bin/env bash
# t_a4_p1_sentinel_endpoint.sh — A4 P1 integration gate.
#
# Exercises the four sentinel REST operations end-to-end against a
# freshly-provisioned in-process daemon. POST and DELETE carry the
# sentinel bearer token that a2_start_server provisions:
#
#   -  the daemon's start-up: no token -> writes off; a missing, group-
#      readable or directory token file -> exit 2; a valid one -> writes on
#   0. POST /sentinel/<key> without the token  -> 401
#   1. POST /sentinel/<key> with producer A    -> 201
#   2. GET  /sentinel/<key>                     -> 200, TTL > 0,
#                                                 X-Repro-Sentinel-Producer = producer-a
#   3. POST /sentinel/<key> with producer B    -> 409
#   4. DELETE /sentinel/<key>                    -> 200
#   5. GET  /sentinel/<key>                     -> 404
#   6. POST /sentinel/<key> with TTL=1s         -> 201
#   7. sleep 2.5s
#   8. GET  /sentinel/<key>                     -> 404 (expired; lazy sweep)
#   9. POST /sentinel/<key> (same key)          -> 201 (overwrites expired)
#
# Plus a publish auto-release leg: POST sentinel, publish a manifest
# under the same entry-key with the SAME producer header, GET sentinel
# -> 404. (We exercise the auto-release path via the same
# a2_publish_helper used by the A2.5 / A3 tests; the helper passes
# through the X-Repro-Producer header when given --producer.)

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/common.sh"

trap a2_stop_server EXIT
a2_start_server

if [[ "${A2_REMOTE:-0}" == "1" && -z "${A2_SENTINEL_TOKEN:-}" ]]; then
  # A remote cache refuses every sentinel write until it has a token, and
  # this test needs one to claim anything.
  echo "SKIP (NOT RUN): t_a4_p1_sentinel_endpoint needs REPRO_BINARY_CACHE_SENTINEL_TOKEN for a remote cache" >&2
  exit 0
fi

if [[ "${A2_REMOTE:-0}" != "1" ]]; then
  # Start-up checks: the daemon reads the token before it serves, refuses to
  # start on a token file that fails a check, and with no token at all starts
  # with sentinel writes off. `--once` loads the configuration (the token
  # included) and exits without serving.
  daemon="$(a2_daemon_binary)"
  # On a Windows host the daemon takes Windows paths (`cygpath -w`; a
  # no-op elsewhere) and checks no owner or mode on the token file.
  winpath() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
  once() { # once <root> [args...]: run the daemon once; prints rc, keeps stderr in <root>/once.log
    local root=$1; shift
    local rc=0
    "$daemon" --root="$(winpath "$root")" --listen=127.0.0.1:0 --once "$@" >/dev/null 2>"$root.once.log" || rc=$?
    echo "$rc"
  }
  r0="$(mktemp -d -t rbc-a4p1-start-XXXXXX)"
  [[ "$(once "$r0/none")" == 0 ]] || a2_fail "a daemon with no token file should start"
  grep -q "sentinel writes DISABLED" "$r0/none.once.log" || a2_fail "a daemon with no token should report sentinel writes off"
  [[ "$(once "$r0/missing" --sentinel-token-file="$(winpath "$r0/no-such-token")")" == 2 ]] \
    || a2_fail "a daemon given a missing token file should exit 2"
  mkdir -p "$r0/loose/trust"
  printf '%s\n' "$A2_SENTINEL_TOKEN" > "$r0/loose/trust/sentinel-token"
  chmod 0640 "$r0/loose/trust/sentinel-token"
  # POSIX only: the Windows build checks no mode. (The harness names the
  # daemon `.exe` on every host, so the host decides, not the name.)
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) ;;
    *) [[ "$(once "$r0/loose")" == 2 ]] || a2_fail "a daemon whose token file is group-readable should exit 2" ;;
  esac
  mkdir -p "$r0/dir/trust/sentinel-token"
  [[ "$(once "$r0/dir")" == 2 ]] || a2_fail "a daemon whose token path is a directory should exit 2"
  mkdir -p "$r0/good/trust"
  (umask 077 && printf '%s\n' "$A2_SENTINEL_TOKEN" > "$r0/good/trust/sentinel-token")
  [[ "$(once "$r0/good")" == 0 ]] || a2_fail "a daemon with a valid token file should start"
  grep -q "sentinel writes ENABLED" "$r0/good.once.log" || a2_fail "a daemon with a token should report sentinel writes on"
  rm -rf "${r0:?}"
fi

KEY="$(printf '%064s' '' | tr ' ' 'a')"  # 64 hex 'a' chars

# 0) Without the token the daemon (which read it from <root>/trust/
#    sentinel-token) refuses the claim and records nothing.
status="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST \
  --data "" \
  -H "X-Repro-Producer: producer-a" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "401" ]]; then
  a2_fail "a claim without the sentinel token should return 401, got $status"
fi

# 1) Fresh claim
status="$(curl -fsS -o /dev/null -w '%{http_code}' \
  -X POST -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  --data "" \
  -H "X-Repro-Producer: producer-a" \
  -H "X-Repro-Sentinel-TTL: 60" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "201" ]]; then
  a2_fail "fresh claim should return 201, got $status"
fi

# 2) GET sees the claim
body_file="$(mktemp)"
hdr_file="$(mktemp)"
status="$(curl -fsS -D "$hdr_file" -o "$body_file" -w '%{http_code}' \
  "$A2_BASE_URL/sentinel/$KEY")"
if [[ "$status" != "200" ]]; then
  a2_fail "GET on live sentinel should return 200, got $status"
fi
remain="$(cat "$body_file" | tr -d '\r\n ')"
if [[ -z "$remain" ]] || [[ "$remain" -lt 1 ]]; then
  a2_fail "remaining TTL should be > 0, got '$remain'"
fi
prod_hdr="$(grep -i '^x-repro-sentinel-producer:' "$hdr_file" | tr -d '\r' | awk -F': ' '{print $2}')"
if [[ "$prod_hdr" != "producer-a" ]]; then
  a2_fail "GET should echo producer header = producer-a, got '$prod_hdr'"
fi

# 3) Conflict from a different producer
status="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  --data "" \
  -H "X-Repro-Producer: producer-b" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "409" ]]; then
  a2_fail "second-claim by different producer should return 409, got $status"
fi

# 4) Release
status="$(curl -fsS -o /dev/null -w '%{http_code}' \
  -X DELETE -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "200" ]]; then
  a2_fail "DELETE on live sentinel should return 200, got $status"
fi

# 5) GET sees the absence
status="$(curl -sS -o /dev/null -w '%{http_code}' \
  "$A2_BASE_URL/sentinel/$KEY")"
if [[ "$status" != "404" ]]; then
  a2_fail "GET on released sentinel should return 404, got $status"
fi

# 6) Short-TTL claim
status="$(curl -fsS -o /dev/null -w '%{http_code}' \
  -X POST -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  --data "" \
  -H "X-Repro-Producer: producer-a" \
  -H "X-Repro-Sentinel-TTL: 1" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "201" ]]; then
  a2_fail "TTL=1 fresh claim should return 201, got $status"
fi

# 7) Sleep past TTL
sleep 2

# 8) Lazy-sweep eviction on GET
status="$(curl -sS -o /dev/null -w '%{http_code}' \
  "$A2_BASE_URL/sentinel/$KEY")"
if [[ "$status" != "404" ]]; then
  a2_fail "GET past TTL should return 404 (lazy sweep), got $status"
fi

# 9) Reclaim after expiry
status="$(curl -fsS -o /dev/null -w '%{http_code}' \
  -X POST -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  --data "" \
  -H "X-Repro-Producer: producer-c" \
  -H "X-Repro-Sentinel-TTL: 30" \
  "$A2_BASE_URL/sentinel/$KEY" || echo "ERR")"
if [[ "$status" != "201" ]]; then
  a2_fail "reclaim after expiry should return 201, got $status"
fi

# Clean up the synthetic key.
curl -fsS -X DELETE -H "Authorization: Bearer $A2_SENTINEL_TOKEN" "$A2_BASE_URL/sentinel/$KEY" > /dev/null

# 10) Publish auto-release leg.
# Publish goes through the helper which derives the entry-key from
# the package metadata; we issue a claim under a known producer with
# the SAME key the helper will derive, then verify publish drops it.

# Helper publishes a manifest and prints its entry-key hex. We claim
# the sentinel under that key with --producer=producer-publish, then
# the second helper invocation in publish-mode releases on success.
PUBLISH_HEX="$(a2_publish_entry p1-auto-release 1.0.0 sentinel-payload)"
if [[ -z "$PUBLISH_HEX" ]]; then
  a2_fail "publish helper produced empty entry-key"
fi
# Re-publish with producer header — but the helper doesn't send it.
# Instead, do an end-to-end test directly: claim then publish via
# helper that DOES carry the producer header (helper supports
# --producer flag for the A4 auto-release check).
KEY2="$PUBLISH_HEX"
curl -fsS -o /dev/null -X POST -H "Authorization: Bearer $A2_SENTINEL_TOKEN" \
  --data "" \
  -H "X-Repro-Producer: producer-publish" \
  "$A2_BASE_URL/sentinel/$KEY2"

# Re-publish the same manifest with the auto-release producer header.
a2_publish_entry_with_producer p1-auto-release 1.0.0 sentinel-payload producer-publish > /dev/null

status="$(curl -sS -o /dev/null -w '%{http_code}' \
  "$A2_BASE_URL/sentinel/$KEY2")"
if [[ "$status" != "404" ]]; then
  a2_fail "publish should auto-release sentinel for matching producer (key=$KEY2), got $status"
fi

a2_ok "t_a4_p1_sentinel_endpoint: claim+GET+conflict+release+TTL-expiry+publish-auto-release all PASS"
