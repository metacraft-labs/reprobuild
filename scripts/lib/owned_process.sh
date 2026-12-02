# shellcheck shell=bash
# Stop a process this script started, by its recorded PID, and only while
# that PID still names it.
#
# A test that starts a daemon in the background stops it from its EXIT trap.
# A PID alone is not enough to signal: once the daemon has exited, the number
# can be reused by an unrelated process. So the trap first checks that the PID
# is alive and that its command line still contains a string only this
# script's process carries (its `mktemp -d` directory), and never signals a
# process by name.
#
# The check asks `ps`, not `/proc`: macOS has no `/proc`, and a check that
# reads `/proc/<pid>/cmdline` is false there, so the daemon was never
# signalled and the trap deleted its directory from under it. `ps -o command=
# -p <pid>` exists on Linux (procps) and on macOS (BSD ps); `-ww` stops
# either from truncating a long command line to the terminal width.
#   procps:  https://man7.org/linux/man-pages/man1/ps.1.html
#   BSD ps:  https://man.freebsd.org/cgi/man.cgi?query=ps
#
#   owned_process_is_ours <pid> <needle>   true while <pid> is alive and its
#                                          command line contains <needle>
#   owned_process_stop <pid> <needle>      SIGTERM it and reap it, if ours;
#                                          a no-op otherwise (never fails)

owned_process_is_ours() {
  local pid="$1" needle="$2" command
  # An empty needle would match every process. A PID that is not a positive
  # decimal would make `kill -0` address a process group (0, -N) or fail.
  [ -n "$needle" ] || return 1
  case "$pid" in
  "" | 0 | *[!0-9]*) return 1 ;;
  esac
  kill -0 "$pid" 2>/dev/null || return 1
  command="$(ps -ww -o command= -p "$pid" 2>/dev/null)" || return 1
  case "$command" in
  *"$needle"*) return 0 ;;
  esac
  return 1
}

owned_process_stop() {
  local pid="$1" needle="$2"
  if owned_process_is_ours "$pid" "$needle"; then
    kill "$pid" 2>/dev/null || true
    # Reaps it when it is this shell's child; returns at once otherwise.
    wait "$pid" 2>/dev/null || true
  fi
  return 0
}
