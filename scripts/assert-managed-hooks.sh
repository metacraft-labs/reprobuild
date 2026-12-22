#!/usr/bin/env bash
# CHECK the Reprobuild-managed git hooks of a checkout against the pinned
# engine. Run by the dev shell's shellHook on every entry (flake.nix):
#
#   assert-managed-hooks.sh <checkout> <required-anchor> [<pin installable>]
#
# <required-anchor> is the pinned engine the hooks must be anchored to,
# `<pin out path>/bin/reprobuild`, which the flake derives from the org pin
# record it locks (nix/reprobuild-pin-anchor.nix). Nothing else decides it.
# <pin installable> is the flake installable that builds that engine; the
# repair advice names it when the engine is not on this host.
#
# This script only reads (SEC-1015). It resolves no `repro` -- not from
# PATH, not from <checkout>/build/bin -- runs none, and writes no file: which
# build a repository's managed hooks run is changed only by an explicit
# `hooks ensure --vcs --re-anchor`, never by entering a shell. It reads each
# managed body's recorded anchor (`REPRO_INSTALLING_BUILD=`) and, when a
# managed stage is missing or displaced, or an anchor is missing, foreign
# (not exactly the required one: scripts/lib/hook_anchor.sh,
# hook_anchor_is_required) or dangling (gone), prints ONE warning naming the
# anchor found, the anchor required and the repair command (preceded by the
# `nix build` that realises the pinned engine when it is absent).
#
# Exit status: 0 when every stage is wired and anchored to the required
# engine, 1 otherwise. The shellHook ignores the status (the shell still
# opens); the warning is what the operator sees.
#
# Tested by tests/test_dev_shell_hook_check_writes_nothing.sh.
root="${1:-$PWD}"
required="${2:-}"
installable="${3:-}"
# shellcheck source=scripts/lib/hook_anchor.sh
. "${REPRO_HOOK_ANCHOR_LIB:-$(dirname -- "${BASH_SOURCE[0]}")/lib/hook_anchor.sh}"
hooks_dir="$(git -C "$root" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)" || hooks_dir=""

problems=()
found=()
if [ -z "$hooks_dir" ]; then
	problems+=("not a git checkout")
fi
if [ -z "$required" ]; then
	problems+=("the dev shell named no pinned engine to check against")
fi
if [ -n "$hooks_dir" ]; then
	for hook in pre-commit pre-push post-commit post-merge post-checkout; do
		dispatcher="$hooks_dir/$hook"
		managed="$hooks_dir/$hook.repro-managed"
		if [ ! -f "$dispatcher" ] || ! grep -q 'reprobuild hook dispatcher' "$dispatcher" 2>/dev/null; then
			problems+=("$hook missing or displaced")
		fi
		if [ ! -f "$managed" ] || ! grep -q '^# managed-by: reprobuild hooks ensure' "$managed" 2>/dev/null; then
			problems+=("$hook has no managed body")
			continue
		fi
		anchor="$(hook_anchor_recorded "$managed")" || anchor=""
		if [ -z "$anchor" ]; then
			problems+=("$hook records no anchor")
			continue
		fi
		seen=0
		for a in "${found[@]}"; do [ "$a" = "$anchor" ] && seen=1; done
		[ "$seen" = 1 ] || found+=("$anchor")
		if [ ! -x "$anchor" ]; then
			problems+=("$hook anchor is gone")
		elif [ -n "$required" ] && ! hook_anchor_is_required "$anchor" "$required"; then
			problems+=("$hook anchor is not the pinned engine")
		fi
	done
fi

if [ "${#problems[@]}" -eq 0 ]; then
	exit 0
fi
# Both anchors are printed %q-quoted: a recorded anchor is whatever the hook
# file says, and must not put control characters on the terminal or shell
# syntax beside the repair command.
found_text="<none>"
if [ "${#found[@]}" -gt 0 ]; then
	found_text="$(printf '%q ' "${found[@]}")"
	found_text="${found_text% }"
fi
required_text="<unknown>"
[ -z "$required" ] || required_text="$(printf '%q' "$required")"
printf 'warning: the managed hooks of %q do not run the pinned engine (%s); found anchor: %s; required anchor: %s; nothing was changed. Repair: %s\n' \
	"$root" "$(IFS=';'; printf '%s' "${problems[*]}")" "$found_text" "$required_text" \
	"$(hook_anchor_repair "$root" "$required" "$installable")" >&2
exit 1
