#!/usr/bin/env bash
# CHECK the Reprobuild-managed git hooks of a checkout against the pinned
# engine. Run by the dev shell's shellHook on every entry (flake.nix):
#
#   assert-managed-hooks.sh <checkout> <required-anchor>
#
# <required-anchor> is the pinned engine the hooks must be anchored to,
# `<pin out path>/bin/reprobuild`, which the flake derives from the org pin
# record it locks. Nothing else decides it.
#
# It only reads (SEC-1015). It resolves no `repro` -- not from PATH, not from
# <checkout>/build/bin -- runs none, and writes nothing: which build a
# repository's hooks run is changed only by an explicit
# `hooks ensure --vcs --re-anchor`, never by entering a shell. It reads each
# managed body's recorded anchor (`REPRO_INSTALLING_BUILD=`) and, when a
# managed stage is missing or displaced, or an anchor is missing, foreign
# (not the required one) or dangling (gone), prints ONE warning naming the
# anchor found, the anchor required and the repair command.
#
# Exit status: 0 when every stage is wired and anchored to the required
# engine, 1 otherwise. The shellHook ignores the status (the shell still
# opens); the warning is what the operator sees.
#
# Tested by tests/test_dev_shell_hook_check_writes_nothing.sh.
root="${1:-$PWD}"
required="${2:-}"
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
		line="$(grep -m1 '^REPRO_INSTALLING_BUILD=' "$managed" 2>/dev/null)" || line=""
		anchor="${line#REPRO_INSTALLING_BUILD=}"
		# The body writes the value POSIX-quoted when it needs quoting.
		case "$anchor" in
		\'*\') anchor="${anchor#\'}"; anchor="${anchor%\'}"; anchor="${anchor//\'\"\'\"\'/\'}" ;;
		esac
		if [ -z "$anchor" ]; then
			problems+=("$hook records no anchor")
			continue
		fi
		seen=0
		for a in "${found[@]}"; do [ "$a" = "$anchor" ] && seen=1; done
		[ "$seen" = 1 ] || found+=("$anchor")
		if [ ! -x "$anchor" ]; then
			problems+=("$hook anchor is gone")
		elif [ -n "$required" ] && [ "$anchor" != "$required" ]; then
			problems+=("$hook anchor is not the pinned engine")
		fi
	done
fi

if [ "${#problems[@]}" -eq 0 ]; then
	exit 0
fi
found_text="${found[*]:-<none>}"
pin_bin="${required:-<pinned engine>}"
printf 'warning: the managed hooks of %q do not run the pinned engine (%s); found anchor: %s; required anchor: %s; nothing was changed. Repair: cd / && env -u REPROBUILD_REPRO %q hooks ensure --vcs --re-anchor --no-write-report %q\n' \
	"$root" "$(IFS=';'; printf '%s' "${problems[*]}")" "$found_text" "${required:-<unknown>}" "$pin_bin" "$root" >&2
exit 1
