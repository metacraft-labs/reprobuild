#!/usr/bin/env bash
# `nim check` of every library and entry point.
#   check_nim_sources.sh                      run the sweep
#   check_nim_sources.sh --check-peaks FILE   compare measured peaks with what
#                                             each check reserves (see
#                                             scripts/measure_nim_check.sh)
set -euo pipefail

mkdir -p build/nimcache

# Keep standalone ``nim check`` invocations on the same source-path resolver
# as the app build and test-suite entry points, so a package resolves even
# when its sibling checkout is absent and the dev shell supplies it from the
# Nix store.
# shellcheck source=scripts/source_paths.sh
source scripts/source_paths.sh
# ``repro_project_dsl`` imports the ``clispec`` package (nim-cli-spec).
export CLI_SPEC_SRC="$(resolve_cli_spec_src)"
# The ``entrypoints`` package (nim-entrypoints).
export ENTRYPOINTS_SRC="$(resolve_entrypoints_src)"
# The ``exec_protocols`` package (nim-exec-protocols), which later revisions
# of both import.
export EXEC_PROTOCOLS_SRC="$(resolve_exec_protocols_src)"
# repro's own command line goes through confutils (nim-confutils).
export CONFUTILS_SRC="$(resolve_confutils_src)"
export BEARSSL_SRC="$(resolve_bearssl_src)"

# Mirror the compile defines used by the real app build in
# scripts/build_apps.sh:
#   --define:reproProviderMode  — gates the repro_provider_runtime
#     re-export inside repro_project_dsl, plus several proc bodies in
#     runtime_provider.nim that the standard provider and trycompile
#     direct providers depend on. Without it, `nim check` on
#     libs/repro_standard_provider/* (and any other lib that walks
#     through buildPackageFragment) reports spurious "undeclared
#     identifier" errors because the visibility of the conditionally-
#     gated symbols differs from a real build.
nim_check_flags=(--define:reproProviderMode)

# Every ``nim check`` below is independent of the others (each has its own
# nimcache), so they run concurrently. Serially the sweep took about five
# minutes on a 32-core machine; concurrently, under one. Each check's output is
# held until all have finished and then printed in list order, so the log reads
# exactly as a serial run's would, and the exit status is non-zero if any check
# failed.
#
# WHO DECIDES HOW MANY RUN AT ONCE. This script runs inside every `git commit`
# (the `just-lint` pre-commit hook), so no caller's wrapper -- a host lock, a
# `-j4`, a memory-capped scope -- covers it. It used to start one check per
# processor, unleased: on a 32-core shared host that was ~20 GB of `nim check`
# per commit, and it took a build host to 5 GB available three times in one
# night (2026-11-25/26). So:
#
#   * Where a RunQuota daemon answers (the caller's RUNQUOTA_SOCKET, the host
#     service, or the user's shared per-user daemon `repro` itself uses; see
#     scripts/lib/runquota_lease_endpoint.sh), every check runs under its own
#     `runquota run` lease of one CPU slot and REPRO_LINT_CHECK_MEM of
#     memory, a sub-lease of one lease that holds the whole sweep (below).
#     The coordinator admits that one against the host's CPU and memory
#     budget together with every other leased build on it, and the checks
#     against its CPU.
#   * Where none answers there is no coordinator to ask, and the sweep runs
#     at most REPRO_LINT_UNLEASED_JOBS_DEFAULT checks at a time -- a fixed
#     bound, not the core count, because the host it runs on may be shared
#     with work nothing here can see.
#
# NEITHER SEES THE MEMORY THIS SWEEP MAY USE. A daemon admits against the
# host's budget and the unleased bound is a count, but a caller can run the
# sweep inside a memory cap -- the fleet's build hosts require
# `systemd-run --user --scope -p MemoryMax=16G` around every Nim step -- and
# a cgroup's `memory.max` is invisible to both. One check per processor was
# OOM-killed 42 s into a commit inside such a scope (measured 2026-11-26),
# and four unleased checks can still meet the three ~6 GiB engine checks
# there. So, in both cases, a check also starts only while its reservation
# (below) plus those of the checks already running fit in the memory
# available when the sweep began: what scripts/test_parallelism.sh measures,
# MemAvailable or the headroom under this process's tightest cgroup
# `memory.max`, whichever is smaller. With nothing running a check always
# starts, so one larger than the whole budget runs alone rather than never.
#
# The bound holds for what the checks reserve, not for what they use, and the
# available memory is read once.
#
# REPRO_LINT_JOBS, when set, is the number started at once, and the bound by
# available memory is then off: the caller has said how many. Where a daemon
# answers the checks still take their leases, so it cannot make more run than
# the lease the sweep runs under has CPUs. That lease's memory bounds them too,
# unless nobody declared it (ONE LEASE, below).
#
# EACH CHECK RESERVES WHAT IT WAS MEASURED TO USE. Measured 2026-12-25 at
# reprobuild f1c24c415 (peak resident set of each `nim check`): 67 of the 70
# checks peaked at 2132 MiB or less (the largest is repro_addon), and the
# three that compile the whole engine at 5523 to 5540 MiB. On another host on
# 2026-11-26, at c618f1c03, it was 2420 MiB for repro_addon and up to 5986 MiB
# for the engine. check_mem_default is the newer figure and 25%, which also
# holds the older one. One reservation for all would either serialise a small host
# behind 7 GiB per check, or under-reserve the engine checks by about 3.5 GiB
# each, so the sweep reserves check_mem_default for a check and
# check_mem_engine for the sources in engine_check_sources. A source that
# grows past check_mem_default is under-reserved until it is listed here;
# `--check-peaks` names it when the checks are measured again. RunQuota
# enforces memory only at admission, so a check that outgrows its reservation
# is not stopped. REPRO_LINT_CHECK_MEM, when set, is every check's reservation
# (a `runquota run --mem` SIZE).
REPRO_LINT_UNLEASED_JOBS_DEFAULT=4
check_mem_default=2688MiB
check_mem_engine=7GiB
engine_check_sources=(
  apps/repro/repro.nim
  apps/reprobuild-helper/reprobuild_helper.nim
  libs/repro_cli_support/src/repro_cli_support.nim
)

# check_mem_for SOURCE: the memory one check of SOURCE reserves.
check_mem_for() {
  local source=$1 engine
  if [[ -n "${REPRO_LINT_CHECK_MEM:-}" ]]; then
    printf '%s\n' "${REPRO_LINT_CHECK_MEM}"
    return
  fi
  for engine in "${engine_check_sources[@]}"; do
    if [[ "${source}" == "${engine}" ]]; then
      printf '%s\n' "${check_mem_engine}"
      return
    fi
  done
  printf '%s\n' "${check_mem_default}"
}

# ONE LEASE FOR THE WHOLE SWEEP. A lease per check alone made the sweep queue
# for the host once per check: on a full host, with a queue that never
# emptied, it lost its place each time and one commit got minutes of CPU in
# hours. So when a daemon answers and no parent lease is visible
# (RUNQUOTA_PARENT_LEASE), this script starts itself again, once, under a
# single `runquota run` lease. It waits for the host once, and every check's
# `runquota run` is then a sub-lease of that lease and never queues on the
# host. Under a parent lease the checks are its sub-leases already, and no
# outer lease is taken.
#
# Its size: sweep_mem holds the largest check with 25% to spare (measured,
# above), or three ordinary ones, and sweep_width_max is that three. It is
# three times check_mem_default: any less and only two would run at a time.
# REPRO_LINT_CHECK_MEM, when set, is also the lease's size, so the checks then
# run one at a time: the way to run the lint on a host whose budget is smaller
# than sweep_mem. REPRO_LINT_JOBS can lower the width, not raise it.
#
# The width is decided once, at the grant: RunQuota gives fewer CPUs when fewer
# are free, and one while the host's CPU pressure is high, and a `runquota run`
# lease does not widen later. The sweep says how many it got.
#
# A SUB-LEASE WAITS FOR ITS PARENT'S CPU, NEVER FOR ITS MEMORY: RunQuota lowers
# a sub-lease's memory to what the parent has free and grants it. So the
# local memory bound also counts the parent's memory
# (RUNQUOTA_PARENT_MEMORY_BYTES), when somebody declared it for work like
# this. The environment does not say who chose the figure: a `runquota run`
# without `--mem` exports 128 MiB, or a little more once RunQuota has learned
# the command's peak, and one nested in another exports 0. Such a figure must
# not serialise the checks, so a parent that could not hold one ordinary check
# bounds nothing. The sweep's own lease always counts.
sweep_mem=8064MiB
sweep_width_max=3

# Set by this script for its second start, and read once: the caller's cgroup
# headroom in MiB, or `none`. Handed over because RunQuota may start the
# command in a cgroup of its own, where the caller's `memory.max` is not
# visible. That it is set says the outer lease was asked for: inside a
# jobserver bridge `runquota run` exports no parent lease, and without this the
# script would start itself again for ever.
sweep_restarted=0
caller_headroom_mb=""
if [[ -n "${REPRO_LINT_SWEEP_HEADROOM_MB:-}" ]]; then
  sweep_restarted=1
  caller_headroom_mb="${REPRO_LINT_SWEEP_HEADROOM_MB}"
  unset REPRO_LINT_SWEEP_HEADROOM_MB
fi

# shellcheck source=scripts/lib/runquota_lease_endpoint.sh
source scripts/lib/runquota_lease_endpoint.sh
leased=0
if runquota_lease_endpoint_find; then
  leased=1
fi
lint_refuse() {
  printf 'check_nim_sources: %s\n' "$*" >&2
  exit 2
}
[[ -z "${REPRO_LINT_JOBS:-}" || "${REPRO_LINT_JOBS}" =~ ^[1-9][0-9]{0,8}$ ]] ||
  lint_refuse "REPRO_LINT_JOBS must be a positive integer (checks at a time); got '${REPRO_LINT_JOBS}'"

# size_mib SIZE: a `runquota run --mem` SIZE (bytes, or a K/M/G/T unit
# with or without `iB`) in MiB, rounded up; fails on anything else.
size_mib() {
  local size=$1 n unit
  [[ "${size}" =~ ^([0-9]{1,12})(B|K|KiB|M|MiB|G|GiB|T|TiB)?$ ]] || return 1
  unit="${BASH_REMATCH[2]}"
  n=$((10#${BASH_REMATCH[1]})) # `08` is eight, not a malformed octal
  case "${unit}" in
    ""|B) printf '%s\n' "$(( (n + 1048575) / 1048576 ))" ;;
    K|KiB) printf '%s\n' "$(( (n + 1023) / 1024 ))" ;;
    M|MiB) printf '%s\n' "${n}" ;;
    G|GiB) printf '%s\n' "$(( n * 1024 ))" ;;
    T|TiB) printf '%s\n' "$(( n * 1024 * 1024 ))" ;;
  esac
}

# sweep_sources: every source the sweep checks, one per line, in its order.
sweep_sources() {
  awk '$1 != "" && $1 !~ /^#/ { sub(/\r$/, "", $1); print "libs/" $1 "/src/" $1 ".nim" }' libs/libraries.txt
  awk '$1 != "" && $1 !~ /^#/ { sub(/\r$/, "", $2); print $2 }' apps/entrypoints.txt
}

# check_peaks FILE: names every check whose measured peak is above what it
# reserves, and every source of the sweep that FILE does not hold. A line of
# FILE is `<peak in KiB> <exit status> <source>`. A check that failed may have
# stopped early, so its peak proves nothing.
check_peaks() {
  local file=$1 kib status source peak limit over=0 seen=0 failed=0 missing
  [[ -r "${file}" ]] || lint_refuse "--check-peaks: cannot read '${file}'"
  # The last line may lack its newline: `read` then fails, but has read it.
  while read -r kib status source || [[ -n "${kib}" ]]; do
    [[ "${kib}" =~ ^[0-9]{1,12}$ && "${status}" =~ ^[0-9]+$ && -n "${source}" ]] ||
      lint_refuse "--check-peaks: not a line of '<KiB> <status> <source>': '${kib} ${status} ${source}'"
    seen=$((seen + 1))
    if (( 10#${status} != 0 )); then
      failed=$((failed + 1))
      printf 'check_nim_sources: %s failed (exit %s), so its peak is not known\n' "${source}" "${status}" >&2
    fi
    peak="$(size_mib "${kib}KiB")"
    limit="$(size_mib "$(check_mem_for "${source}")")"
    if (( peak > limit )); then
      over=$((over + 1))
      printf 'check_nim_sources: %s peaked at %s MiB and reserves %s MiB: list it in engine_check_sources, or raise its figure\n' \
        "${source}" "${peak}" "${limit}" >&2
    fi
  done <"${file}"
  (( seen )) || lint_refuse "--check-peaks: '${file}' holds no check"
  missing="$(sweep_sources | grep -vxF -f <(awk '{ print $3 }' "${file}") || true)"
  if [[ -n "${missing}" ]]; then
    printf 'check_nim_sources: not measured: %s\n' ${missing} >&2
    return 1
  fi
  (( over == 0 && failed == 0 )) || return 1
  printf 'check_nim_sources: each of the %s measured checks fits what it reserves\n' "${seen}"
}
case "${1:-}" in
  "") ;;
  --check-peaks)
    (( $# == 2 )) || lint_refuse "usage: check_nim_sources.sh --check-peaks FILE"
    unset REPRO_LINT_CHECK_MEM
    check_peaks "$2"
    exit
    ;;
  *) lint_refuse "unknown argument '$1'" ;;
esac
if [[ -n "${REPRO_LINT_CHECK_MEM:-}" ]]; then
  size_mib "${REPRO_LINT_CHECK_MEM}" >/dev/null ||
    lint_refuse "REPRO_LINT_CHECK_MEM must be a size such as 2560MiB or 7GiB; got '${REPRO_LINT_CHECK_MEM}'"
fi

# use_lease_endpoint: point this process's RunQuota clients at the daemon found.
use_lease_endpoint() {
  export RUNQUOTA_SOCKET="${RUNQUOTA_LEASE_SOCKET}"
  if [[ -n "${RUNQUOTA_LEASE_SCOPE}" ]]; then
    export RUNQUOTA_ENDPOINT_SCOPE="${RUNQUOTA_LEASE_SCOPE}"
  else
    unset RUNQUOTA_ENDPOINT_SCOPE
  fi
}

# shellcheck source=scripts/test_parallelism.sh
source scripts/test_parallelism.sh

if (( leased && ! sweep_restarted )) && [[ -z "${RUNQUOTA_PARENT_LEASE:-}" ]]; then
  lease_mem="${sweep_mem}"
  lease_width="${sweep_width_max}"
  if [[ -n "${REPRO_LINT_CHECK_MEM:-}" ]]; then
    lease_mem="${REPRO_LINT_CHECK_MEM}"
    lease_width=1
  elif [[ -n "${REPRO_LINT_JOBS:-}" ]] && (( REPRO_LINT_JOBS < lease_width )); then
    lease_width="${REPRO_LINT_JOBS}"
  fi
  headroom_mb="$(reprobuild_cgroup_memory_headroom_mb)"
  [[ "${headroom_mb}" =~ ^[0-9]+$ ]] || headroom_mb=none
  # Said before the request, because `runquota run` says nothing while it
  # waits; and with the way out, because a refusal ends this process there.
  echo "check_nim_sources: waiting for one lease for the whole sweep (1 to ${lease_width} CPUs, ${lease_mem}) from ${RUNQUOTA_LEASE_REASON}. If RunQuota refuses it as larger than the host's budget, set REPRO_LINT_CHECK_MEM to a size that fits: the checks then run one at a time in a lease of that size" >&2
  use_lease_endpoint
  # The learned memory cap stays advisory unless the caller chose a mode: the
  # sweep was never killed for its memory, and its peak follows how many
  # checks fit beside each other, which differs between runs.
  export RUNQUOTA_MEMORY_CAP="${RUNQUOTA_MEMORY_CAP:-advisory}"
  # RUNQUOTA_STRICT, because a daemon that answered a moment ago may be gone:
  # `run` would then start the sweep without the lease it was to wait for.
  RUNQUOTA_STRICT=1 REPRO_LINT_SWEEP_HEADROOM_MB="${headroom_mb}" exec "${RUNQUOTA_LEASE_CLI}" run \
    --width "1:${lease_width}" --mem "${lease_mem}" --expect-mem "${lease_mem}" \
    --stats-key reprobuild/lint-nim-sources --adapter none \
    --project reprobuild --entry-point lint \
    -- "${BASH}" "${BASH_SOURCE[0]}"
fi

if (( leased )); then
  jobs_max="${REPRO_LINT_JOBS:-$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo "${REPRO_LINT_UNLEASED_JOBS_DEFAULT}")}"
  if [[ -n "${REPRO_LINT_CHECK_MEM:-}" ]]; then
    mem_note="${REPRO_LINT_CHECK_MEM} each"
  else
    mem_note="${check_mem_default}, or ${check_mem_engine} for the engine"
  fi
  echo "check_nim_sources: leasing each nim check (1 CPU, ${mem_note}) from ${RUNQUOTA_LEASE_REASON}" >&2
  if [[ -n "${RUNQUOTA_PARENT_LEASE:-}" && "${RUNQUOTA_PARENT_CPU_MILLI:-}" =~ ^[0-9]{1,9}$ ]]; then
    parent_cpus=$((10#${RUNQUOTA_PARENT_CPU_MILLI} / 1000))
    width_note=""
    if (( sweep_restarted && parent_cpus < sweep_width_max )); then
      width_note=" (up to ${sweep_width_max} when the host has the CPUs free and its CPU pressure is low)"
    fi
    echo "check_nim_sources: the lease the sweep runs under has ${parent_cpus} CPU(s), so at most that many checks run at a time${width_note}" >&2
  fi
else
  jobs_max="${REPRO_LINT_JOBS:-${REPRO_LINT_UNLEASED_JOBS_DEFAULT}}"
  echo "check_nim_sources: unleased, at most ${jobs_max} nim checks at a time: ${RUNQUOTA_LEASE_REASON}" >&2
fi

# The memory budget of the local bound, in MiB, or empty when it is off.
budget_mb=""
if [[ -z "${REPRO_LINT_JOBS:-}" ]]; then
  budget_mb="$(reprobuild_available_memory_mb)"
  [[ "${budget_mb}" =~ ^[0-9]+$ ]] || budget_mb=""
  if [[ "${caller_headroom_mb}" =~ ^[0-9]+$ ]] &&
      { [[ -z "${budget_mb}" ]] || (( caller_headroom_mb < budget_mb )); }; then
    budget_mb="${caller_headroom_mb}"
  fi
  if [[ -n "${budget_mb}" ]]; then
    echo "check_nim_sources: and only as many as fit in ${budget_mb} MiB available (MemAvailable, or the cgroup memory.max headroom if smaller), at each check's reservation" >&2
  else
    echo "check_nim_sources: available memory is not measurable; no memory bound beyond the above" >&2
  fi
fi
# The lease's memory bounds the sweep with REPRO_LINT_JOBS set too: that says
# how many checks to start, not that they may outgrow what was reserved. And
# it bounds a restarted sweep that no longer finds the daemon: the memory was
# reserved for it all the same.
if (( leased || sweep_restarted )) && [[ -n "${RUNQUOTA_PARENT_LEASE:-}" &&
    "${RUNQUOTA_PARENT_MEMORY_BYTES:-}" =~ ^[0-9]{1,18}$ ]]; then
  parent_mb=$((10#${RUNQUOTA_PARENT_MEMORY_BYTES} / 1048576))
  one_check_mb="$(size_mib "${REPRO_LINT_CHECK_MEM:-${check_mem_default}}")"
  if (( sweep_restarted || parent_mb >= one_check_mb )) &&
      { [[ -z "${budget_mb}" ]] || (( parent_mb < budget_mb )); }; then
    budget_mb="${parent_mb}"
    echo "check_nim_sources: and only as many as fit in the ${parent_mb} MiB of the lease the sweep runs under" >&2
  fi
fi

# `nim check` evaluates config.nims where git cannot run, so it cannot tell a
# workspace sibling that is behind its pin from one ahead of it, and would
# compile a stale one that `nim c` replaces with the pinned `$<PKG>_SRC`. The
# siblings are judged once here, where git runs, and every check below
# follows that verdict (scripts/lib/sibling_verdicts.sh).
# shellcheck source=scripts/lib/sibling_verdicts.sh
source scripts/lib/sibling_verdicts.sh
judge_config_siblings

# The kernel's count of OOM kills in this process's cgroup subtree, so a
# failure report can say whether memory is why a check died. Empty where there
# is no cgroup v2 ``memory.events``.
oom_kill_count() {
  local rel root
  rel="$(sed -n 's/^0::\(.*\)$/\1/p' /proc/self/cgroup 2>/dev/null | head -n 1)"
  root="$(awk '$3 == "cgroup2" { print $2; exit }' /proc/self/mounts 2>/dev/null || true)"
  [[ -n "${rel}" && -n "${root}" ]] || return 0
  awk '$1 == "oom_kill" { print $2; exit }' "${root}${rel%/}/memory.events" 2>/dev/null || true
}
oom_kills_before="$(oom_kill_count)"

out_dir="$(mktemp -d)"
trap 'rm -rf "${out_dir}"' EXIT
labels=()

# Names a status the way the failure report prints it: an exit above 128 is a
# signal (``bash`` reports a child killed by signal N as 128+N).
describe_status() {
  local status=$1
  if [[ "${status}" =~ ^[0-9]+$ ]] && (( status > 128 )); then
    local sig
    sig="$(kill -l "$((status - 128))" 2>/dev/null || echo "$((status - 128))")"
    printf 'killed by SIG%s, exit %s' "${sig#SIG}" "${status}"
  else
    printf 'exit %s' "${status}"
  fi
}

# Prints, on stderr, the last lines check $1 (its 1-based number; its label is
# ``labels[$1 - 1]``) wrote,
# indented under its entry in a report. Its log lives in ``out_dir``, which is
# deleted when the sweep ends, so for a check that was killed or is being
# stopped this is the only place what it said last survives: a launcher's
# refusal, or the diagnostic it was in the middle of. Who sent a signal cannot
# be recovered afterwards; what the check printed can.
print_last_lines() {
  local log="${out_dir}/$1.log"
  [[ -s "${log}" ]] || return 0
  printf '    its last lines:\n' >&2
  # Each line is cut at 400 bytes, so one huge or binary line cannot flood the
  # report; a report that cannot be written never fails the caller.
  tail -n 20 "${log}" | cut -c1-400 | sed 's/^/      /' >&2 || true
}

# Says, on stderr, whether the kernel OOM-killed anything in this cgroup since
# the sweep started, and which knobs bound the fan-out.
report_oom_kills() {
  local after
  after="$(oom_kill_count)"
  if [[ "${oom_kills_before}" =~ ^[0-9]+$ && "${after}" =~ ^[0-9]+$ ]] &&
      (( after > oom_kills_before )); then
    printf 'check_nim_sources: the kernel OOM killer killed %s process(es) in this cgroup during the sweep (up to %s check(s) at a time, memory budget %s MiB). Set REPRO_LINT_JOBS lower, or REPRO_LINT_CHECK_MEM higher if a check outgrew its reservation.\n' \
      "$((after - oom_kills_before))" "${jobs_max}" "${budget_mb:-none}" >&2
  fi
}

# MiB reserved by each check started and not yet seen to finish, keyed by its
# index; on_signal reads it to tell running checks from waiting ones.
declare -A reserved=()

# A sweep that is itself stopped -- systemd stops a whole scope with
# OOMPolicy=stop when any process in it is OOM-killed, and a commit hook used
# to end on a bare ``Terminated`` -- names the checks it was still running.
stop_wait_seconds=10
kill_wait_seconds=5
# await_checks SECONDS PID...: waits that long at most for the per-check
# subshells PID to end; those that did not are in the caller's `left`.
await_checks() {
  local pid deadline=$((SECONDS + $1))
  shift
  while :; do
    left=()
    for pid in "$@"; do
      if kill -0 "${pid}" 2>/dev/null; then left+=("${pid}"); fi
    done
    if (( ${#left[@]} == 0 || SECONDS >= deadline )); then return; fi
    sleep 0.1
  done
}
on_signal() {
  local sig=$1 n running=()
  trap - TERM INT HUP
  # A check is running when it was started (it holds a reservation) and has
  # not written its status; a check still waiting to start has neither.
  for n in $(printf '%s\n' "${!reserved[@]}" | sort -n); do
    [[ -e "${out_dir}/${n}.status" ]] || running+=("${n}")
  done
  # The checks are stopped BEFORE anything is reported: ``set -e`` holds in
  # this handler too, so a report that cannot be written (stderr gone after
  # a hangup) would otherwise end the handler with the checks still running.
  # Each per-check subshell passes the signal on to the one process it
  # started (see run_check), so signalling the subshells, which are this
  # shell's own jobs, reaches every running check and nothing else.
  local pids
  pids="$(jobs -p)"
  if [[ -n "${pids}" ]]; then
    # shellcheck disable=SC2086 # one pid per word
    kill -TERM ${pids} 2>/dev/null || true
  fi
  {
    printf 'check_nim_sources: terminated by SIG%s with %d check(s) running:\n' "${sig}" "${#running[@]}" >&2
    for n in ${running[@]+"${running[@]}"}; do
      printf '  %s (running)\n' "${labels[$((n - 1))]}" >&2
      print_last_lines "${n}"
    done
    report_oom_kills
  } || true
  # The sweep ends after its checks, so that nothing it started runs on
  # outside its lease. With a limit: a check that ignores TERM is killed.
  local left=()
  # shellcheck disable=SC2086 # one pid per word
  await_checks "${stop_wait_seconds}" ${pids}
  if (( ${#left[@]} )); then
    printf 'check_nim_sources: %d check(s) did not end within %d s of the signal and are killed\n' \
      "${#left[@]}" "${stop_wait_seconds}" >&2 || true
    kill -USR1 "${left[@]}" 2>/dev/null || true
    await_checks "${kill_wait_seconds}" "${left[@]}"
  fi
  if (( ${#left[@]} )); then
    printf 'check_nim_sources: %d killed check(s) did not end and may still run\n' "${#left[@]}" >&2 || true
  fi
  rm -rf "${out_dir}"
  case "${sig}" in INT) exit 130 ;; HUP) exit 129 ;; *) exit 143 ;; esac
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP

# The command that runs one check: `nim check ARGS...`, under a lease when
# there is a daemon to lease from. `runquota run` starts the command only
# once the grant arrives, forwards signals, and exits with the command's
# status; when no lease can be granted it exits non-zero and says why on
# stderr, which lands in that check's log, so the sweep fails visibly rather
# than running the check unadmitted.
#
# It ``exec``s, so it MUST run in a subshell of its own (run_check starts it
# with ``&``): the process it leaves behind is then the check itself, or the
# `runquota run` that forwards signals to it, and a TERM sent to that PID
# stops the check instead of orphaning it. Not `runquota acquire`: it ends on
# a TERM and leaves its command running. RUNQUOTA_STRICT, because `run` would
# otherwise start the check without a lease when the daemon does not answer.
# The stats key names the source in `runquota leases` and keeps its peaks apart.
check_command() {
  local label=$1
  shift
  if (( leased )); then
    use_lease_endpoint
    RUNQUOTA_STRICT=1 exec "${RUNQUOTA_LEASE_CLI}" run \
      --width 1 --mem "$(check_mem_for "${label}")" --adapter none \
      --stats-key "reprobuild/lint-nim-check/${label}" \
      --project reprobuild --entry-point lint \
      -- nim check "$@"
  else
    exec nim check "$@"
  fi
}

# kill_check PID: ends, with SIGKILL, the check that check_command left at PID.
# Under a lease PID is `runquota run`, and killing that would leave the check
# running: its child is killed, and it then ends by itself and gives the lease
# back. Without a child it still waits for its lease, and is killed itself.
kill_check() {
  local pid=$1 below=""
  if (( leased )); then
    below="$(ps -A -o pid= -o ppid= | awk -v parent="${pid}" '$2 == parent { print $1 }' || true)"
  fi
  # shellcheck disable=SC2086 # one pid per word
  kill -KILL ${below:-${pid}} 2>/dev/null || true
}

# Starts check $1 (an index into ``labels``) once it fits: fewer than
# ``jobs_max`` started and unfinished and, under a memory budget, its
# reservation plus those of the others within the budget (or none at all).
run_check() {
  local index=$1
  shift
  local label="${labels[$((index - 1))]}"
  local need=0
  [[ -z "${budget_mb}" ]] || need="$(size_mib "$(check_mem_for "${label}")")"
  while :; do
    local i used=0 n_running=0
    for i in "${!reserved[@]}"; do
      if [[ -e "${out_dir}/${i}.status" ]]; then
        unset 'reserved[$i]'
      else
        used=$((used + reserved[$i]))
        n_running=$((n_running + 1))
      fi
    done
    if (( n_running == 0 )); then
      break
    fi
    if (( n_running < jobs_max )) &&
        { [[ -z "${budget_mb}" ]] || (( used + need <= budget_mb )); }; then
      break
    fi
    # 127: no child is left to wait for, so a check counted as running died
    # without writing its status (its subshell was killed). Nothing will free
    # its reservation, and waiting again would spin; the final report shows
    # its status as missing.
    local waited=0
    wait -n || waited=$?
    if (( waited == 127 )); then
      reserved=()
    fi
  done
  reserved[${index}]="${need}"
  (
    # The check runs as this subshell's child, by PID, so a TERM sent to the
    # subshell by on_signal is passed on to it (`runquota run` forwards it to
    # nim). One that arrives before the check has a PID is passed on once it
    # has. ``wait`` returns early when a trapped signal arrives, so it is
    # repeated until the check has exited.
    child=""
    stopping=0
    trap 'stopping=1; [[ -z "${child}" ]] || kill -TERM "${child}" 2>/dev/null || true' TERM
    trap '[[ -z "${child}" ]] || kill_check "${child}"' USR1
    check_command "${label}" "$@" >"${out_dir}/${index}.log" 2>&1 &
    child=$!
    (( ! stopping )) || kill -TERM "${child}" 2>/dev/null || true
    status=0
    wait "${child}" || status=$?
    while kill -0 "${child}" 2>/dev/null; do
      status=0
      wait "${child}" || status=$?
    done
    echo "${status}" >"${out_dir}/${index}.status" 2>/dev/null || true
  ) &
}

while read -r lib _; do
  case "${lib}" in
    ""|\#*) continue ;;
  esac
  labels+=("libs/${lib}/src/${lib}.nim")
  run_check "${#labels[@]}" \
    "${nim_check_flags[@]}" \
    --nimcache:"build/nimcache/check-${lib}" \
    "libs/${lib}/src/${lib}.nim"
done < libs/libraries.txt

# ``apps/entrypoints.txt`` is ``name path [extra-nim-flags...]`` per
# its header: every token AFTER ``path`` is an extra ``nim`` flag the
# entrypoint needs (``--define:ssl``, ``--path:apps/<name>/src``,
# ``--define:reproProviderMode``, …).  ``nim check`` MUST receive
# them too — without ``--path:apps/repro-harvest-apt/src`` the
# repro_harvest_apt entry's local sub-module imports
# (``repro_harvest_apt/fetch`` / ``signature`` / ``source_spec``)
# fail to resolve and the lint reports spurious "cannot open file"
# errors while the actual ``nim c`` build in
# ``scripts/build_apps.sh`` succeeds.
#
# An entrypoint is checked with exactly the defines its build gets: its
# own extra flags, and not ``nim_check_flags``. ``scripts/build_apps.sh``
# gives ``--define:reproProviderMode`` only to the two provider apps, whose
# rows carry it; the other entrypoints compile in the mode this
# repository's ``config.nims`` selects. A program that imports the root
# ``repro.nim`` in the DSL's thin mode (``repro-cmake-dyndep-fragment``)
# refuses any other mode at compile time, so a check under the provider
# mode would report a failure no build has.
while read -r name path extra_flags; do
  case "${name}" in
    ""|\#*) continue ;;
  esac
  # Git may check this file out with CRLF on Windows. Bash does not include
  # carriage return in its default IFS, so strip it from the final field.
  path="${path%$'\r'}"
  extra_flags="${extra_flags%$'\r'}"
  # ``read -r name path extra_flags`` packs everything after ``path``
  # into ``extra_flags`` as a single whitespace-separated string;
  # word-split it here so each token becomes its own ``nim`` argv
  # entry.  Empty when the entry has no extra flags.
  read -r -a extra_flags_array <<<"${extra_flags:-}"
  labels+=("${path}")
  run_check "${#labels[@]}" \
    ${extra_flags_array[@]+"${extra_flags_array[@]}"} \
    --nimcache:"build/nimcache/check-${name}" \
    "${path}"
done < apps/entrypoints.txt
wait

failed=()
for index in "${!labels[@]}"; do
  n=$((index + 1))
  cat "${out_dir}/${n}.log"
  status="$(cat "${out_dir}/${n}.status" 2>/dev/null || true)"
  # A subshell killed between creating its status file and writing to it
  # leaves the file empty: that status is as missing as no file at all.
  [[ "${status}" =~ ^[0-9]+$ ]] || status=missing
  [[ "${status}" == 0 ]] || failed+=("${n}:${status}")
done
if (( ${#failed[@]} )); then
  printf 'check_nim_sources: nim check failed for %d of %d source(s):\n' "${#failed[@]}" "${#labels[@]}" >&2
  for entry in "${failed[@]}"; do
    n="${entry%%:*}"
    status="${entry#*:}"
    printf '  %s (%s)\n' "${labels[$((n - 1))]}" "$(describe_status "${status}")" >&2
    # A check that ended with an ordinary failure printed its diagnostics in
    # the list-order output above. One killed by a signal, or one whose
    # status is missing, most likely did not finish saying anything, and
    # among every other check's output its last lines are easy to miss, so
    # they are repeated here, under its entry.
    if [[ "${status}" == missing ]] || { [[ "${status}" =~ ^[0-9]+$ ]] && (( status > 128 )); }; then
      print_last_lines "${n}"
    fi
  done
  report_oom_kills
  exit 1
fi
if (( leased )); then
  printf 'check_nim_sources: nim check passed for %d source(s), up to %s at a time as RunQuota admitted them.\n' "${#labels[@]}" "${jobs_max}"
else
  printf 'check_nim_sources: nim check passed for %d source(s), %s at a time.\n' "${#labels[@]}" "${jobs_max}"
fi
