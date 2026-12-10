#!/bin/sh
# sandbox_publication_interrupt.sh - adversarial test of the Sandbox-MVP
# orchestrators' publication rule: a per-package prefix
# (`sha256-<sha>-<pkg>/`) or a composed tree (`composed-<digest>/`) is a
# cache hit only once it is complete.
#
# The rule is stated in tools/multi-distro-harness/README.md, section
# "Sandbox-MVP M5 - Closure dedup + cold/warm profile", paragraph
# "Publication rule": unpack (or link) into a `<final>.tmp-<pid>/` staging
# directory beside the destination, rename it onto the final name only after
# it is complete, and ignore leftover staging directories.
#
# For each orchestrator named on the command line (default: apt dnf pacman),
# always with `--no-exec` and a fresh store per case:
#
#   control    realize, then realize again. The second run reports the
#              victim package's prefix as a cache hit. The complete victim
#              prefix and the complete composed tree of this run are the
#              reference: their entry count and their file manifest.
#   unpack     realize as the leader of a new session, and SIGKILL the whole
#              session while the victim package is being unpacked: its
#              `data/` directory (final or staging) holds at least one entry
#              but fewer than the complete prefix. Realize again against the
#              same store and assert that the rerun does NOT report the
#              victim as a cache hit, and that the composed tree it reports
#              has exactly the reference manifest.
#   compose    with every prefix realized and no composed tree, realize and
#              SIGKILL the session while the composed tree (final or
#              staging) holds some but not all of its entries. Realize again
#              and assert that the rerun does NOT report a composed cache
#              hit, and that its composed tree has the reference manifest.
#
# The kill lands at a moment the test observes, so each attempt is a race.
# An attempt in which the run finished first, or in which the directory was
# complete by the time the kill took effect, did not provoke the condition
# and is retried with a fresh store (SANDBOX_PUBLICATION_ATTEMPTS, default
# 20). If no attempt provokes it the case is INCONCLUSIVE and the script
# exits 2: it never passes a case it could not provoke.
#
# Fixtures are those of tools/multi-distro-harness/tests/sandbox_m{2,3,4}_*.sh:
#
#   apt     snapshot.debian.org 20260101T000000Z bookworm, hello; victim libc6
#   dnf     Fedora 39 archive, hello; victim glibc
#   pacman  Arch archive 2025/01/01 core, bash; victim glibc
#
# No mocks: the orchestrators run unmodified against the real mirrors.
# Needs network access to those mirrors, `setsid`, and each orchestrator's
# own tools (curl, sha256sum, dpkg-deb or ar+tar; rpm2cpio + cpio + python3;
# tar + zstd). Bubblewrap is not needed. Linux only. Run by hand:
#
#   sh tools/sandbox-harness/tests/sandbox_publication_interrupt.sh [apt|dnf|pacman ...]
#
# Exit: 0 every case passed; 1 a case failed; 2 a case was inconclusive.

set -u

here=$(cd "$(dirname "$0")" && pwd)
harness_dir=$(cd "$here/.." && pwd)
attempts_max="${SANDBOX_PUBLICATION_ATTEMPTS:-20}"
scratch_root=$(mktemp -d "${TMPDIR:-/tmp}/sandbox_publication_interrupt.XXXXXX")
trap 'rm -rf "$scratch_root"' EXIT
trap 'exit 130' INT TERM

if ! command -v setsid >/dev/null 2>&1; then
  echo "sandbox_publication_interrupt: INCONCLUSIVE - setsid missing" >&2
  exit 2
fi

failures=0
inconclusive=0

say() { echo "sandbox_publication_interrupt: $*"; }

victim_of() {
  case "$1" in
    apt) echo libc6 ;;
    dnf|pacman) echo glibc ;;
    *) echo "sandbox_publication_interrupt: unknown orchestrator '$1'" >&2
       exit 2 ;;
  esac
}

# run_orchestrator <kind> <store> [wrapper...]: execs the orchestrator
# behind the optional wrapper command (callers run it in a subshell).
run_orchestrator() {
  kind=$1; store=$2; shift 2
  case "$kind" in
    apt)
      exec "$@" sh "$harness_dir/apt_mvp.sh" --snapshot=20260101T000000Z \
        --codename=bookworm --package=hello --store-root="$store" --no-exec ;;
    dnf)
      exec "$@" sh "$harness_dir/dnf_mvp.sh" --release=39 --arch=x86_64 \
        --package=hello --store-root="$store" --no-exec ;;
    pacman)
      exec "$@" sh "$harness_dir/pacman_mvp.sh" --date=2025/01/01 \
        --repo=core --arch=x86_64 --package=bash --store-root="$store" \
        --no-exec ;;
  esac
}

# realize <kind> <store> <log>: one complete realize; returns its status.
realize() {
  ( run_orchestrator "$1" "$2" ) > "$3" 2>&1
}

entry_count() {
  find "$1" -mindepth 1 2>/dev/null | wc -l
}

manifest() {
  ( cd "$1" && find . -mindepth 1 | LC_ALL=C sort )
}

# composed_root_of <log>: the composed tree the run reports.
composed_root_of() {
  sed -n 's/.*composed_root=\([^)]*\)).*/\1/p' "$1" | tail -n 1
}

# partial_dir <complete-count> <dir...>: prints the first existing directory
# that holds at least one entry but fewer than <complete-count>.
partial_dir() {
  limit=$1; shift
  for d in "$@"; do
    [ -d "$d" ] || continue
    c=$(entry_count "$d")
    if [ "$c" -gt 0 ] && [ "$c" -lt "$limit" ]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}

# interrupt <kind> <store> <log> <complete-count> <glob...>: start a realize
# as the leader of a new session and SIGKILL the whole session (the
# orchestrator and its unpack pipeline) as soon as partial_dir sees a
# partial directory among the globs, which are expanded afresh on every
# poll. Prints the directory and returns 0 when the kill left it partial;
# returns 1 when the run finished first or the directory was complete by
# the time the kill took effect.
interrupt() {
  kind=$1; store=$2; log=$3; limit_i=$4; shift 4
  sid_file="$store.sid"
  rm -f "$sid_file"
  ( run_orchestrator "$kind" "$store" \
      setsid sh -c 'echo $$ > "$1"; shift; exec "$@"' sh "$sid_file" \
  ) > "$log" 2>&1 &
  pid=$!
  seen=''
  sid=''
  while kill -0 "$pid" 2>/dev/null; do
    if seen=$(eval "partial_dir $limit_i $*"); then
      sid=$(cat "$sid_file" 2>/dev/null)
      case "$sid" in
        ''|*[!0-9]*|0|1) sid='' ;;
        *) kill -9 "-$sid" 2>/dev/null ;;
      esac
      break
    fi
  done
  wait "$pid" 2>/dev/null
  # Wait (bounded) until no member of the killed session is left.
  n=0
  while [ -n "$sid" ] && [ "$n" -lt 200 ] && kill -0 "-$sid" 2>/dev/null; do
    sleep 0.05; n=$((n + 1))
  done
  rm -f "$sid_file"
  if [ -n "$sid" ] && [ -n "$seen" ] && [ -d "$seen" ]; then
    c=$(entry_count "$seen")
    if [ "$c" -lt "$limit_i" ]; then
      echo "$seen ($c of $limit_i entries)"
      return 0
    fi
  fi
  return 1
}

# check_rerun <kind> <store> <hit-regex> <label>: realize again; assert that
# no output line matches <hit-regex> and that the composed tree has the
# reference manifest. Returns 0 on pass, 1 on failure.
check_rerun() {
  kind=$1; store=$2; hit_re=$3; label=$4
  log="$scratch_root/$kind-$label-rerun.log"
  realize "$kind" "$store" "$log"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    say "  [$kind/$label] FAIL - rerun exited rc=$rc; tail:"
    tail -n 20 "$log" | sed 's/^/      /'
    return 1
  fi
  ok=0
  if grep -Eq "$hit_re" "$log"; then
    say "  [$kind/$label] FAIL - rerun reported the interrupted directory as a cache hit:"
    grep -E "$hit_re" "$log" | sed 's/^/      /'
    ok=1
  fi
  composed=$(composed_root_of "$log")
  if [ -z "$composed" ] || [ ! -d "$composed" ]; then
    say "  [$kind/$label] FAIL - rerun reported no composed tree"
    return 1
  fi
  manifest "$composed" > "$scratch_root/$kind-$label.manifest"
  if ! cmp -s "$scratch_root/$kind-reference.manifest" \
      "$scratch_root/$kind-$label.manifest"; then
    missing=$(LC_ALL=C comm -23 "$scratch_root/$kind-reference.manifest" \
      "$scratch_root/$kind-$label.manifest" | wc -l)
    extra=$(LC_ALL=C comm -13 "$scratch_root/$kind-reference.manifest" \
      "$scratch_root/$kind-$label.manifest" | wc -l)
    say "  [$kind/$label] FAIL - composed tree is incomplete: $missing of $ref_composed_count reference entries missing, $extra extra; e.g. missing:"
    LC_ALL=C comm -23 "$scratch_root/$kind-reference.manifest" \
      "$scratch_root/$kind-$label.manifest" | grep 'libc\.so\.6$' | sed 's/^/      /'
    LC_ALL=C comm -23 "$scratch_root/$kind-reference.manifest" \
      "$scratch_root/$kind-$label.manifest" | tail -n 3 | sed 's/^/      /'
    ok=1
  fi
  if [ "$ok" -eq 0 ]; then
    say "  [$kind/$label] PASS - rerun re-realized it; composed tree matches the reference ($ref_composed_count entries)"
  fi
  return "$ok"
}

# ----------------------------------------------------------------------
# Cases.
# ----------------------------------------------------------------------

case_control() {
  kind=$1
  store="$scratch_root/$kind-control/store"
  mkdir -p "$store"
  if ! realize "$kind" "$store" "$scratch_root/$kind-control-first.log"; then
    say "  [$kind/control] FAIL - first realize failed; tail:"
    tail -n 20 "$scratch_root/$kind-control-first.log" | sed 's/^/      /'
    return 1
  fi
  log="$scratch_root/$kind-control-rerun.log"
  if ! realize "$kind" "$store" "$log"; then
    say "  [$kind/control] FAIL - rerun failed"
    return 1
  fi
  if ! grep -Eq "cache hit at .*-${victim}\$" "$log"; then
    say "  [$kind/control] FAIL - the complete $victim prefix was not a cache hit on rerun"
    return 1
  fi
  ref_prefix_count=0
  for d in "$store"/sha256-*-"$victim"/data; do
    [ -d "$d" ] && ref_prefix_count=$(entry_count "$d")
  done
  composed=$(composed_root_of "$log")
  if [ "$ref_prefix_count" -lt 2 ] || [ -z "$composed" ] || [ ! -d "$composed" ]; then
    say "  [$kind/control] FAIL - no complete $victim prefix or composed tree to use as reference"
    return 1
  fi
  manifest "$composed" > "$scratch_root/$kind-reference.manifest"
  ref_composed_count=$(wc -l < "$scratch_root/$kind-reference.manifest")
  say "  [$kind/control] PASS - complete prefix is a cache hit (reference: $victim prefix $ref_prefix_count entries, composed tree $ref_composed_count entries)"
  rm -rf "${store%/store}"
  return 0
}

case_unpack() {
  kind=$1
  attempt=1
  while [ "$attempt" -le "$attempts_max" ]; do
    store="$scratch_root/$kind-unpack-$attempt/store"
    mkdir -p "$store"
    log="$scratch_root/$kind-unpack-interrupted.log"
    if seen=$(interrupt "$kind" "$store" "$log" "$ref_prefix_count" \
        "\"\$store\"/sha256-*-${victim}/data" \
        "\"\$store\"/sha256-*-${victim}.tmp-*/data"); then
      say "  [$kind/unpack] attempt $attempt: SIGKILL while unpacking $victim; left ${seen#"$store"/}"
      check_rerun "$kind" "$store" "cache hit at .*-${victim}\$" unpack
      rc=$?
      rm -rf "${store%/store}"
      return "$rc"
    fi
    rm -rf "${store%/store}"
    attempt=$((attempt + 1))
  done
  say "  [$kind/unpack] INCONCLUSIVE - no attempt in $attempts_max caught the unpack of $victim"
  return 2
}

case_compose() {
  kind=$1
  store="$scratch_root/$kind-compose/store"
  mkdir -p "$store"
  if ! realize "$kind" "$store" "$scratch_root/$kind-compose-prime.log"; then
    say "  [$kind/compose] FAIL - priming realize failed"
    return 1
  fi
  attempt=1
  while [ "$attempt" -le "$attempts_max" ]; do
    # Every prefix stays realized; only composed trees (and any staging
    # copies of them) go, so the next realize goes straight to composing.
    rm -rf "$store"/composed-*
    log="$scratch_root/$kind-compose-interrupted.log"
    if seen=$(interrupt "$kind" "$store" "$log" "$ref_composed_count" \
        "\"\$store\"/composed-*"); then
      say "  [$kind/compose] attempt $attempt: SIGKILL while composing; left ${seen#"$store"/}"
      check_rerun "$kind" "$store" "composed FHS tree cache hit" compose
      rc=$?
      rm -rf "${store%/store}"
      return "$rc"
    fi
    attempt=$((attempt + 1))
  done
  say "  [$kind/compose] INCONCLUSIVE - no attempt in $attempts_max caught the compose"
  rm -rf "${store%/store}"
  return 2
}

record() {
  case "$1" in
    0) ;;
    2) inconclusive=$((inconclusive + 1)) ;;
    *) failures=$((failures + 1)) ;;
  esac
}

[ $# -gt 0 ] || set -- apt dnf pacman

for kind in "$@"; do
  victim=$(victim_of "$kind") || exit 2
  say "$kind (victim $victim)"
  case_control "$kind"; rc=$?; record "$rc"
  if [ "$rc" -ne 0 ]; then
    say "  [$kind] interrupt cases not run: the control did not pass"
    continue
  fi
  case_unpack "$kind"; record $?
  case_compose "$kind"; record $?
done

if [ "$failures" -gt 0 ]; then
  say "FAIL ($failures failed, $inconclusive inconclusive)"
  exit 1
fi
if [ "$inconclusive" -gt 0 ]; then
  say "INCONCLUSIVE ($inconclusive case(s) could not be provoked)"
  exit 2
fi
say "OK"
exit 0
