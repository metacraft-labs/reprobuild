# shellcheck shell=bash
# Check out the pinned gosti revision into a detached worktree, once, however
# many VM gates ask for it at the same moment.
#
# scripts/run_addon_gate.sh compiles every gate against the gosti revision
# in tests/e2e/addon/gosti.pin. With no GOSTI_SRC it checks that revision out
# of a sibling gosti (or vm-harness) clone into build/gosti-<pin>. Gates are
# routinely started together in one tree (the A9 cells), and the earlier
# unlocked "is it there? then add it" let every one of them see it missing:
# four gates started within two seconds all ran `git worktree add` on the
# same path and all exited 128 -- two with `fatal: cannot create directory
# at '.agents'`, two finding the clone's lock file held.
#
# The check, the fetch of the pin and the add therefore run under an
# exclusive flock(1) on `<worktree>.lock`, beside the worktree, and the
# check is made only once the lock is held: the gate that wins adds the
# worktree, every other one waits for it and then finds it complete. There
# is deliberately no unlocked "already there" shortcut. `git worktree add`
# writes files in index order and src/gosti.nim is not the last of them
# (src/gosti/*, tests/ follow it), so a gate testing for it without the
# lock can find it while another gate is still checking the rest out, and
# go on to compile a half-written tree. The lock is held for a file test
# once the worktree exists, so taking it every time costs nothing.
#
#   gosti_worktree_ensure <clone> <pin> <worktree>
#
# Returns 0 once <worktree>/src/gosti.nim exists at <pin>; 2 with the reason
# on stderr when flock is missing or the clone cannot provide the pin; git's
# own status when `git worktree add` fails.

gosti_worktree_ensure() {
  local clone="$1" pin="$2" wt="$3"
  command -v flock >/dev/null || {
    echo "run_addon_gate: flock is not on PATH (it serialises the gosti worktree checkout)" >&2
    return 2
  }
  mkdir -p "$(dirname "$wt")"
  (
    flock 9
    # Added already, by an earlier gate or by one this gate waited for.
    [ -f "$wt/src/gosti.nim" ] && exit 0
    git -C "$clone" cat-file -e "$pin^{commit}" 2>/dev/null ||
      git -C "$clone" fetch -q origin "$pin" || {
        echo "run_addon_gate: $clone cannot provide the pinned gosti $pin" >&2; exit 2; }
    git -C "$clone" worktree add -q --detach "$wt" "$pin"
  ) 9>"$wt.lock"
}
