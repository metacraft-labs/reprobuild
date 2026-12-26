#!/usr/bin/env bash
# The lint's `nim check` sweep (scripts/check_nim_sources.sh, run by `just
# lint` inside every `git commit`) never starts one check per processor
# unadmitted. Where a RunQuota daemon answers, the whole sweep holds one lease,
# which it waits for once, and every check runs under a sub-lease of it; where
# none answers, at most a fixed small number run at a time.
#
# Regression test for two defects. The sweep ran `nproc` checks at once, outside
# RunQuota, which took a 32-core shared host to 5 GB available (2026-11-26).
# Then it took one host lease per check, so on a full host it queued again for
# every check, and one commit got minutes of CPU in hours (2026-12-25).
#
# THE TREE AND THE STUB. The real check_nim_sources.sh, the real
# scripts/source_paths.sh and the real scripts/lib/runquota_lease_endpoint.sh
# are copied into a scratch tree whose libs/libraries.txt and
# apps/entrypoints.txt list seventeen sources, one of them the engine's
# apps/repro/repro.nim. `nim` is a stub on PATH, and so is
# `nproc` (answering 32, the core count of the host the issue was observed on).
# Justification for the stubs: what is under test is how many checks the
# script starts at once and under whose admission, not what Nim reports. A
# real `nim check` of the real tree takes minutes and ~1 GiB per check, which
# would make this test the very load it guards against, and its duration
# would hide the concurrency the stub measures exactly. The stub records how
# many copies of itself run at once, and the RUNQUOTA_PARENT_LEASE that
# `runquota run` hands the command it launches under a grant -- the proof
# that a check ran leased -- and the memory the daemon granted that lease,
# read back from `runquota leases --json` while the check runs.
#
# THE AVAILABLE MEMORY is fixed at 64 GiB in the scratch tree's copy of
# scripts/test_parallelism.sh. The sweep also starts no more checks than fit in
# the memory the host has free. On a full host that bound would decide the
# cases below, or hide a missing bound by the lease. The real figures, from a
# real cgroup, are covered by test_check_nim_sources_fan_out_fits_memory.sh.
#
# THE DAEMONS ARE REAL. Each leased case starts a real `runquotad` on a socket
# under this test's `mktemp -d`, with a budget small enough that its admission
# is what bounds the sweep, and the script finds it the way it finds the real
# ones: as the per-user daemon (RUNQUOTA_USER_ENDPOINT_DIR, private scope), as
# the host service (REPRO_HOST_RUNQUOTA_SOCKETS), or through the caller's
# RUNQUOTA_SOCKET. A provisioned host service lives under /run, which a test
# must neither use nor touch.
#
# Cases:
#   1. No daemon answers: at most 4 checks run at once (the issue's 32 before
#      the fix), and the script says it is unleased and why.
#   2. The per-user daemon, CPU-bound (2 slots): the sweep holds ONE host lease
#      and every check is a sub-lease of it; at most 2 run at once. Each check
#      reserves what it was measured to use: 2688 MiB, and 7 GiB for the
#      engine's apps/repro/repro.nim.
#   3. The host service, whose 3 GiB budget is smaller than the sweep's
#      default lease: with REPRO_LINT_CHECK_MEM=1GiB that is the lease's size
#      and every check's reservation, and one check runs at a time.
#   4. A caller's RUNQUOTA_SOCKET that answers is used; one that does not
#      answer is not replaced by another daemon (unleased, bounded, named).
#   5. A failing check still fails the leased sweep, naming the source.
#   6. The per-user directory follows the spec's rule: /run/user/<euid> only
#      when it is a real directory the user owns with no group/other write.
#
#   7. 32 slots and 64 GiB: at most 3 checks run at once, and the engine check
#      never beside another. Under high CPU pressure RunQuota grants one CPU:
#      the sweep finishes one check at a time and says how many CPUs it has.
#   8. THE STARVATION: other clients keep the host's budget full and its queue
#      never empty. No other lease is granted between the sweep's first check
#      and its last.
#   9. Under a parent lease that holds the host's whole budget: the sweep
#      finishes, takes no host lease, and stays within the parent's CPU.
#  10. A parent's memory bounds the sweep when it was declared (3 GiB: one
#      check at a time), and does not when it could not hold one check, as
#      when nobody declared it: the 128 MiB of a `runquota run` without
#      `--mem`, and the 0 of one nested in another.
#  11. A budget smaller than the sweep's lease: refused before any check, with
#      both sizes and REPRO_LINT_CHECK_MEM named; never run unleased.
#  12. Inside a `runquota jobserver` bridge, which exports no parent lease: the
#      sweep starts itself again once, not for ever.
#  13. A sweep stopped while it waits for its lease, or while checks run,
#      leaves no check and no lease behind, and ends after its checks. While it
#      waits it has said so.
#  14. `--check-peaks` finds a measured check that is above its reservation
#      and not listed as an engine check, and accepts the three that are.
#  15. The daemon goes away after the sweep found it. Before the sweep has its
#      lease: refused, and no check runs. While it holds the lease: the checks
#      run without leases, and still only as many as fit in its memory. Under
#      a caller's lease: a check that asks after it fails, never runs unleased.
#  16. What the second start is told: the caller's own memory headroom bounds
#      it, the caller's memory cap mode is kept and is advisory otherwise, and
#      the marker of the second start is not passed on to the checks.
#  17. REPRO_LINT_JOBS lowers the width of the sweep's lease, and does not lift
#      the bound by a declared parent's memory. A size in bytes is rounded up.
#  18. A sweep ended by a hangup or an interrupt says so in its status. A check
#      that ignores the TERM is killed after 10 s, with or without a lease.
#
# Falsifying mutations. Without the outer lease, cases 2, 8 and 11 fail. Without
# the bound by the parent's memory, cases 2, 7 and 10 fail: the engine check
# starts beside another and gets only what the lease has left. Counting the
# undeclared figures fails case 10. Without the marker of the second start,
# case 12 fails. Removing the parent lease from the environment fails case 9.
# Checks under `runquota acquire`, which leaves its command running on a TERM,
# or a sweep that does not wait for them, fail case 13. Without the comparison,
# or with an engine check missing from the table, case 14 fails. Without
# RUNQUOTA_STRICT on the outer request or on a check's, or with the parent's
# memory counted only while a daemon answers, case 15 fails. Without the
# caller's headroom or the memory cap mode, or with the marker left in the
# environment, case 16 fails; with a wider lease than REPRO_LINT_JOBS says, or
# that setting lifting the parent's bound, case 17; without the limit on the
# wait for the checks, or killing `runquota run` and not its check, case 18.
# And restoring `jobs_max="${REPRO_LINT_JOBS:-$(nproc)}"` with
# no leases fails case 1 (16 at once) and cases 2 and 3 (no lease seen).
#
# `runquota` and `runquotad` are required (RUNQUOTA_BIN / RUNQUOTAD_BIN, a
# sibling ../runquota/build/bin, or PATH); a missing one FAILS the test.
#
#   bash tests/test_lint_nim_checks_are_admitted.sh
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
daemon_pids=()
# Background clients of the cases that keep a host full, not yet waited for.
client_pids=()
# shellcheck source=scripts/lib/owned_process.sh
. "$repo/scripts/lib/owned_process.sh"
cleanup() {
	# Stop only the daemons started here, and only while the PID still names
	# a runquotad under this test's directory; never by name. Asked of `ps`,
	# so it holds on macOS, which has no /proc.
	local pid
	# This shell's own children and not yet reaped, so the PIDs are still
	# theirs. Their loops also end by themselves once "$work" is gone: a
	# client may leave the command it started running.
	for pid in ${client_pids[@]+"${client_pids[@]}"}; do
		kill "$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || true
	done
	for pid in ${daemon_pids[@]+"${daemon_pids[@]}"}; do
		owned_process_stop "$pid" "$work/"
	done
	rm -rf "${work:?}"
}
trap cleanup EXIT
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

find_bin() { # find_bin <name> <override>
	local name="$1" override="$2"
	if [ -n "$override" ] && [ -x "$override" ]; then
		echo "$override"
	elif [ -x "$repo/../runquota/build/bin/$name" ]; then
		echo "$repo/../runquota/build/bin/$name"
	else
		command -v "$name" || true
	fi
}
rq_cli="$(find_bin runquota "${RUNQUOTA_BIN:-}")"
rq_daemon="$(find_bin runquotad "${RUNQUOTAD_BIN:-}")"
[ -n "$rq_cli" ] && [ -n "$rq_daemon" ] ||
	fail "runquota and runquotad are required (RUNQUOTA_BIN, RUNQUOTAD_BIN, ../runquota/build/bin or PATH)"

# The environment of the run: nothing the caller's shell set may leak in.
unset RUNQUOTA_SOCKET RUNQUOTA_ENDPOINT_SCOPE RUNQUOTA_USER_ENDPOINT_DIR \
	RUNQUOTA_PARENT_LEASE RUNQUOTA_PARENT_CPU_MILLI RUNQUOTA_PARENT_MEMORY_BYTES \
	RUNQUOTA_MEMORY_CAP REPRO_HOST_RUNQUOTA_SOCKETS REPRO_LINT_JOBS \
	REPRO_LINT_CHECK_MEM REPRO_LINT_SWEEP_HEADROOM_MB REPRO_RUNQUOTA_RUN_USER_ROOT

# Who owns the daemons started below: this user. On a host with a `runquota`
# account and group, the host endpoint policy otherwise expects those, and
# rightly refuses a directory this user owns. Daemon and clients still make
# every check, against the real owner. The private scope ignores both.
RUNQUOTA_ENDPOINT_OWNER_UID="$(id -u)"
RUNQUOTA_ENDPOINT_GROUP="$(id -g)"
export RUNQUOTA_ENDPOINT_OWNER_UID RUNQUOTA_ENDPOINT_GROUP

# Nothing under the caller's home is read or written: the clients and daemons
# started below have a home of their own.
export HOME="$work/home" XDG_CONFIG_HOME="$work/home/config" XDG_STATE_HOME="$work/home/state" \
	XDG_DATA_HOME="$work/home/data" XDG_CACHE_HOME="$work/home/cache"
mkdir -p "$HOME"

# ---------------------------------------------------------------------------
# The scratch tree.
# ---------------------------------------------------------------------------
tree="$work/tree"
mkdir -p "$tree/scripts/lib" "$tree/apps" "$tree/libs" "$work/bin" "$work/src"
cp "$repo/scripts/check_nim_sources.sh" "$tree/scripts/"
cp "$repo/scripts/source_paths.sh" "$tree/scripts/"
cp "$repo/scripts/lib/runquota_lease_endpoint.sh" "$tree/scripts/lib/"
cp "$repo/scripts/lib/sibling_verdicts.sh" "$tree/scripts/lib/"
cp "$repo/scripts/test_parallelism.sh" "$tree/scripts/"
# The memory available to the sweep is this figure in every case, whatever the
# host or this test's own cgroup has free (see THE AVAILABLE MEMORY above).
cat >>"$tree/scripts/test_parallelism.sh" <<'EOF'
reprobuild_available_memory_mb() { echo 65536; }
reprobuild_cgroup_memory_headroom_mb() { echo "${TEST_HEADROOM_MB:-none}"; }
EOF
for i in $(seq 1 12); do echo "lib$i" >>"$tree/libs/libraries.txt"; done
for i in $(seq 1 4); do echo "app$i apps/app$i/app$i.nim --define:x" >>"$tree/apps/entrypoints.txt"; done
echo "repro apps/repro/repro.nim --define:ssl" >>"$tree/apps/entrypoints.txt"
total_checks=17

# The source roots check_nim_sources.sh resolves before it starts; each needs
# only its marker file.
for m in clispec.nim entrypoints.nim exec_protocols.nim confutils.nim bearssl/abi/consttypes.nim; do
	mkdir -p "$work/src/$(dirname "$m")"
	: >"$work/src/$m"
done
export CLI_SPEC_SRC="$work/src" ENTRYPOINTS_SRC="$work/src" \
	EXEC_PROTOCOLS_SRC="$work/src" \
	CONFUTILS_SRC="$work/src" BEARSSL_SRC="$work/src"

cat >"$work/bin/nproc" <<'EOF'
#!/usr/bin/env bash
echo 32
EOF
# The stub `nim`: counts the copies of itself running at once (under a lock,
# so two starts cannot both read the same count), notes when the engine check
# and another run together, records the lease it runs under, and that lease's
# memory and parent (its `leases --json` record is the one with that lease's
# id), holds for a moment so concurrent copies overlap, and fails on a
# source named in $NIM_STUB_FAIL. With NIM_STUB_HANG set it runs until a TERM,
# and takes a second to end then, so that a sweep that does not wait is seen;
# with NIM_STUB_HANG=ignore it ignores the TERM until the test releases it.
cat >"$work/bin/nim" <<'EOF'
#!/usr/bin/env bash
# `nim dump` is the sweep's sibling judgement (scripts/lib/sibling_verdicts.sh),
# not a check: it is answered with no verdicts and not counted.
[ "${1:-}" = dump ] && exit 0
state="$NIM_STUB_STATE"
src="${*: -1}"
{
	flock 9
	n=$(($(cat "$state/running") + 1))
	echo "$n" >"$state/running"
	[ "$n" -gt "$(cat "$state/max")" ] && echo "$n" >"$state/max"
	echo "${RUNQUOTA_PARENT_LEASE:-none} $src" >>"$state/leases"
	echo check >>"$state/events"
	echo "$$" >>"$state/pids"
	echo "cap=${RUNQUOTA_MEMORY_CAP:-unset} marker=${REPRO_LINT_SWEEP_HEADROOM_MB:-unset}" >>"$state/env"
	[ "$src" = apps/repro/repro.nim ] && : >"$state/engine-running"
	[ -e "$state/engine-running" ] && [ "$n" -gt 1 ] && : >"$state/engine-shared"
} 9>"$state/lock"
if [ -n "${RUNQUOTA_PARENT_LEASE:-}" ]; then
	# One record per line, so that a field is read from this lease's own.
	json="$("$RUNQUOTA_BIN" leases --json 2>/dev/null || true)"
	record="$(printf '%s\n' "${json//\{\"id\":/$'\n'\{\"id\":}" |
		grep -F "{\"id\":${RUNQUOTA_PARENT_LEASE%%@*}," || true)"
	field() { sed -n "s/.*\"$1\":\([0-9]*\).*/\1/p" <<<"$record"; }
	mem="$(field memory_bytes)"
	parent="$(field parent_lease_id)"
	echo "$src ${mem:-unknown}" >>"$state/mem"
	echo "${parent:-unknown}" >>"$state/parents"
fi
if [ -n "${NIM_STUB_KILL:-}" ] && [ "$src" = "$NIM_STUB_KILL" ]; then
	{
		flock 9
		echo $(($(cat "$state/running") - 1)) >"$state/running"
	} 9>"$state/lock"
	echo "stub nim: last words" >&2
	kill -KILL "$$"
fi
if [ "${NIM_STUB_HANG:-}" = ignore ]; then
	# Ends with the test's directory too, should the test itself be killed.
	trap '' TERM
	while [ -d "$state" ] && [ ! -e "$state/release" ]; do sleep 0.1; done
	exit 0
elif [ -n "${NIM_STUB_HANG:-}" ]; then
	sleep 600 >/dev/null 2>&1 &
	hang=$!
	trap 'kill "$hang"; sleep 1; exit 143' TERM
	wait "$hang"
fi
sleep 0.4
{
	flock 9
	echo $(($(cat "$state/running") - 1)) >"$state/running"
	if [ "$src" = apps/repro/repro.nim ]; then rm -f "$state/engine-running"; fi
} 9>"$state/lock"
if [ -n "${NIM_STUB_FAIL:-}" ] && [ "$src" = "$NIM_STUB_FAIL" ]; then
	echo "stub nim: refusing $src" >&2
	exit 1
fi
EOF
chmod +x "$work/bin/nproc" "$work/bin/nim"

# sweep <name> <env assignments...>: runs the real script in the scratch tree;
# leaves its output in $work/<name>.out, its status in $work/<name>.status and
# the stub's records in $work/<name>.state/. The words of `wrap`, when set, go
# before the command: the launcher that gives the sweep a parent. A sweep that
# hangs ends with status 124.
wrap=()
new_state() { # new_state <name>
	local state="$work/$1.state" f
	mkdir -p "$state"
	echo 0 >"$state/running"
	echo 0 >"$state/max"
	for f in leases mem parents pids env; do : >"$state/$f"; done
}
# exec_sweep <name> <env assignments...>: becomes the sweep; for a subshell.
exec_sweep() {
	local state="$work/$1.state" a
	shift
	cd "$tree"
	for a in "$@"; do export "${a?}"; done
	export PATH="$work/bin:$PATH" NIM_STUB_STATE="$state" RUNQUOTA_BIN="${sweep_cli:-$rq_cli}"
	exec ${wrap[@]+"${wrap[@]}"} bash scripts/check_nim_sources.sh
}
sweep() {
	local name="$1" status=0
	new_state "$name"
	(
		wrap=(timeout 300 ${wrap[@]+"${wrap[@]}"})
		exec_sweep "$@"
	) >"$work/$name.out" 2>&1 || status=$?
	echo "$status" >"$work/$name.status"
}
passed() { [ "$(cat "$work/$1.status")" = 0 ] || { show "$1"; fail "$2 (status $(cat "$work/$1.status"))"; }; }
# parents_of <sweep>: the distinct parents of its checks; 0 is a check that
# held a host lease of its own.
parents_of() { sort -u "$work/$1.state/parents" | tr '\n' ' ' | sed 's/ $//'; }
one_parent() { # one_parent <sweep>: every check was a sub-lease of one lease
	local parents
	parents="$(parents_of "$1")"
	[[ "$parents" =~ ^[1-9][0-9]*$ ]] ||
		{ show "$1"; fail "$1: the checks' parent leases are '$parents', expected one lease for all"; }
	[ "$(wc -l <"$work/$1.state/parents")" -eq "$total_checks" ] ||
		{ show "$1"; fail "$1: not every check ran under a lease"; }
}
said_outer() { grep -c 'waiting for one lease for the whole sweep' "$work/$1.out" || true; }
max_of() { cat "$work/$1.state/max"; }
leased_count() { grep -cv '^none ' "$work/$1.state/leases" || true; }
# mem_of <sweep> <source>: the memory, in bytes, the lease of that check had.
mem_of() { sed -n "s|^$2 ||p" "$work/$1.state/mem"; }
show() {
	echo "--- $1 output ---" >&2
	cat "$work/$1.out" >&2
}

# The host's CPU and I/O pressure decide what a daemon grants (one CPU to a
# range while CPU pressure is high), so each daemon reads both from a file in
# the format of /proc/pressure: a calm one, unless a case names another.
pressure_file() { # pressure_file <name> <percent>
	printf 'some avg10=%s avg60=%s avg300=%s total=1\nfull avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' \
		"$2" "$2" "$2" >"$work/$1"
}
pressure_file calm 0.00
pressure_file pressed 45.00

# start_daemon <socket> <scope> <cpu-milli> <memory-bytes> [cpu-pressure]: a real runquotad,
# waited for until it listens.
start_daemon() {
	local sock="$1" scope="$2" cpu="$3" mem="$4" pressure="$work/${5:-calm}" dir pid
	dir="$(dirname "$sock")"
	mkdir -p "$dir"
	# The mode each endpoint policy requires. A new directory may inherit its
	# parent's group (BSD, macOS), so the group is set too.
	if [ -n "$scope" ]; then
		chmod 700 "$dir"
	else
		chgrp "$RUNQUOTA_ENDPOINT_GROUP" "$dir"
		chmod 750 "$dir"
	fi
	(
		# The daemon's own endpoint scope, set only in its subshell.
		# shellcheck disable=SC2030
		if [ -n "$scope" ]; then export RUNQUOTA_ENDPOINT_SCOPE="$scope"; fi
		exec "$rq_daemon" --socket "$sock" \
			--host-config "$dir/host.toml" --host-identity-file "$dir/host-id" \
			--estimate-db "$dir/estimates.sqlite" --no-write-stats \
			--ambient-sample-interval-millis 0 --memory-pressure-source unavailable \
			--cpu-pressure-file "$pressure" --io-pressure-file "$work/calm" \
			--cpu-milli "$cpu" --memory-bytes "$mem"
	) >"$dir/daemon.log" 2>&1 &
	pid="$!"
	daemon_pids+=("$pid")
	for _ in $(seq 1 200); do
		grep -q "runquotad listening" "$dir/daemon.log" 2>/dev/null && return 0
		kill -0 "$pid" 2>/dev/null || {
			cat "$dir/daemon.log" >&2
			fail "the runquotad at $sock exited before it listened"
		}
		sleep 0.05
	done
	fail "the runquotad at $sock never listened"
}
gib=$((1024 * 1024 * 1024))
mib=$((1024 * 1024))
# Every case but the per-user ones points the per-user lookup at a directory
# with no daemon, so the developer's own per-user daemon is never found.
no_user="RUNQUOTA_USER_ENDPOINT_DIR=$work/no-user-daemon"
no_host="REPRO_HOST_RUNQUOTA_SOCKETS=$work/no-host.sock"

# ---------------------------------------------------------------------------
# 14. Measured peaks against the reservations. First, because it needs no daemon.
# ---------------------------------------------------------------------------
peaks() { # peaks <name> <line...>: --check-peaks on these lines, in the scratch tree
	local name="$1" status=0
	shift
	printf '%s\n' "$@" >"$work/$name.peaks"
	(cd "$tree" && bash scripts/check_nim_sources.sh --check-peaks "$work/$name.peaks") \
		>"$work/$name.out" 2>&1 || status=$?
	echo "$status" >"$work/$name.status"
}
engine_kib=$((5540 * 1024))
all_but_engine=()
for i in $(seq 1 12); do all_but_engine+=("$((2688 * 1024)) 0 libs/lib$i/src/lib$i.nim"); done
for i in $(seq 1 4); do all_but_engine+=("08 0 apps/app$i/app$i.nim"); done # eight, not an octal number
# Every source, so that a case below fails for its own reason and not for a
# source that was not measured.
every_source=("${all_but_engine[@]}" "$engine_kib 0 apps/repro/repro.nim" \
	"$engine_kib 0 apps/reprobuild-helper/reprobuild_helper.nim" \
	"$engine_kib 0 libs/repro_cli_support/src/repro_cli_support.nim")
peaks fits "${every_source[@]}"
passed fits "peaks within the reservations were refused"
peaks unmeasured "${all_but_engine[@]}"
[ "$(cat "$work/unmeasured.status")" = 1 ] && grep -q 'not measured: apps/repro/repro.nim' "$work/unmeasured.out" ||
	{ show unmeasured; fail "a source that was not measured is not named"; }
# The one line that is above its reservation is the last, without a newline.
printf '%s\n' "${every_source[@]}" >"$work/cut.peaks"
printf '%s' "$((2688 * 1024 + 1)) 0 libs/lib1/src/lib1.nim" >>"$work/cut.peaks"
cut=0
(cd "$tree" && bash scripts/check_nim_sources.sh --check-peaks "$work/cut.peaks") >"$work/cut.out" 2>&1 || cut=$?
[ "$cut" = 1 ] || { show cut; fail "a last line without a newline was not read"; }
peaks octal "${every_source[@]}" "1024 08 libs/lib1/src/lib1.nim"
grep -q 'lib1.nim failed (exit 08)' "$work/octal.out" || { show octal; fail "the status 08 was not read as a failure"; }
peaks grown "${every_source[@]}" "$((2688 * 1024 + 1)) 0 libs/lib1/src/lib1.nim"
[ "$(cat "$work/grown.status")" = 1 ] ||
	{ show grown; fail "a check above its reservation and not listed was not found"; }
grep -q 'libs/lib1/src/lib1.nim peaked at 2689 MiB and reserves 2688 MiB' "$work/grown.out" ||
	{ show grown; fail "the check above its reservation is not named with both figures"; }
peaks broken "${every_source[@]}" "1024 1 libs/lib1/src/lib1.nim"
[ "$(cat "$work/broken.status")" = 1 ] || { show broken; fail "the peak of a failed check was accepted"; }
peaks blank ""
[ "$(cat "$work/blank.status")" = 2 ] || { show blank; fail "a blank line was accepted as a check"; }
REPRO_LINT_CHECK_MEM=9GiB peaks overridden "${every_source[@]}" "$((2688 * 1024 + 1)) 0 libs/lib1/src/lib1.nim"
[ "$(cat "$work/overridden.status")" = 1 ] ||
	{ show overridden; fail "peaks were compared with REPRO_LINT_CHECK_MEM, not with the table"; }
for arguments in "--check-peaks /dev/null" "--check-peak $work/fits.peaks"; do
	refused=0
	# shellcheck disable=SC2086 # two words
	(cd "$tree" && PATH="$work/bin:$PATH" timeout 60 bash scripts/check_nim_sources.sh $arguments) \
		>"$work/arguments.out" 2>&1 || refused=$?
	[ "$refused" = 2 ] || { show arguments; fail "'$arguments' ended with status $refused, expected a refusal (2)"; }
done
# The recorder those lines come from, on a compiler that holds 100 MiB.
cat >"$work/bin/real-nim" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" = check ] || { echo "real nim: $*"; exit 0; }
python3 -I -c 'x = bytearray(b"x") * (100 * 1024 * 1024)'
exit 3
EOF
chmod +x "$work/bin/real-nim"
recorded=0
REAL_NIM="$work/bin/real-nim" MEASURE_OUT="$work/recorded" \
	bash "$repo/scripts/measure_nim_check.sh" check --hints:off libs/lib1/src/lib1.nim || recorded=$?
read -r kib status source <"$work/recorded"
[ "$recorded $status $source" = "3 3 libs/lib1/src/lib1.nim" ] && [ "$kib" -ge 102400 ] && [ "$kib" -lt 409600 ] ||
	fail "the recorder wrote '$kib $status $source' and exited $recorded for a check of 100 MiB that exits 3"
[ "$(REAL_NIM="$work/bin/real-nim" MEASURE_OUT="$work/recorded" bash "$repo/scripts/measure_nim_check.sh" dump x)" = "real nim: dump x" ] &&
	[ "$(wc -l <"$work/recorded")" = 1 ] || fail "the recorder did not pass 'nim dump' through unrecorded"
echo "PASS: a check that outgrew its reservation is named, the listed engine checks fit theirs"

# ---------------------------------------------------------------------------
# 1. No daemon: a fixed bound, not the core count.
# ---------------------------------------------------------------------------
sweep unleased "$no_user" "$no_host"
[ "$(cat "$work/unleased.status")" = 0 ] || { show unleased; fail "the unleased sweep failed"; }
[ "$(max_of unleased)" -le 4 ] || { show unleased; fail "no daemon: $(max_of unleased) nim checks ran at once on a 32-processor host, expected at most 4"; }
[ "$(max_of unleased)" -ge 2 ] || { show unleased; fail "no daemon: the sweep ran serially ($(max_of unleased) at once)"; }
[ "$(leased_count unleased)" = 0 ] || fail "no daemon, yet a check ran under a lease"
grep -q "unleased, at most 4 nim checks at a time: no RunQuota daemon answers" "$work/unleased.out" ||
	{ show unleased; fail "the unleased sweep does not say that it is unleased, and why"; }
# The list `--check-peaks` compares with is the sweep's own.
sed 's/^none /1024 0 /' "$work/unleased.state/leases" >"$work/swept.peaks"
(cd "$tree" && bash scripts/check_nim_sources.sh --check-peaks "$work/swept.peaks") >"$work/swept.out" 2>&1 ||
	{ show swept; fail "--check-peaks expects a source the sweep does not check"; }
echo "PASS: no daemon -> unleased, at most $(max_of unleased) of $total_checks at once (32 processors)"

# REPRO_LINT_JOBS still overrides the bound.
sweep unleased-jobs "$no_user" "$no_host" REPRO_LINT_JOBS=1
[ "$(max_of unleased-jobs)" = 1 ] || fail "REPRO_LINT_JOBS=1 ran $(max_of unleased-jobs) at once"
echo "PASS: REPRO_LINT_JOBS overrides the unleased bound"

# ---------------------------------------------------------------------------
# 2. The user's shared per-user daemon, two CPU slots.
# ---------------------------------------------------------------------------
user_dir="$work/user-endpoint"
start_daemon "$user_dir/runquotad.sock" private 2000 $((64 * gib))
sweep per-user "RUNQUOTA_USER_ENDPOINT_DIR=$user_dir" "$no_host"
[ "$(cat "$work/per-user.status")" = 0 ] || { show per-user; fail "the leased sweep failed"; }
[ "$(leased_count per-user)" = "$total_checks" ] ||
	{ show per-user; fail "per-user daemon: $(leased_count per-user) of $total_checks checks ran under a lease"; }
[ "$(max_of per-user)" -le 2 ] ||
	{ show per-user; fail "per-user daemon with 2 CPU slots: $(max_of per-user) checks ran at once"; }
grep -q "waiting for one lease .* from the user's shared per-user daemon at $user_dir/runquotad.sock" "$work/per-user.out" ||
	{ show per-user; fail "the leased sweep does not name the daemon it leases from"; }
granted="$(RUNQUOTA_SOCKET="$user_dir/runquotad.sock" RUNQUOTA_ENDPOINT_SCOPE=private "$rq_cli" status |
	sed -n 's/^total_granted: //p')"
[ "$granted" = $((total_checks + 1)) ] ||
	fail "the per-user daemon granted $granted leases, expected one for the sweep and $total_checks sub-leases"
one_parent per-user
echo "PASS: per-user daemon -> one host lease with $total_checks sub-leases, at most $(max_of per-user) at once (2 CPU slots)"
[ "$(mem_of per-user libs/lib1/src/lib1.nim)" = $((2688 * mib)) ] ||
	{ cat "$work/per-user.state/mem" >&2; fail "an ordinary check reserved $(mem_of per-user libs/lib1/src/lib1.nim) bytes, expected 2688 MiB"; }
[ "$(mem_of per-user apps/repro/repro.nim)" = $((7 * gib)) ] ||
	{ cat "$work/per-user.state/mem" >&2; fail "the engine check reserved $(mem_of per-user apps/repro/repro.nim) bytes, expected 7 GiB"; }
echo "PASS: each check reserves its measured class: 2688 MiB, and 7 GiB for the engine"

# ---------------------------------------------------------------------------
# 3. The host service: 32 slots but 3 GiB, with 1 GiB for the sweep.
# ---------------------------------------------------------------------------
host_sock="$work/host-endpoint/runquotad.sock"
start_daemon "$host_sock" "" 32000 $((3 * gib))
sweep host "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$work/absent.sock $host_sock" REPRO_LINT_CHECK_MEM=1GiB
[ "$(cat "$work/host.status")" = 0 ] || { show host; fail "the host-leased sweep failed"; }
[ "$(leased_count host)" = "$total_checks" ] || { show host; fail "host service: $(leased_count host) of $total_checks checks leased"; }
one_parent host
[ "$(max_of host)" = 1 ] || { show host; fail "REPRO_LINT_CHECK_MEM=1GiB is the lease's size too, yet $(max_of host) checks of 1 GiB ran at once"; }
grep -q "waiting for one lease .* from the host service at $host_sock" "$work/host.out" || { show host; fail "the host service is not named"; }
grep -qF '(1 to 1 CPUs, 1GiB)' "$work/host.out" || { show host; fail "a lease of one check's size asked for more than one CPU"; }
echo "PASS: host service -> one 1 GiB lease, one check at a time"
[ "$(mem_of host apps/repro/repro.nim)" = "$gib" ] && [ "$(mem_of host libs/lib1/src/lib1.nim)" = "$gib" ] ||
	{ cat "$work/host.state/mem" >&2; fail "REPRO_LINT_CHECK_MEM=1GiB was not every check's reservation"; }
echo "PASS: REPRO_LINT_CHECK_MEM overrides every check's reservation"

# The host service wins over the per-user daemon, as for `repro`.
sweep both "RUNQUOTA_USER_ENDPOINT_DIR=$user_dir" "REPRO_HOST_RUNQUOTA_SOCKETS=$host_sock" REPRO_LINT_CHECK_MEM=1GiB
grep -q "waiting for one lease .* from the host service at $host_sock" "$work/both.out" || { show both; fail "the per-user daemon was preferred over the host service"; }
echo "PASS: the host service is preferred over the per-user daemon"

# ---------------------------------------------------------------------------
# 4. The caller's RUNQUOTA_SOCKET.
# ---------------------------------------------------------------------------
sweep caller "RUNQUOTA_SOCKET=$user_dir/runquotad.sock" RUNQUOTA_ENDPOINT_SCOPE=private "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$host_sock"
grep -q "waiting for one lease .* from the caller's RUNQUOTA_SOCKET ($user_dir/runquotad.sock)" "$work/caller.out" ||
	{ show caller; fail "the caller's RUNQUOTA_SOCKET was not used"; }
[ "$(leased_count caller)" = "$total_checks" ] || fail "caller's socket: not every check leased"
echo "PASS: the caller's RUNQUOTA_SOCKET is used"

sweep caller-dead "RUNQUOTA_SOCKET=$work/dead.sock" "RUNQUOTA_USER_ENDPOINT_DIR=$user_dir" "REPRO_HOST_RUNQUOTA_SOCKETS=$host_sock"
grep -q "unleased, at most 4 nim checks at a time: the caller's RUNQUOTA_SOCKET ($work/dead.sock) does not answer" "$work/caller-dead.out" ||
	{ show caller-dead; fail "a dead caller socket was replaced or not named"; }
[ "$(max_of caller-dead)" -le 4 ] || fail "dead caller socket: $(max_of caller-dead) at once"
echo "PASS: a caller's RUNQUOTA_SOCKET that does not answer is not replaced by another daemon"

# ---------------------------------------------------------------------------
# 5. A failing check fails the leased sweep.
# ---------------------------------------------------------------------------
sweep failing "RUNQUOTA_USER_ENDPOINT_DIR=$user_dir" "$no_host" NIM_STUB_FAIL=libs/lib7/src/lib7.nim
[ "$(cat "$work/failing.status")" != 0 ] || { show failing; fail "a failing check under a lease did not fail the sweep"; }
grep -q "libs/lib7/src/lib7.nim (exit 1)" "$work/failing.out" || { show failing; fail "the failing source is not named"; }
sweep killed "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$host_sock" REPRO_LINT_CHECK_MEM=1GiB NIM_STUB_KILL=libs/lib7/src/lib7.nim
[ "$(cat "$work/killed.status")" = 1 ] || { show killed; fail "a leased sweep with a killed check ended with status $(cat "$work/killed.status"), expected 1"; }
[ "$(leased_count killed)" = "$total_checks" ] || { show killed; fail "after a killed check the others did not run leased"; }
grep -q 'libs/lib7/src/lib7.nim (killed by SIGKILL, exit 137)' "$work/killed.out" ||
	{ show killed; fail "a leased check that was killed is not named with its signal"; }
grep -A 3 'lib7.nim (killed' "$work/killed.out" | grep -q 'stub nim: last words' ||
	{ show killed; fail "the last lines of a killed leased check are not shown"; }
echo "PASS: a leased check that fails or is killed fails the sweep and is named"

# ---------------------------------------------------------------------------
# 6. The per-user directory rule.
# ---------------------------------------------------------------------------
# shellcheck source=scripts/lib/runquota_lease_endpoint.sh
. "$repo/scripts/lib/runquota_lease_endpoint.sh"
euid="$(id -u)"
root="$work/run-user"
mkdir -p "$root/$euid"
chmod 700 "$root/$euid"
got="$(REPRO_RUNQUOTA_RUN_USER_ROOT="$root" runquota_lease_user_endpoint_dir)"
[ "$got" = "$root/$euid/runquota" ] || fail "a private runtime dir gave '$got'"
chmod 770 "$root/$euid"
got="$(REPRO_RUNQUOTA_RUN_USER_ROOT="$root" runquota_lease_user_endpoint_dir)"
[ "$got" = "/tmp/runquota-$euid" ] || fail "a group-writable runtime dir gave '$got', expected /tmp/runquota-$euid"
rm -rf "${root:?}/$euid"
mkdir -p "$work/elsewhere"
ln -s "$work/elsewhere" "$root/$euid"
got="$(REPRO_RUNQUOTA_RUN_USER_ROOT="$root" runquota_lease_user_endpoint_dir)"
[ "$got" = "/tmp/runquota-$euid" ] || fail "a symlinked runtime dir gave '$got'"
got="$(RUNQUOTA_USER_ENDPOINT_DIR=/x/y REPRO_RUNQUOTA_RUN_USER_ROOT="$root" runquota_lease_user_endpoint_dir)"
[ "$got" = /x/y ] || fail "RUNQUOTA_USER_ENDPOINT_DIR was not honoured: '$got'"
echo "PASS: the per-user endpoint directory follows the spec's three-step rule"

# ---------------------------------------------------------------------------
# 7. A roomy host: three checks at once, the engine's alone.
# ---------------------------------------------------------------------------
big_sock="$work/big-endpoint/runquotad.sock"
start_daemon "$big_sock" "" 32000 $((64 * gib))
big="REPRO_HOST_RUNQUOTA_SOCKETS=$big_sock"
rq() { RUNQUOTA_SOCKET="$1" "$rq_cli" "${@:2}"; }
sweep big "$no_user" "$big"
passed big "the sweep on a roomy host failed"
one_parent big
[ "$(max_of big)" -le 3 ] || { show big; fail "a lease of 3 CPUs ran $(max_of big) checks at once"; }
[ "$(max_of big)" -ge 2 ] || { show big; fail "a roomy host ran one check at a time"; }
[ ! -e "$work/big.state/engine-shared" ] ||
	{ show big; fail "the 7 GiB engine check ran beside another in a lease of 8064 MiB"; }
grep -q "the lease the sweep runs under has 3 CPU(s)" "$work/big.out" || { show big; fail "a roomy host's lease is not said to have 3 CPUs"; }
echo "PASS: 32 slots, 64 GiB -> at most $(max_of big) checks at once, the engine check alone"

# The same host under high CPU pressure: RunQuota grants the least of the
# range, and the sweep still finishes, one check at a time, and says so.
pressed_sock="$work/pressed-endpoint/runquotad.sock"
start_daemon "$pressed_sock" "" 32000 $((64 * gib)) pressed
sweep pressed "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$pressed_sock"
passed pressed "the sweep under high CPU pressure failed"
one_parent pressed
[ "$(max_of pressed)" = 1 ] || { show pressed; fail "a lease of 1 CPU ran $(max_of pressed) checks at once"; }
grep -q "the lease the sweep runs under has 1 CPU(s)" "$work/pressed.out" || { show pressed; fail "the sweep does not say that its lease has 1 CPU"; }
echo "PASS: high CPU pressure -> a lease of 1 CPU, one check at a time, and the sweep says so"

# ---------------------------------------------------------------------------
# 8. A full host whose queue never empties.
# ---------------------------------------------------------------------------
# Four clients each ask for the whole 1 GiB budget again as soon as their last
# lease ends, and note every grant in the sweep's own event list. The sweep
# starts two checks at a time, so a lease per check would go back to the end of
# the queue again and again.
full_sock="$work/full-endpoint/runquotad.sock"
start_daemon "$full_sock" "" 8000 "$gib"
new_state full
events="$work/full.state/events"
: >"$events"
others=()
for _ in 1 2 3 4; do
	# The single quotes hold the inner shell's own "$1".
	# shellcheck disable=SC2016
	(
		while [ -d "$work" ] && [ ! -e "$work/full.stop" ]; do
			RUNQUOTA_SOCKET="$full_sock" "$rq_cli" acquire --cpu 1000 --mem 1GiB -- \
				sh -c 'echo other >>"$1"; sleep 0.2' sh "$events" >/dev/null 2>&1 || sleep 0.1
		done
	) &
	others+=("$!")
done
client_pids=("${others[@]}")
others_ran() { grep -c '^other$' "$events" || true; }
for _ in $(seq 1 200); do [ "$(others_ran)" -ge 4 ] && break; sleep 0.05; done
sweep full "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$full_sock" REPRO_LINT_CHECK_MEM=1GiB REPRO_LINT_JOBS=2
after="$(others_ran)"
for _ in $(seq 1 200); do [ "$(others_ran)" -gt "$after" ] && break; sleep 0.05; done
: >"$work/full.stop"
wait "${others[@]}" || true
client_pids=()
passed full "the sweep on a full host failed"
# The fixture: the others held the host before the sweep's first check, and
# went on after its last.
[ "$(head -n 1 "$events")" = other ] && [ "$(tail -n 1 "$events")" = other ] ||
	fail "fixture: the other clients did not keep the host full around the sweep"
[ "$(grep -c '^check$' "$events")" = "$total_checks" ] || fail "fixture: not every check was noted"
between="$(awk '$0 == "check" { n += held; held = 0; seen = 1; next } seen { held++ } END { print n + 0 }' "$events")"
[ "$between" = 0 ] ||
	{ show full; fail "$between other leases were granted between the sweep's first check and its last: it queued for the host again"; }
echo "PASS: on a full host the sweep waits once: no other lease between its first check and its last"

# ---------------------------------------------------------------------------
# 9. Under a parent lease that holds the whole budget.
# ---------------------------------------------------------------------------
tight_sock="$work/tight-endpoint/runquotad.sock"
start_daemon "$tight_sock" "" 2000 $((8 * gib))
wrap=("$rq_cli" run --width 2 --mem 8GiB --)
sweep parent "RUNQUOTA_SOCKET=$tight_sock" "$no_user" "$no_host"
wrap=()
passed parent "the sweep under a parent that holds the whole budget failed"
one_parent parent
[ "$(said_outer parent)" = 0 ] || { show parent; fail "the sweep took an outer lease under a parent lease"; }
granted="$(rq "$tight_sock" status | sed -n 's/^total_granted: //p')"
[ "$granted" = $((total_checks + 1)) ] ||
	fail "under a parent the daemon granted $granted leases, expected the parent and $total_checks sub-leases"
[ "$(max_of parent)" -le 2 ] || { show parent; fail "a parent of 2 CPUs ran $(max_of parent) checks at once"; }
echo "PASS: under a parent that holds the whole budget -> its sub-leases, at most $(max_of parent) at once"

# ---------------------------------------------------------------------------
# 10. A parent's memory counts when it was declared, and only then.
# ---------------------------------------------------------------------------
wrap=("$rq_cli" run --width 4 --mem 3GiB --)
sweep declared "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host"
passed declared "the sweep under a declared 3 GiB parent failed"
[ "$(max_of declared)" = 1 ] ||
	{ show declared; fail "a parent that declared 3 GiB ran $(max_of declared) checks of 2688 MiB at once"; }
wrap=("$rq_cli" run --width 4 --)
sweep undeclared "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_CHECK_MEM=512MiB
wrap=("$rq_cli" run --width 4 --mem 8GiB -- "$rq_cli" run --width 4 --)
sweep nested "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_CHECK_MEM=512MiB
wrap=()
for name in undeclared nested; do
	passed "$name" "the sweep under a parent that declared no memory ($name) failed"
	one_parent "$name"
	[ "$(max_of "$name")" -ge 2 ] ||
		{ show "$name"; fail "a parent that declared no memory ($name) made the checks run one at a time"; }
done
echo "PASS: a declared parent memory bounds the sweep; 128 MiB and 0, which nobody declared, do not"

# ---------------------------------------------------------------------------
# 11. A budget smaller than the sweep's lease.
# ---------------------------------------------------------------------------
sweep refused "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$host_sock"
[ "$(cat "$work/refused.status")" = 1 ] ||
	{ show refused; fail "a lease larger than the budget ended with status $(cat "$work/refused.status"), expected 1"; }
[ ! -s "$work/refused.state/leases" ] || { show refused; fail "checks ran after the sweep's lease was refused"; }
for words in 'requested 8064 MiB' 'budget 3 GiB' 'set REPRO_LINT_CHECK_MEM to a size that fits'; do
	grep -qF "$words" "$work/refused.out" || { show refused; fail "the refusal does not say '$words'"; }
done
echo "PASS: a budget smaller than the sweep's lease is refused before any check, with the way out"

# ---------------------------------------------------------------------------
# 12. Inside a jobserver bridge.
# ---------------------------------------------------------------------------
wrap=("$rq_cli" jobserver --width 2 --mem 8GiB --)
sweep bridge "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_JOBS=2
wrap=()
passed bridge "the sweep inside a jobserver bridge failed"
[ "$(said_outer bridge)" = 1 ] ||
	{ show bridge; fail "inside a bridge the sweep started itself again $(said_outer bridge) times, expected once"; }
[ "$(wc -l <"$work/bridge.state/leases")" -eq "$total_checks" ] || { show bridge; fail "inside a bridge not every check ran"; }
# The fixture: a bridge gives its command no parent lease. With one, this case
# would say nothing about the marker.
[ "$(leased_count bridge)" = 0 ] || { show bridge; fail "fixture: the sweep inside a bridge had a parent lease"; }
echo "PASS: inside a jobserver bridge the sweep starts itself again once"

# ---------------------------------------------------------------------------
# 13. A stopped sweep leaves nothing behind.
# ---------------------------------------------------------------------------
stop_sock="$work/stop-endpoint/runquotad.sock"
start_daemon "$stop_sock" "" 4000 $((8 * gib))
leases_now() { rq "$stop_sock" status | sed -n 's/^leases: //p'; }
# wait_until <command...>: up to 20 s.
wait_until() {
	local _
	for _ in $(seq 1 200); do
		"$@" && return 0
		sleep 0.1
	done
	return 1
}
leases_are() { [ "$(leases_now)" = "$1" ]; }
stop_sweep() { # stop_sweep <name> <pid>: TERM; the sweep must end, non-zero
	local status=0
	kill -TERM "$2"
	wait_until not_running "$2" || { kill -KILL "$2" 2>/dev/null || true; show "$1"; fail "$1: the stopped sweep did not end"; }
	wait "$2" || status=$?
	[ "$status" != 0 ] || { show "$1"; fail "$1: a stopped sweep exited 0"; }
}
not_running() { ! kill -0 "$1" 2>/dev/null; }

# While it waits: a holder has the whole budget. ("$1" is the inner shell's.)
# shellcheck disable=SC2016
RUNQUOTA_SOCKET="$stop_sock" "$rq_cli" acquire --cpu 1000 --mem 8GiB -- \
	sh -c 'while [ -d "$1" ] && [ ! -e "$1/holder.stop" ]; do sleep 0.1; done' sh "$work" >/dev/null 2>&1 &
holder=$!
client_pids=("$holder")
wait_until leases_are 1 || fail "fixture: the holder got no lease"
new_state waiting
(exec_sweep waiting "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$stop_sock") >"$work/waiting.out" 2>&1 &
pid=$!
said_waiting() { [ "$(said_outer waiting)" = 1 ]; }
wait_until said_waiting || { show waiting; fail "a sweep that waits for its lease does not say so"; }
sleep 1
[ ! -s "$work/waiting.state/leases" ] || { show waiting; fail "a check ran while the sweep waited for its lease"; }
stop_sweep waiting "$pid"
: >"$work/holder.stop"
client_pids=()
wait "$holder" || fail "fixture: the holder failed"
wait_until leases_are 0 || fail "a sweep stopped while it waited left $(leases_now) lease(s)"
[ ! -s "$work/waiting.state/leases" ] || { show waiting; fail "a stopped sweep still ran a check"; }

# While checks run.
new_state running
(exec_sweep running "$no_user" "REPRO_HOST_RUNQUOTA_SOCKETS=$stop_sock" NIM_STUB_HANG=1) >"$work/running.out" 2>&1 &
pid=$!
two_run() { [ "$(wc -l <"$work/running.state/pids")" -ge 2 ]; }
wait_until two_run || { kill -TERM "$pid" 2>/dev/null || true; show running; fail "fixture: the hanging checks never started"; }
stop_sweep running "$pid"
# The sweep waits for its checks, so none is left the moment it has ended.
left=0
while read -r check; do not_running "$check" || left=$((left + 1)); done <"$work/running.state/pids"
[ "$left" = 0 ] || { show running; echo "$left check(s) still ran when the stopped sweep had ended" >&2; }
while read -r check; do
	wait_until not_running "$check" ||
		{ kill -KILL "$check" 2>/dev/null || true; show running; fail "a stopped sweep left its check (pid $check) running"; }
done <"$work/running.state/pids"
[ "$left" = 0 ] || fail "a stopped sweep ended before $left of its checks"
wait_until leases_are 0 || fail "a sweep stopped while checks ran left $(leases_now) lease(s)"
echo "PASS: a sweep stopped while it waits, or while checks run, leaves no check and no lease"

# ---------------------------------------------------------------------------
# 15. The daemon goes away after the sweep found it.
# ---------------------------------------------------------------------------
# The sweep's CLI in this case: the real one, but the daemon is stopped just
# before its first `run` asks (gone-before), or once that `run` holds its lease
# and starts the sweep again (gone-after).
cat >"$work/bin/stop-daemon-then" <<'EOF'
#!/usr/bin/env bash
# As the test's own cleanup: only while the PID still names a daemon under $work.
. "$GONE_OWNED/owned_process.sh"
owned_process_stop "$GONE_PID" "$GONE_WORK/"
for _ in $(seq 1 200); do
	RUNQUOTA_STRICT=1 "$GONE_CLI" status >/dev/null 2>&1 || exec "$@"
	sleep 0.05
done
echo "fixture: the daemon still answers" >&2
exit 99
EOF
cat >"$work/bin/runquota-gone" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" != run ] || [ -e "$GONE_MARK" ]; then exec "$GONE_CLI" "$@"; fi
: >"$GONE_MARK"
stop="$(dirname "$0")/stop-daemon-then"
[ "$GONE_WHEN" = after ] || exec "$stop" "$GONE_CLI" "$@"
# The sweep's own command is the last two words: bash and the script.
exec "$GONE_CLI" "${@:1:$#-2}" "$stop" "${@: -2}"
EOF
chmod +x "$work/bin/stop-daemon-then" "$work/bin/runquota-gone"
# Under a parent's lease (under-parent) the sweep takes none of its own, so its
# first `run` is a check's.
for gone in before after under-parent; do
	start_daemon "$work/gone-$gone/runquotad.sock" "" 8000 $((16 * gib))
	sweep_cli="$work/bin/runquota-gone"
	found_by=REPRO_HOST_RUNQUOTA_SOCKETS
	if [ "$gone" = under-parent ]; then
		found_by=RUNQUOTA_SOCKET
		# Room for one check at a time, so none has a lease when the daemon goes.
		wrap=("$rq_cli" run --width 4 --mem 3GiB --)
	fi
	sweep "gone-$gone" "$no_user" "$no_host" "$found_by=$work/gone-$gone/runquotad.sock" \
		"GONE_PID=${daemon_pids[${#daemon_pids[@]} - 1]}" "GONE_CLI=$rq_cli" "GONE_WHEN=$gone" \
		"GONE_MARK=$work/gone-$gone.mark" "GONE_OWNED=$repo/scripts/lib" "GONE_WORK=$work" REPRO_LINT_CHECK_MEM=3GiB
	unset sweep_cli
	wrap=()
	if [ ! -e "$work/gone-$gone.mark" ] || grep -q '^fixture: ' "$work/gone-$gone.out"; then
		show "gone-$gone"
		fail "fixture: the daemon was not stopped"
	fi
done
[ "$(cat "$work/gone-before.status")" != 0 ] || { show gone-before; fail "a sweep whose daemon went away before its lease ended with status 0"; }
[ ! -s "$work/gone-before.state/leases" ] || { show gone-before; fail "a sweep whose daemon went away before its lease ran its checks without one"; }
[ "$(wc -l <"$work/gone-after.state/leases")" -eq "$total_checks" ] ||
	{ show gone-after; fail "a sweep whose daemon went away while it held its lease did not run every check"; }
[ "$(max_of gone-after)" = 1 ] ||
	{ show gone-after; fail "a sweep whose daemon went away ran $(max_of gone-after) checks of 3 GiB at once in a lease of 3 GiB"; }
[ "$(cat "$work/gone-under-parent.status")" != 0 ] ||
	{ show gone-under-parent; fail "a sweep whose checks got no lease ended with status 0"; }
[ ! -s "$work/gone-under-parent.state/leases" ] ||
	{ show gone-under-parent; fail "a check ran without a lease after the daemon went away"; }
echo "PASS: a daemon that goes away -> refused before the lease; within the lease's memory after it; no check unleased"

# ---------------------------------------------------------------------------
# 16. What the second start is told.
# ---------------------------------------------------------------------------
only_env() { # only_env <sweep> <record>: what every check saw
	local seen
	seen="$(sort -u "$work/$1.state/env")"
	[ "$seen" = "$2" ] || { show "$1"; fail "$1: the checks saw '$seen', expected '$2'"; }
}
# Enough for one ordinary check. Only the first start sees it, as when RunQuota
# starts the second one in a cgroup of its own.
cat >"$work/bin/runquota-moves" <<'EOF'
#!/usr/bin/env bash
unset TEST_HEADROOM_MB
exec "$MOVES_CLI" "$@"
EOF
chmod +x "$work/bin/runquota-moves"
sweep_cli="$work/bin/runquota-moves"
sweep headroom "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" "MOVES_CLI=$rq_cli" TEST_HEADROOM_MB=3000
unset sweep_cli
passed headroom "the sweep of a caller with 3000 MiB of headroom failed"
[ "$(max_of headroom)" = 1 ] ||
	{ show headroom; fail "a caller with 3000 MiB of headroom ran $(max_of headroom) checks of 2688 MiB at once"; }
only_env headroom "cap=advisory marker=unset"
sweep cap-mode "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" RUNQUOTA_MEMORY_CAP=off
passed cap-mode "the sweep of a caller that chose a memory cap mode failed"
only_env cap-mode "cap=off marker=unset"
# The marker set by the caller, by mistake: the sweep then takes no lease of its
# own, but every check still takes one, and the figure still bounds them.
sweep outside "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_SWEEP_HEADROOM_MB=3000
passed outside "the sweep with the marker set from outside failed"
[ "$(said_outer outside)" = 0 ] && [ "$(leased_count outside)" = "$total_checks" ] && [ "$(max_of outside)" = 1 ] ||
	{ show outside; fail "with the marker set from outside $(leased_count outside) of $total_checks checks ran leased, $(max_of outside) at once"; }
only_env outside "cap=unset marker=unset"
echo "PASS: the second start keeps the caller's headroom and memory cap mode, and hides its marker"

# ---------------------------------------------------------------------------
# 17. REPRO_LINT_JOBS and sizes in bytes.
# ---------------------------------------------------------------------------
sweep jobs "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_JOBS=2
passed jobs "the sweep with REPRO_LINT_JOBS=2 failed"
grep -qF '(1 to 2 CPUs, 8064MiB)' "$work/jobs.out" || { show jobs; fail "REPRO_LINT_JOBS=2 did not lower the width of the lease"; }
wrap=("$rq_cli" run --width 4 --mem 3GiB --)
sweep declared-jobs "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" REPRO_LINT_JOBS=4
sweep bytes "RUNQUOTA_SOCKET=$big_sock" "$no_user" "$no_host" "REPRO_LINT_CHECK_MEM=$((1536 * mib + 1))"
wrap=()
passed declared-jobs "the sweep with REPRO_LINT_JOBS=4 under a declared 3 GiB parent failed"
[ "$(max_of declared-jobs)" = 1 ] ||
	{ show declared-jobs; fail "REPRO_LINT_JOBS=4 ran $(max_of declared-jobs) checks of 2688 MiB at once in a lease of 3 GiB"; }
passed bytes "the sweep with a reservation in bytes failed"
[ "$(max_of bytes)" = 1 ] ||
	{ show bytes; fail "$(max_of bytes) checks of 1.5 GiB and one byte ran at once in a lease of 3 GiB"; }
echo "PASS: REPRO_LINT_JOBS lowers the lease's width and does not lift its memory; bytes round up"

# ---------------------------------------------------------------------------
# 18. How a stopped sweep ends.
# ---------------------------------------------------------------------------
# A background job of a script starts with SIGINT ignored, and bash cannot trap
# a signal that was ignored at its start, so both signals are reset first.
reset_signals='import os, signal, sys
for s in (signal.SIGINT, signal.SIGHUP): signal.signal(s, signal.SIG_DFL)
os.execvp(sys.argv[1], sys.argv[1:])'
# start_sweep <name> <hang> [env]: one check at a time; its pid is in $pid.
start_sweep() {
	new_state "$1"
	(
		wrap=(python3 -I -c "$reset_signals")
		exec_sweep "$1" "$no_user" "$no_host" REPRO_LINT_JOBS=1 "NIM_STUB_HANG=$2" "${@:3}"
	) >"$work/$1.out" 2>&1 &
	pid=$!
	client_pids=("$pid")
	wait_until test -s "$work/$1.state/pids" || { show "$1"; fail "fixture: the hanging check never started"; }
}
ended_with() { # ended_with <name> <status>
	local status=0
	wait_until not_running "$pid" || { show "$1"; fail "$1: the stopped sweep did not end"; }
	wait "$pid" || status=$?
	client_pids=()
	[ "$status" = "$2" ] || { show "$1"; fail "$1: the stopped sweep ended with status $status, expected $2"; }
}
for signal in "INT 130" "HUP 129"; do
	name="stopped-${signal% *}"
	start_sweep "$name" 1
	kill -s "${signal% *}" "$pid"
	ended_with "$name" "${signal#* }"
	grep -q "terminated by SIG${signal% *} with 1 check(s) running" "$work/$name.out" ||
		{ show "$name"; fail "$name: the sweep does not say which signal ended it"; }
done
for how in unleased leased; do
	name="stubborn-$how"
	if [ "$how" = leased ]; then start_sweep "$name" ignore "RUNQUOTA_SOCKET=$stop_sock"; else start_sweep "$name" ignore; fi
	[ "$(leased_count "$name")" = "$([ "$how" = leased ] && echo 1 || echo 0)" ] || fail "fixture: the check of $name did not run $how"
	kill -TERM "$pid"
	ended=1
	wait_until not_running "$pid" || ended=0
	left=0
	while read -r check; do not_running "$check" || left=$((left + 1)); done <"$work/$name.state/pids"
	# Released before the verdict, so that no failure leaves the check running.
	: >"$work/$name.state/release"
	[ "$ended" = 1 ] || { show "$name"; fail "a sweep whose check ignores the TERM did not end ($how)"; }
	ended_with "$name" 143
	grep -q '1 check(s) did not end within 10 s of the signal and are killed' "$work/$name.out" ||
		{ show "$name"; fail "a check that ignored the TERM is not reported ($how)"; }
	[ "$left" = 0 ] || { show "$name"; fail "a check that ignored the TERM ran on after the sweep ($how)"; }
	wait_until leases_are 0 || fail "a killed check left $(leases_now) lease(s)"
done
echo "PASS: a stopped sweep ends with its signal's status, and a check that ignores it is killed after 10 s"

echo "ALL PASS: the lint's nim checks are admitted by RunQuota, or bounded where none answers"
