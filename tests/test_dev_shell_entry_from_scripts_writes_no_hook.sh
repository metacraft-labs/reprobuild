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
# from the engine the hooks are anchored to, and only when that engine is the
# pinned one, never from a `repro` first on PATH or from a foreign anchor.
#
# The checkout is a throwaway copy of the tree under test (its tracked files,
# committed into a fresh repository), so the real repository's shared hooks
# are never in reach. Its managed hooks are stand-ins recording an anchor;
# the stand-in pre-commit dispatcher makes the lint's shell entry. P is the
# pinned engine the copy's flake names (nix/reprobuild-pin-anchor.nix,
# realised with `nix build` when the host lacks it); X is a foreign engine
# whose prefix ships libexec/repro-cargo-shim/cargo, a stub that records it
# ran. Planted where the old
# shell hook looked: an executable build/bin/repro in each checkout and a
# `repro` first on PATH (with a shim of its own), both of which rewrite every
# hook and record that they ran if anything runs them.
#
# Asserted, for the main checkout and for a linked worktree of it, with the
# hooks anchored to P:
#   - every hook file is byte-identical after the commit;
#   - neither planted binary ran;
#   - on Linux, `cargo` in the shell is P's shim, not the PATH repro's;
#   - `git -C <temporary repository>` inside the lint answers about that
#     repository, not about the checkout being committed (the lint starts
#     without the repository bindings Git exports to the hook).
# And in the main checkout with the hooks anchored to X: the same, except
# that on Linux `cargo` is NOT X's shim (nor the PATH repro's), X's shim did
# not run, and the shell printed one `no cargo shim` warning naming the anchor
# found (X), the anchor required (P) and the repair command.
#
# And the push-time checks (scripts/pre_push_suite_checks.sh) enter the same
# shell from scripts/ inside the pre-push hook, so a real `git push` from the
# linked worktree to a local bare remote, whose stand-in pre-push dispatcher
# runs them, must leave every hook file byte-identical and run neither planted
# binary, and `git -C <temporary repository>` inside the shell must answer
# about that repository. The copy's scripts/check_suite_case_counts.sh, the
# first check the script runs in the shell, is replaced by a probe that
# records that answer: under the GIT_DIR the hook carries it answers about
# the pushing worktree instead, which is how the script without its scrub of
# the hook's git environment fails here.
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
	printf '#!/bin/sh\necho "%s cargo shim ran $*" >> %q\nexit 0\n' "$1" "$RAN" >"$1/libexec/repro-cargo-shim/cargo"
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
# The push-time checks' first check, replaced by a probe of what it sees.
cat >"$CLONE/scripts/check_suite_case_counts.sh" <<'PROBE'
#!/usr/bin/env bash
git -C "$SEC1015_TMP_REPO" rev-parse --absolute-git-dir > "$SEC1015_PUSH_GITDIR_OUT"
PROBE
git -C "$CLONE" add Justfile scripts/check_suite_case_counts.sh
git -C "$CLONE" -c user.email=t@example.invalid -c user.name=T \
	commit -q --no-verify -m "a lint recipe and a push check that report what they see"
TMP_REPO="$SCRATCH/temporary repository"
git init -q "$TMP_REPO"

# P: the pinned engine the copy's flake names, read with the same expression
# the shell hook uses, and present on this host.
pinned="$(cd / && nix eval --impure --json --expr "
	let flake = builtins.getFlake \"git+file://$CLONE\"; in
	import $CLONE/nix/reprobuild-pin-anchor.nix
	  flake.inputs.metacraft-github-actions.pins builtins.currentSystem" 2>/dev/null)" ||
	fail "could not evaluate the pinned engine of the copy's flake"
P="$(printf '%s' "$pinned" | python3 -c 'import json,sys; print(json.load(sys.stdin)["anchor"])')"
P_INST="$(printf '%s' "$pinned" | python3 -c 'import json,sys; print(json.load(sys.stdin)["installable"])')"
P_PREFIX="$(dirname "$(dirname "$P")")"
[ -x "$P" ] || (cd / && nix build --no-link "$P_INST") || fail "could not realise the pinned engine $P_INST"
if [ "$(uname -s)" = Linux ]; then
	[ -x "$P_PREFIX/libexec/repro-cargo-shim/cargo" ] ||
		fail "the pinned engine $P_PREFIX ships no cargo shim; the positive case cannot be tested"
fi

install_hooks() { # $1: the anchor to record
	local q
	q="$(printf "'%s'" "$1")"
	rm -f "$HOOKS"/*
	for hook in pre-commit pre-push post-commit post-merge post-checkout; do
		printf '#!/usr/bin/env sh\n# reprobuild hook dispatcher protocol=2\n' >"$HOOKS/$hook"
		printf '#!/usr/bin/env sh\n# managed-by: reprobuild hooks ensure\nREPRO_INSTALLING_BUILD=%s\n' "$q" >"$HOOKS/$hook.repro-managed"
	done
	printf '[ -n "${SEC1015_LINT:-}" ] && exec bash "$PWD/scripts/pre_commit_lint.sh" 2>>"$SEC1015_ENTRY_ERR"\nexit 0\n' >>"$HOOKS/pre-commit"
	# The checks' own verdict is not under test (the probe above stands in
	# for the first); the probe's output says whether the shell ran.
	# shellcheck disable=SC2016 # expanded by the hook, not here
	printf '[ -n "${SEC1015_PUSH:-}" ] && bash "$PWD/scripts/pre_push_suite_checks.sh" >>"$SEC1015_ENTRY_ERR" 2>&1\nexit 0\n' >>"$HOOKS/pre-push"
	chmod +x "$HOOKS"/*
	before="$(snapshot)"
}
snapshot() { (cd "$HOOKS" && for f in *; do printf '%s ' "$f"; cksum <"$f"; done); }

commit_in() { # $1: the checkout to commit in, $2: the cargo expected (pinned|foreign)
	local root="$1" expect="$2" out="$SCRATCH/cargo.out" gitdir="$SCRATCH/gitdir.out" err="$SCRATCH/enter.err"
	rm -f "$out" "$gitdir" "$RAN"
	: >"$err"
	SEC1015_LINT=1 PATH="$STUB_ROOT/bin:$PATH" \
		SEC1015_CARGO_OUT="$out" SEC1015_GITDIR_OUT="$gitdir" \
		SEC1015_TMP_REPO="$TMP_REPO" SEC1015_ENTRY_ERR="$err" \
		git -C "$root" -c user.email=t@example.invalid -c user.name=T \
		commit -q --allow-empty -m "the lint from the pre-commit hook" ||
		fail "$root: the commit failed: $(tail -20 "$err")"
	[ "$(snapshot)" = "$before" ] || fail "$root: hook files changed during the commit"
	[ ! -e "$RAN" ] || fail "$root: a planted binary ran: $(cat "$RAN")"
	[ -e "$gitdir" ] || fail "$root: the lint did not run: $(tail -20 "$err")"
	[ "$(cat "$gitdir")" = "$TMP_REPO/.git" ] ||
		fail "$root: inside the lint, git -C <temporary repository> answered '$(cat "$gitdir")'"
	[ "$(uname -s)" = Linux ] || return 0
	local cargo
	cargo="$(cat "$out")"
	[ "$cargo" != "$STUB_ROOT/libexec/repro-cargo-shim/cargo" ] ||
		fail "$root: cargo is the shim of the repro first on PATH"
	if [ "$expect" = pinned ]; then
		[ "$cargo" = "$P_PREFIX/libexec/repro-cargo-shim/cargo" ] ||
			fail "$root: cargo is '$cargo', not the pinned engine's shim"
		! grep -q '^warning: no cargo shim' "$err" ||
			fail "$root: a no-shim warning for hooks anchored to the pin: $(grep '^warning: no cargo shim' "$err")"
	else
		[ "$cargo" != "$X/libexec/repro-cargo-shim/cargo" ] ||
			fail "$root: cargo is the shim of the foreign engine the hooks are anchored to"
		local warning repair
		warning="$(grep '^warning: no cargo shim' "$err")" ||
			fail "$root: no 'no cargo shim' warning for a foreign anchor: $(tail -20 "$err")"
		[ "$(printf '%s\n' "$warning" | wc -l)" -eq 1 ] || fail "$root: more than one no-shim warning: $warning"
		# Both anchors are printed %q-quoted (X's path has a space in it).
		case "$warning" in *"found anchor: $(printf '%q' "$X/bin/reprobuild");"*) ;; *) fail "$root: the warning does not name the found anchor, %q-quoted: $warning" ;; esac
		case "$warning" in *"required anchor: $(printf '%q' "$P")."*) ;; *) fail "$root: the warning does not name the required anchor $P: $warning" ;; esac
		repair="cd / && env -u REPROBUILD_REPRO $(printf '%q' "$P") hooks ensure --vcs --re-anchor --no-write-report $(printf '%q' "$root")"
		case "$warning" in *"$repair"*) ;; *) fail "$root: the warning does not carry the repair '$repair': $warning" ;; esac
	fi
}

install_hooks "$P"
commit_in "$CLONE" pinned
WT="$SCRATCH/linked worktree"
git -C "$CLONE" worktree add -q "$WT" HEAD
mkdir -p "$WT/build/bin"
cp "$CLONE/build/bin/repro" "$WT/build/bin/repro"
commit_in "$WT" pinned
push_from() { # $1: the checkout to push from
	local root="$1" gitdir="$SCRATCH/push-gitdir.out" err="$SCRATCH/enter.err"
	rm -f "$gitdir" "$RAN"
	: >"$err"
	SEC1015_PUSH=1 PATH="$STUB_ROOT/bin:$PATH" \
		SEC1015_PUSH_GITDIR_OUT="$gitdir" SEC1015_TMP_REPO="$TMP_REPO" \
		SEC1015_ENTRY_ERR="$err" \
		git -C "$root" push -q "$REMOTE" HEAD:refs/heads/pushed ||
		fail "$root: the push failed: $(tail -20 "$err")"
	[ "$(snapshot)" = "$before" ] || fail "$root: hook files changed during the push"
	[ ! -e "$RAN" ] || fail "$root: a planted binary ran during the push: $(cat "$RAN")"
	[ -e "$gitdir" ] || fail "$root: the push-time checks did not run: $(tail -20 "$err")"
	[ "$(cat "$gitdir")" = "$TMP_REPO/.git" ] ||
		fail "$root: inside the push-time checks, git -C <temporary repository> answered '$(cat "$gitdir")'"
}
REMOTE="$SCRATCH/remote.git"
git init -q --bare "$REMOTE"
push_from "$WT"
install_hooks "$X/bin/reprobuild"
commit_in "$CLONE" foreign
echo OK
