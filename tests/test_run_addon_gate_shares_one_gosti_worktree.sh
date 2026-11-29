#!/usr/bin/env bash
# VM gates started at the same moment in one tree all get the pinned gosti
# worktree: scripts/run_addon_gate.sh checks it out once, under a lock, and
# no gate fails because another one was checking it out. Before the lock,
# gates started within seconds of each other in a fresh tree all ran
# `git worktree add` on the same path and all exited 128.
#
# This runs the REAL scripts/run_addon_gate.sh, from a scratch copy of the
# tree that holds just what the script reads before it boots anything (the
# script, scripts/lib, the gosti pin, one gate source), beside a real git
# clone standing in for ../vm-harness, with a real `git worktree add`.
# Nothing is stubbed. Each run is stopped at the first check after the
# gosti block by a PATH that lacks the VM backend: with
# REPRO_ADDON_BACKEND=incus and no `incus`, a run that got past the gosti
# block exits 2 saying "incus is not on PATH", and one that failed in it
# exits with git's status (128) or the gosti block's reason. That stop is
# what makes the case cheap and deterministic: no KVM, no nim, no guest.
#
# Cases: N runs released together from a barrier into a fresh tree each
# reach the backend check, the worktree is complete at the pin and is
# registered once in the clone; a second round, with the worktree in
# place, does the same without adding it again.
#
# Falsifying mutation: the unlocked check-and-add the script had before
# (`[ -f "$wt/src/gosti.nim" ] || git worktree add ...`) fails the first
# case -- the runs race on the same path and most exit 128, as in the A9
# round-23 measurement. The case is repeated over several fresh trees so a
# lucky interleaving cannot pass it.
#
# Start it from a shell no exec-propagating interposer is loaded into (an
# agent harness's command-trace shim): the gate script's preload guard
# (scripts/lib/foreign_preload.sh) refuses to run under one, and every gate
# would then fail for that reason instead. `systemd-run --user --wait
# --pipe --setenv=PATH="$PATH" -- bash <this file>` starts it from the user
# manager (the PATH, because the manager's own may lack git and flock).
#
#   bash tests/test_run_addon_gate_shares_one_gosti_worktree.sh
set -euo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
for t in git flock; do
  command -v "$t" >/dev/null || fail "$t is required"
done
runs=8      # gates started together, as the A9 cells did (four failed there)
rounds=5    # fresh trees, each a new race

scratch="$(mktemp -d "${TMPDIR:-/tmp}/run-addon-gate-gosti.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT

# The PATH the gate runs under: the tools the script uses up to and through
# the gosti block, and no `incus`, so it stops at the backend check.
bin="$scratch/bin"
mkdir -p "$bin"
for t in bash env git flock tr mkdir dirname cat sed rm; do
  p="$(command -v "$t")" || fail "$t is required"
  ln -s "$p" "$bin/$t"
done

# The gosti clone: a real repository with enough files that a checkout
# takes long enough to overlap, and src/gosti.nim, which is what the script
# tests for.
clone="$scratch/clone"
git init -q "$clone"
mkdir -p "$clone/src" "$clone/.agents" "$clone/guest-recipes"
echo 'discard' > "$clone/src/gosti.nim"
for i in $(seq 1 400); do
  echo "file $i" > "$clone/guest-recipes/r$i.txt"
  echo "note $i" > "$clone/.agents/n$i.md"
done
git -C "$clone" add -A
git -C "$clone" -c user.name=t -c user.email=t@example.invalid commit -q -m pin
pin="$(git -C "$clone" rev-parse HEAD)"

# make_tree <dir>: a scratch reprobuild tree beside a vm-harness clone.
make_tree() {
  local ws="$1"
  mkdir -p "$ws/reprobuild/scripts" "$ws/reprobuild/tests/e2e/addon"
  cp "$repo/scripts/run_addon_gate.sh" "$ws/reprobuild/scripts/"
  cp -r "$repo/scripts/lib" "$ws/reprobuild/scripts/"
  echo "$pin" > "$ws/reprobuild/tests/e2e/addon/gosti.pin"
  echo 'discard' > "$ws/reprobuild/tests/e2e/addon/t_gate.nim"
  ln -s "$clone" "$ws/vm-harness"
}

# race <tree>: start $runs gates released together; check every one reached
# the backend check and the worktree is whole.
race() {
  local ws="$1" i rc out wt
  local go="$ws/go"
  for i in $(seq 1 "$runs"); do
    (
      while [ ! -e "$go" ]; do :; done
      rc=0
      env -i PATH="$bin" HOME="$scratch" REPRO_ADDON_BACKEND=incus \
        bash "$ws/reprobuild/scripts/run_addon_gate.sh" t_gate \
        >"$ws/out.$i" 2>&1 || rc=$?
      echo "$rc" >"$ws/rc.$i"
    ) &
  done
  : >"$go"
  wait
  for i in $(seq 1 "$runs"); do
    rc="$(cat "$ws/rc.$i")"
    out="$(cat "$ws/out.$i")"
    if [ "$rc" != 2 ] || ! grep -q 'incus is not on PATH' <<<"$out"; then
      fail "gate $i of $runs in $ws did not get past the gosti block (exit $rc): $out"
    fi
  done
  wt="$ws/reprobuild/build/gosti-$pin"
  [ -f "$wt/src/gosti.nim" ] || fail "$wt has no src/gosti.nim"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$pin" ] || fail "$wt is not at the pin"
  [ -z "$(git -C "$wt" status --porcelain)" ] || fail "$wt is not a clean checkout"
}

for r in $(seq 1 "$rounds"); do
  ws="$scratch/ws$r"
  make_tree "$ws"
  race "$ws"
  # The worktree is in place now: a second round must find it and not try
  # to add it again.
  rm -f "$ws"/go "$ws"/rc.* "$ws"/out.*
  race "$ws"
done
# One worktree per tree, each registered once in the clone.
n="$(git -C "$clone" worktree list --porcelain | grep -c "^worktree .*/build/gosti-$pin\$")"
[ "$n" -eq "$rounds" ] || fail "the clone registers $n gosti worktrees, expected $rounds"

echo "PASS"
