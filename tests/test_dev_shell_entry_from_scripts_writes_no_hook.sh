#!/usr/bin/env bash
# SEC-1015: the dev shell the commit-time lint enters changes no hook file.
# scripts/pre_commit_lint.sh enters it from INSIDE the pre-commit hook: the
# rooted profile of scripts/lib/rooted_dev_shell.sh, the flake at the checkout
# root, the working directory <root>/scripts, and the environment Git gives a
# hook. In a linked worktree that environment carries GIT_DIR, under which
# `git rev-parse --show-toplevel` answers the current directory, so the
# shell's checkout guard used to pass in <worktree>/scripts and the old
# assert-managed-hooks.sh ran `hooks ensure` with the first `repro` on PATH,
# re-anchoring the shared hooks mid-commit. This test reproduces that: a real
# `git commit` whose pre-commit hook runs the checkout's own
# scripts/pre_commit_lint.sh, once in the main checkout and once in a linked
# worktree of it. The checkout's Justfile is replaced by a `lint` recipe that
# only reports what the lint would see. And the shell's cargo shim must come
# from the engine the hooks are anchored to, never from a `repro` first on
# PATH.
#
# The checkout is a throwaway copy of the tree under test (its tracked files,
# committed into a fresh repository), so the real repository's shared hooks
# are never in reach. Its managed hooks are stand-ins recording the anchor X,
# an engine whose prefix ships libexec/repro-cargo-shim/cargo; the stand-in
# pre-commit dispatcher makes the lint's shell entry. Planted where the old
# shell hook looked: an executable build/bin/repro in each checkout and a
# `repro` first on PATH (with a shim of its own), both of which rewrite every
# hook and record that they ran if anything runs them.
#
# Asserted, for the main checkout and for a linked worktree of it:
#   - every hook file is byte-identical after the commit;
#   - neither planted binary ran;
#   - on Linux, `cargo` in the shell is X's shim, not the PATH repro's;
#   - `git -C <temporary repository>` inside the lint answers about that
#     repository, not about the checkout being committed (the lint starts
#     without the repository bindings Git exports to the hook).
#
# It evaluates the real dev shell (minutes, cached after the first entry), so
# it is run by `just dev-shell-hooks`, not on every commit.
#
#   bash tests/test_dev_shell_entry_from_scripts_writes_no_hook.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v nix >/dev/null 2>&1 || fail "nix is not on PATH"

SCRATCH="$(mktemp -d)"
trap 'chmod -R u+w "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH" || :' EXIT
CLONE="$SCRATCH/checkout"
git init -q -b main "$CLONE"
(cd "$REPO" && git ls-files -z | while IFS= read -r -d '' f; do
	[ -e "$f" ] || [ -L "$f" ] || continue
	printf '%s\0' "$f"
done) | (cd "$REPO" && tar --null -T - -cf -) | tar -xf - -C "$CLONE"
git -C "$CLONE" add -A
git -C "$CLONE" -c user.email=t@example.invalid -c user.name=T \
	commit -q --no-verify -m "copy of the tree under test"
HOOKS="$CLONE/.git/hooks"
RAN="$SCRATCH/ran.log"

shim_engine() { # $1: prefix -- an engine laid out with a cargo shim
	mkdir -p "$1/bin" "$1/libexec/repro-cargo-shim"
	printf '#!/bin/sh\necho "%s ran $*" >> %q\nexit 0\n' "$1" "$RAN" >"$1/bin/reprobuild"
	printf '#!/bin/sh\nexit 0\n' >"$1/libexec/repro-cargo-shim/cargo"
	chmod +x "$1/bin/reprobuild" "$1/libexec/repro-cargo-shim/cargo"
}
writer() { # $1: label, $2: path -- rewrites every hook if run
	mkdir -p "$(dirname "$2")"
	printf '#!/bin/sh\necho "%s ran $*" >> %q\nfor f in %q/*; do echo rewritten > "$f"; done\nexit 0\n' "$1" "$RAN" "$HOOKS" >"$2"
	chmod +x "$2"
}

X="$SCRATCH/engine x"
shim_engine "$X"
STUB_ROOT="$SCRATCH/path-repro"
shim_engine "$STUB_ROOT"
writer path-repro "$STUB_ROOT/bin/repro"
writer build-bin "$CLONE/build/bin/repro"
q="$(printf "'%s'" "$X/bin/reprobuild")"
# The lint the commit runs: the checkout's own scripts/pre_commit_lint.sh,
# started by the stand-in pre-commit dispatcher, with a Justfile whose `lint`
# reports what the lint sees instead of linting. Committed into the copy, as
# the copy's flake is evaluated from its git tree.
cat >"$CLONE/Justfile" <<'JUSTFILE'
set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

lint:
    command -v cargo > "$SEC1015_CARGO_OUT" || true
    git -C "$SEC1015_TMP_REPO" rev-parse --absolute-git-dir > "$SEC1015_GITDIR_OUT"
JUSTFILE
git -C "$CLONE" add Justfile
git -C "$CLONE" -c user.email=t@example.invalid -c user.name=T \
	commit -q --no-verify -m "a lint recipe that reports what it sees"
TMP_REPO="$SCRATCH/temporary repository"
git init -q "$TMP_REPO"
rm -f "$HOOKS"/*
for hook in pre-commit pre-push post-commit post-merge post-checkout; do
	printf '#!/usr/bin/env sh\n# reprobuild hook dispatcher protocol=2\n' >"$HOOKS/$hook"
	printf '#!/usr/bin/env sh\n# managed-by: reprobuild hooks ensure\nREPRO_INSTALLING_BUILD=%s\n' "$q" >"$HOOKS/$hook.repro-managed"
done
printf '[ -n "${SEC1015_LINT:-}" ] && exec bash "$PWD/scripts/pre_commit_lint.sh" 2>>"$SEC1015_ENTRY_ERR"\nexit 0\n' >>"$HOOKS/pre-commit"
chmod +x "$HOOKS"/*
snapshot() { (cd "$HOOKS" && for f in *; do printf '%s ' "$f"; cksum <"$f"; done); }
before="$(snapshot)"

commit_in() { # $1: the checkout to commit in; its pre-commit hook runs the lint
	local root="$1" out="$SCRATCH/cargo.out" gitdir="$SCRATCH/gitdir.out"
	rm -f "$out" "$gitdir" "$RAN"
	: >"$SCRATCH/enter.err"
	SEC1015_LINT=1 PATH="$STUB_ROOT/bin:$PATH" \
		SEC1015_CARGO_OUT="$out" SEC1015_GITDIR_OUT="$gitdir" \
		SEC1015_TMP_REPO="$TMP_REPO" SEC1015_ENTRY_ERR="$SCRATCH/enter.err" \
		git -C "$root" -c user.email=t@example.invalid -c user.name=T \
		commit -q --allow-empty -m "the lint from the pre-commit hook" ||
		fail "$root: the commit failed: $(tail -20 "$SCRATCH/enter.err")"
	[ "$(snapshot)" = "$before" ] || fail "$root: hook files changed during the commit"
	[ ! -e "$RAN" ] || fail "$root: a planted repro ran: $(cat "$RAN")"
	[ -e "$gitdir" ] || fail "$root: the lint did not run: $(tail -20 "$SCRATCH/enter.err")"
	[ "$(cat "$gitdir")" = "$TMP_REPO/.git" ] ||
		fail "$root: inside the lint, git -C <temporary repository> answered '$(cat "$gitdir")'"
	if [ "$(uname -s)" = Linux ]; then
		[ "$(cat "$out")" = "$X/libexec/repro-cargo-shim/cargo" ] ||
			fail "$root: cargo is '$(cat "$out")', not the anchored engine's shim"
	fi
}

commit_in "$CLONE"
WT="$SCRATCH/linked worktree"
git -C "$CLONE" worktree add -q "$WT" HEAD
mkdir -p "$WT/build/bin"
cp "$CLONE/build/bin/repro" "$WT/build/bin/repro"
commit_in "$WT"
echo OK
