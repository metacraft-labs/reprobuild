#!/usr/bin/env bash
# Print the prefix (store path) of the engine whose cargo shim the dev shell
# may put on PATH for the checkout at $1:
#
#   anchored-engine-prefix.sh <checkout> <required-anchor> [<pin installable>]
#
# That is the directory above the `bin/reprobuild` its managed pre-push body
# records as `REPRO_INSTALLING_BUILD=`, and only when that recorded anchor is
# EXACTLY <required-anchor>, the pinned engine the flake derives from the org
# pin (nix/reprobuild-pin-anchor.nix). A hook anchored to any other engine
# gets no shim: its libexec is not the pinned engine's, whoever built it.
# Otherwise it prints nothing on stdout, exits 1 and says why on stderr: no
# anchor recorded, or (with the anchor found, the anchor required and the
# repair command, as scripts/assert-managed-hooks.sh words it) an anchor that
# is foreign or gone.
#
# It reads the hook file and nothing else (SEC-1015): no `repro` is resolved
# from PATH or run, and nothing is written. The same reading as
# `repro hooks anchor`, for a shell hook that has no engine it may run yet.
#
# Tested by tests/test_dev_shell_entry_from_scripts_writes_no_hook.sh.
root="${1:-$PWD}"
required="${2:-}"
installable="${3:-}"
# shellcheck source=scripts/lib/hook_anchor.sh
. "${REPRO_HOOK_ANCHOR_LIB:-$(dirname -- "${BASH_SOURCE[0]}")/lib/hook_anchor.sh}"
no_shim() {
	printf 'warning: no cargo shim: %s; nothing was put on PATH and nothing was changed. Set REPRO_CARGO_SHIM_DIR to use a shim explicitly.\n' "$1" >&2
	exit 1
}
hooks_dir="$(git -C "$root" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)" ||
	no_shim "$(printf '%q is not a git checkout' "$root")"
# The dev shell may be entered below the top level (the commit-time lint
# enters it from scripts/); the repair names the checkout itself.
root="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || :
root="${root:-${1:-$PWD}}"
anchor="$(hook_anchor_recorded "$hooks_dir/pre-push.repro-managed")" ||
	no_shim "$(printf 'no managed hook of %q records an anchor' "$root")"
# The equality gate: the shim is the pinned engine's or none. Exact equality
# of two paths in normal form (hook_anchor_is_required), never a prefix match.
reason=""
if [ -z "$required" ]; then
	reason="the dev shell named no pinned engine to check against"
elif ! hook_anchor_is_required "$anchor" "$required"; then
	reason="anchored to a foreign engine"
fi
if [ ! -x "$anchor" ]; then
	reason="${reason:+$reason; }the anchored engine is gone"
fi
if [ -n "$reason" ]; then
	# %q, as scripts/assert-managed-hooks.sh prints them: the recorded anchor
	# is whatever the hook file says.
	required_text="<unknown>"
	[ -z "$required" ] || required_text="$(printf '%q' "$required")"
	no_shim "$(printf 'the managed hooks of %q are not anchored to the pinned engine (%s); found anchor: %q; required anchor: %s. Repair: %s' \
		"$root" "$reason" "$anchor" "$required_text" \
		"$(hook_anchor_repair "$root" "$required" "$installable")")"
fi
printf '%s\n' "$(dirname -- "$(dirname -- "$anchor")")"
