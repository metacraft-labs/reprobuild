#!/usr/bin/env bash
# The tests that start a real `runquotad` stop it when they end early, on an
# OS that has no `/proc`.
#
# Subjects: tests/test_run_tests_runquota_endpoint.sh and
# tests/test_lint_nim_checks_are_admitted.sh. Each starts a daemon in the
# background and stops it from its EXIT trap. The trap used to signal the
# daemon only when `/proc/<pid>/cmdline` named this test's directory. macOS
# has no `/proc`, so there the condition was false: a run that ended before
# the test's own `kill -KILL` (a failed case, a cancelled job) left the daemon
# running and deleted its directory from under it.
#
# THE EMULATED OS. On Linux each subject runs in a user and mount namespace
# (`unshare -Urm`) whose `/proc` is an empty tmpfs, with `uname -s` answering
# Darwin: the two facts the subjects meet on macOS. macOS still has a working
# `ps` (BSD ps asks the kernel through sysctl, not `/proc`), and procps `ps`
# cannot work without `/proc`, so `ps` is a stub that answers
# `ps -o command= -p <pid>` (and `-ww`) from the real `/proc`, bind-mounted
# out of sight before the mask. That stub is the one fake here, and it is
# justified because it stands in for the OS's own process listing, which is
# not under test. The `runquota` and `runquotad` the subjects start are the
# real binaries, given the real `/proc` back in a nested mount namespace: the
# Nim runtime reads `/proc/self/exe`, and on macOS it uses the OS's own call
# instead, so hiding `/proc` from them would test nothing about the subjects.
# On an OS other than Linux no emulation is needed and the subjects run as
# they are.
#
# THE CANCELLATION. The daemon wrapper sends SIGTERM to the subject as soon as
# the daemon's socket exists, as a cancelled CI job or an operator's Ctrl-C
# does. The subject's EXIT trap then runs with the daemon alive, which is the
# path the issue reads. After the subject exits, no process whose command line
# names the subject's `mktemp -d` directory may remain.
#
# Cases:
#   0. The emulation holds: no `/proc/self`, `uname -s` is Darwin, the stub
#      `ps` names a live process (else nothing below means anything).
#   1. test_run_tests_runquota_endpoint.sh cancelled while its daemon runs.
#   2. test_lint_nim_checks_are_admitted.sh cancelled while its first daemon
#      runs.
#   3. test_run_tests_runquota_endpoint.sh run to the end under the emulation
#      passes and leaves nothing behind.
#
# Falsifying mutation: restoring the `/proc/$pid/cmdline` test in either
# subject's cleanup fails its case 1 or 2 with "left running".
#
# `runquota` and `runquotad` are required (RUNQUOTA_BIN / RUNQUOTAD_BIN, a
# sibling ../runquota/build/bin, or PATH), and on Linux unprivileged user
# namespaces; a missing one FAILS the test.
#
#   bash tests/test_runquota_daemon_tests_stop_their_daemon_without_proc.sh
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
cleanup() {
	# A subject this test could not make clean up after itself leaves its
	# daemon behind; stop every process naming this test's directory, which
	# only processes started under it do.
	local pid
	for pid in $(leftovers "$work/"); do kill -KILL "$pid" 2>/dev/null || true; done
	rm -rf "${work:?}"
}
trap cleanup EXIT
fail() {
	echo "FAIL: $*" >&2
	exit 1
}

# leftovers <needle>: PIDs of processes whose command line contains <needle>,
# other than this shell and the `ps` asked. Outside the emulation, so `ps` is
# the real one on every OS.
leftovers() {
	ps -ww -axo pid=,command= | while read -r pid command; do
		[ "$pid" = "$$" ] && continue
		case "$command" in
		"ps -ww -axo"*) continue ;;
		*"$1"*) echo "$pid" ;;
		esac
	done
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

emulate=0
unshare_bin=""
mount_bin=""
if [ "$(uname -s)" = Linux ]; then
	emulate=1
	unshare -Urm true 2>/dev/null ||
		fail "unshare -Urm failed: unprivileged user namespaces are needed to hide /proc"
	unshare_bin="$(command -v unshare)"
	# The util-linux `mount` beside `unshare`, not a setuid wrapper earlier on
	# PATH (NixOS's /run/wrappers/bin/mount): the wrapper reads
	# /proc/self/exe, so it cannot run once /proc is hidden.
	mount_bin="$(dirname "$(readlink -f "$unshare_bin")")/mount"
	[ -x "$mount_bin" ] || mount_bin="$(command -v mount)"
fi

realproc="$work/realproc"
emu="$work/emu-bin"
mkdir -p "$realproc" "$emu"

# The stub `ps`: `ps [-ww] -o command= -p <pid>` from the real /proc.
cat >"$emu/ps" <<EOF
#!/usr/bin/env bash
pid=""
while [ "\$#" -gt 0 ]; do
	case "\$1" in
	-p) pid="\$2"; shift 2 ;;
	-ww | -o | command=) shift ;;
	-o*) shift ;;
	*) echo "stub ps: unsupported argument \$1" >&2; exit 2 ;;
	esac
done
[ -n "\$pid" ] && [ -r "$realproc/\$pid/cmdline" ] || exit 1
tr '\0' ' ' <"$realproc/\$pid/cmdline"
echo
EOF
cat >"$emu/uname" <<'EOF'
#!/usr/bin/env bash
echo Darwin
EOF

# real_proc_wrapper <out> <binary>: runs <binary> with the real /proc back.
# With CANCEL_PIDFILE set it also sends SIGTERM to the PID in that file once
# the --socket it was given exists, the first time only.
real_proc_wrapper() {
	cat >"$1" <<EOF
#!/usr/bin/env bash
sock=""
prev=""
for a in "\$@"; do [ "\$prev" = --socket ] && sock="\$a"; prev="\$a"; done
if [ -n "\$sock" ] && [ -n "\${CANCEL_PIDFILE:-}" ] && [ -f "\$CANCEL_PIDFILE" ]; then
	target="\$(cat "\$CANCEL_PIDFILE")"
	rm -f "\$CANCEL_PIDFILE"
	(
		for _ in \$(seq 1 400); do [ -S "\$sock" ] && break; sleep 0.05; done
		# Record that the daemon was up when the subject was cancelled: a
		# cancellation before it started would leave nothing to stop and pass
		# for the wrong reason.
		[ -S "\$sock" ] && : >"\$CANCEL_PIDFILE.daemon-up"
		kill -TERM "\$target" 2>/dev/null
	) </dev/null >/dev/null 2>&1 &
fi
if [ $emulate = 1 ]; then
	exec "$unshare_bin" -m --propagation private -- bash -c '"$mount_bin" --rbind "\$0" /proc && exec "\$@"' \\
		"$realproc" "$2" "\$@"
fi
exec "$2" "\$@"
EOF
	chmod +x "$1"
}
real_proc_wrapper "$emu/runquotad-wrapped" "$rq_daemon"
real_proc_wrapper "$emu/runquota-wrapped" "$rq_cli"
chmod +x "$emu/ps" "$emu/uname"

# as_macos <dir> <command...>: <command> in the emulated OS, its TMPDIR <dir>.
# Leaves its status in $status and its output in <dir>.out. With a
# CANCEL_PIDFILE in the environment, the PID of the command is written there.
as_macos() {
	local dir="$1"
	shift
	mkdir -p "$dir"
	status=0
	if [ "$emulate" = 1 ]; then
		# `unshare` execs bash, which execs the command: one PID throughout.
		env TMPDIR="$dir" PATH="$emu:$PATH" RUNQUOTA_BIN="$emu/runquota-wrapped" \
			RUNQUOTAD_BIN="$emu/runquotad-wrapped" \
			unshare -Urm -- bash -c 'mount --rbind /proc "$0" && mount -t tmpfs none /proc && exec "$@"' \
			"$realproc" "$@" >"$dir.out" 2>&1 &
	else
		env TMPDIR="$dir" RUNQUOTA_BIN="$emu/runquota-wrapped" RUNQUOTAD_BIN="$emu/runquotad-wrapped" \
			"$@" >"$dir.out" 2>&1 &
	fi
	local pid="$!"
	if [ -n "${CANCEL_PIDFILE:-}" ]; then echo "$pid" >"$CANCEL_PIDFILE"; fi
	wait "$pid" || status=$?
}

# expect_nothing_left <dir> <what>: no process names <dir>/ (a daemon reaped by
# the subject is gone before the subject exits; allow a stray a moment).
expect_nothing_left() {
	local left=""
	for _ in $(seq 1 20); do
		left="$(leftovers "$1/")"
		[ -z "$left" ] && return 0
		sleep 0.1
	done
	ps -ww -o pid=,command= -p "$(echo "$left" | paste -sd, -)" >&2 || true
	fail "$2: left running after it exited: $(echo "$left" | paste -sd' ' -)"
}

# 0. The emulation is what it claims to be.
if [ "$emulate" = 1 ]; then
	as_macos "$work/c0" bash -c '
		[ ! -e /proc/self ] || { echo "/proc is visible"; exit 1; }
		[ "$(uname -s)" = Darwin ] || { echo "uname is not Darwin"; exit 1; }
		sleep 30 & p=$!
		case "$(ps -ww -o command= -p "$p")" in "sleep 30"*) ;; *) echo "stub ps does not name a live process"; exit 1 ;; esac
		kill "$p"
		ps -o command= -p 999999999 && { echo "stub ps names a process that does not exist"; exit 1; }
		exit 0'
	[ "$status" = 0 ] || fail "the emulated OS is not what this test needs: $(cat "$work/c0.out")"
	echo "PASS: the emulated OS has no /proc, says Darwin, and its ps names live processes"
fi

# 1. The endpoint test, cancelled while its daemon runs.
CANCEL_PIDFILE="$work/c1.cancel" as_macos "$work/c1" bash "$repo/tests/test_run_tests_runquota_endpoint.sh"
[ ! -f "$work/c1.cancel" ] || fail "test_run_tests_runquota_endpoint.sh never started its daemon: $(cat "$work/c1.out")"
[ -f "$work/c1.cancel.daemon-up" ] || fail "test_run_tests_runquota_endpoint.sh was cancelled before its daemon's socket existed: $(cat "$work/c1.out")"
[ "$status" = 143 ] || fail "test_run_tests_runquota_endpoint.sh was not ended by the SIGTERM (status $status): $(cat "$work/c1.out")"
expect_nothing_left "$work/c1" "the runquotad of test_run_tests_runquota_endpoint.sh, cancelled"
echo "PASS: test_run_tests_runquota_endpoint.sh, cancelled with no /proc, stops its daemon"

# 2. The lint admission test, cancelled while its first daemon runs.
CANCEL_PIDFILE="$work/c2.cancel" as_macos "$work/c2" bash "$repo/tests/test_lint_nim_checks_are_admitted.sh"
[ ! -f "$work/c2.cancel" ] || fail "test_lint_nim_checks_are_admitted.sh never started its daemon: $(cat "$work/c2.out")"
[ -f "$work/c2.cancel.daemon-up" ] || fail "test_lint_nim_checks_are_admitted.sh was cancelled before its daemon's socket existed: $(cat "$work/c2.out")"
[ "$status" = 143 ] || fail "test_lint_nim_checks_are_admitted.sh was not ended by the SIGTERM (status $status): $(cat "$work/c2.out")"
expect_nothing_left "$work/c2" "the runquotad of test_lint_nim_checks_are_admitted.sh, cancelled"
echo "PASS: test_lint_nim_checks_are_admitted.sh, cancelled with no /proc, stops its daemon"

# 3. The endpoint test, run to the end: it passes there too.
as_macos "$work/c3" bash "$repo/tests/test_run_tests_runquota_endpoint.sh"
[ "$status" = 0 ] || fail "test_run_tests_runquota_endpoint.sh fails with no /proc (status $status): $(cat "$work/c3.out")"
expect_nothing_left "$work/c3" "test_run_tests_runquota_endpoint.sh, run to the end"
echo "PASS: test_run_tests_runquota_endpoint.sh passes with no /proc and leaves nothing behind"

echo "ALL PASS: the RunQuota daemon tests stop their daemon on an OS with no /proc"
