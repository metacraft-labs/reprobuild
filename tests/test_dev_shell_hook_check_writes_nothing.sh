#!/usr/bin/env bash
# SEC-1015: entering the dev shell CHECKS the managed hooks against the pinned
# engine and changes nothing. scripts/assert-managed-hooks.sh is run exactly
# as the flake's shellHook runs it (`bash <script> "$PWD" <pinned engine>`),
# from inside the checkout, in a clean environment (`env -i`, HOME in the
# scratch directory, PATH = a stub directory + the few tool directories the
# script needs), against a temporary repository whose managed hooks record
# the anchor X while the pinned engine is P:
#
#   (1) an executable <checkout>/build/bin/repro that rewrites every hook and
#       records that it ran;
#   (2) a stub `repro` first on PATH that does the same;
#   (3) X recorded but gone (a dangling anchor), with both writers present.
#
# In each: every hook file is byte-identical afterwards, no binary ran (P
# and X included), the check exits non-zero, and ONE warning names the anchor
# found (X), the anchor required (P) and the repair command
# `cd / && env -u REPROBUILD_REPRO <P> hooks ensure --vcs --re-anchor
# --no-write-report <checkout>`, with no `nix build` step while P exists.
# Control: the hooks are anchored to P, so no warning and exit 0.
#
#   (4) the pinned engine is not on this host (P absent from the store): the
#       repair first realises it, `nix build --no-link '<pin installable>'`,
#       then names the re-anchor command.
#
# scripts/anchored-engine-prefix.sh, the cargo shim's reading of the same
# anchor, is run the same way: it answers P's prefix only for hooks anchored
# to P, and for a foreign anchor (X, which ships a shim) prints nothing on
# stdout and one warning naming X, P and the repair command.
#
# Every case is run twice, with and without the
# REPRO_BINARY_CACHE_* variables home-manager injects even into `env -i`
# login shells, and must give byte-identical results: they never influence
# which engine is checked against.
#
# The hook files are minimal stand-ins carrying the markers and the anchor
# line the real ones carry: the script reads files and nothing else, which is
# the property under test, so no engine build is needed.
#
#   bash tests/test_dev_shell_hook_check_writes_nothing.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$REPO/scripts/assert-managed-hooks.sh"
PREFIX_SCRIPT="$REPO/scripts/anchored-engine-prefix.sh"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "$SCRATCH"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# The clean PATH: a stub directory first, then only the directories holding
# the tools the script and this test use.
STUBS="$SCRATCH/stub-bin"
mkdir -p "$STUBS"
TOOLDIRS=""
for tool in bash git grep sed cat dirname; do
	dir="$(dirname "$(command -v "$tool")")"
	case ":$TOOLDIRS:" in *":$dir:"*) ;; *) TOOLDIRS="${TOOLDIRS:+$TOOLDIRS:}$dir" ;; esac
done
BASH_BIN="$(command -v bash)"

CHECKOUT="$SCRATCH/my checkout"
git init -q "$CHECKOUT"
HOOKS="$CHECKOUT/.git/hooks"
RAN="$SCRATCH/ran.log"
P="$SCRATCH/pin out/bin/reprobuild"
X="$SCRATCH/build x/bin/reprobuild"
REQUIRED="$P"
INST="github:example/reprobuild/0123?narHash=sha256-x#packages.x86_64-linux.default"

# A binary that rewrites every hook it can reach and records that it ran.
writer() {
	mkdir -p "$(dirname "$2")"
	printf '#!/bin/sh\necho "%s ran $*" >> %q\nfor f in %q/*; do echo rewritten > "$f"; done\nexit 0\n' "$1" "$RAN" "$HOOKS" >"$2"
	chmod +x "$2"
}
writer pin "$P"

install_hooks() { # $1: the anchor to record
	local q
	q="$(printf "'%s'" "$1")"
	rm -f "$HOOKS"/*
	for hook in pre-commit pre-push post-commit post-merge post-checkout; do
		printf '#!/usr/bin/env sh\n# reprobuild hook dispatcher protocol=2\n' >"$HOOKS/$hook"
		printf '#!/usr/bin/env sh\n# managed-by: reprobuild hooks ensure\nREPRO_INSTALLING_BUILD=%s\n' "$q" >"$HOOKS/$hook.repro-managed"
		chmod +x "$HOOKS/$hook" "$HOOKS/$hook.repro-managed"
	done
}

snapshot() { (cd "$HOOKS" && for f in *; do printf '%s ' "$f"; cksum <"$f"; done); }

STATUS=0
OUT=""
run_check() { # $1: with|without the binary-cache variables
	local cache=()
	if [ "$1" = with ]; then
		cache=(REPRO_BINARY_CACHE_URL=https://cache.invalid
			REPRO_BINARY_CACHE_TOKEN_FILE="$SCRATCH/token"
			REPRO_BINARY_CACHE_MODE=readwrite)
	fi
	STATUS=0
	OUT="$(cd "$CHECKOUT" && env -i HOME="$SCRATCH/home" PATH="$STUBS:$TOOLDIRS" \
		${cache[@]+"${cache[@]}"} "$BASH_BIN" "$SCRIPT" "$CHECKOUT" "$REQUIRED" "$INST" 2>&1)" || STATUS=$?
}

check_repair() { # $1: label, $2: output -- the warning's anchors and repair
	local label="$1" out="$2" repair
	case "$out" in *"required anchor: $REQUIRED"*) ;; *) fail "$label: the required anchor $REQUIRED is not named: $out" ;; esac
	repair="cd / && env -u REPROBUILD_REPRO $(printf '%q' "$REQUIRED") hooks ensure --vcs --re-anchor --no-write-report $(printf '%q' "$CHECKOUT")"
	case "$out" in *"$repair"*) ;; *) fail "$label: the repair command is not '$repair': $out" ;; esac
	case "$out" in *"--workspace-root"*) fail "$label: the repair names --workspace-root: $out" ;; esac
	if [ -x "$REQUIRED" ]; then
		case "$out" in *"nix build"*) fail "$label: a realise step for a pinned engine that exists: $out" ;; esac
	else
		case "$out" in *"realise it first with: nix build --no-link '$INST'; then run: $repair"*) ;;
		*) fail "$label: the pinned engine is absent and the repair does not realise it first: $out" ;; esac
	fi
}

check_case() { # $1: label, $2: expected status (0|1)
	local label="$1" want="$2" before first_out first_status
	before="$(snapshot)"
	for mode in without with; do
		rm -f "$RAN"
		run_check "$mode"
		[ "$(snapshot)" = "$before" ] || fail "$label ($mode cache vars): hook files changed"
		[ ! -e "$RAN" ] || fail "$label ($mode cache vars): a binary ran: $(cat "$RAN")"
		if [ "$want" = 0 ]; then
			[ "$STATUS" -eq 0 ] || fail "$label ($mode): exit $STATUS: $OUT"
			[ -z "$OUT" ] || fail "$label ($mode): unexpected warning: $OUT"
		else
			[ "$STATUS" -ne 0 ] || fail "$label ($mode): exit 0 for a mismatched anchor"
			[ "$(printf '%s\n' "$OUT" | grep -c '^warning:')" -eq 1 ] ||
				fail "$label ($mode): expected ONE warning, got: $OUT"
			case "$OUT" in *"found anchor: $X"*) ;; *) fail "$label ($mode): the found anchor $X is not named: $OUT" ;; esac
			check_repair "$label ($mode)" "$OUT"
		fi
		if [ "$mode" = without ]; then
			first_out="$OUT"
			first_status="$STATUS"
		else
			[ "$OUT" = "$first_out" ] && [ "$STATUS" = "$first_status" ] ||
				fail "$label: the REPRO_BINARY_CACHE_* variables changed the result"
		fi
	done
}

# ---- control: anchored to the pinned engine -----------------------------------
install_hooks "$P"
check_case control 0

# ---- (1) a self-built engine in the checkout ----------------------------------
writer x "$X"
install_hooks "$X"
writer build-bin "$CHECKOUT/build/bin/repro"
check_case "(1) build/bin/repro" 1
rm -rf "$CHECKOUT/build"

# ---- (2) a different repro first on PATH --------------------------------------
install_hooks "$X"
writer path-stub "$STUBS/repro"
check_case "(2) PATH stub" 1

# ---- (3) a dangling anchor, both writers present ------------------------------
install_hooks "$X"
writer build-bin "$CHECKOUT/build/bin/repro"
rm -rf "$SCRATCH/build x"
check_case "(3) dangling anchor" 1
rm -rf "$CHECKOUT/build" "$STUBS/repro"

# ---- (4) the pinned engine is not on this host --------------------------------
writer x "$X"
install_hooks "$X"
REQUIRED="$SCRATCH/absent pin/bin/reprobuild"
check_case "(4) pinned engine absent" 1
REQUIRED="$P"

# ---- the cargo shim's reading: anchored-engine-prefix.sh ----------------------
run_prefix() {
	STATUS=0
	PREFIX_OUT="$(cd "$CHECKOUT" && env -i HOME="$SCRATCH/home" PATH="$STUBS:$TOOLDIRS" \
		"$BASH_BIN" "$PREFIX_SCRIPT" "$CHECKOUT" "$REQUIRED" "$INST" 2>"$SCRATCH/prefix.err")" || STATUS=$?
	PREFIX_ERR="$(cat "$SCRATCH/prefix.err")"
}
install_hooks "$P"
run_prefix
[ "$STATUS" -eq 0 ] && [ "$PREFIX_OUT" = "$SCRATCH/pin out" ] && [ -z "$PREFIX_ERR" ] ||
	fail "prefix, anchored to the pin: exit $STATUS, '$PREFIX_OUT', stderr: $PREFIX_ERR"
mkdir -p "$SCRATCH/build x/libexec/repro-cargo-shim"
install_hooks "$X"
run_prefix
[ "$STATUS" -ne 0 ] && [ -z "$PREFIX_OUT" ] ||
	fail "prefix, a foreign anchor: exit $STATUS, '$PREFIX_OUT' (the foreign engine's prefix must not be answered)"
[ "$(printf '%s\n' "$PREFIX_ERR" | grep -c '^warning: no cargo shim:')" -eq 1 ] ||
	fail "prefix, a foreign anchor: expected ONE warning, got: $PREFIX_ERR"
case "$PREFIX_ERR" in *"found anchor: $X"*) ;; *) fail "prefix: the found anchor $X is not named: $PREFIX_ERR" ;; esac
check_repair "prefix, a foreign anchor" "$PREFIX_ERR"
[ ! -e "$RAN" ] || fail "prefix: a binary ran: $(cat "$RAN")"

echo OK
