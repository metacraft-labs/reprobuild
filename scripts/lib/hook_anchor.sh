# shellcheck shell=bash
#
# scripts/lib/hook_anchor.sh -- reading the engine a managed git hook is
# anchored to, and the one repair advice printed when it is not the pinned
# engine (SEC-1015). Sourced by both readers of the anchor, so they cannot
# disagree about either:
#
#   scripts/assert-managed-hooks.sh     the dev shell's hook check
#   scripts/anchored-engine-prefix.sh   the dev shell's cargo shim
#
# The flake runs store copies of those scripts, which have no sibling lib/,
# so it names this file in REPRO_HOOK_ANCHOR_LIB.

# Print the anchor a managed hook body records (`REPRO_INSTALLING_BUILD=`),
# unquoted. Status 1, printing nothing, when the file records none.
hook_anchor_recorded() { # $1: <hooks dir>/<hook>.repro-managed
	local line anchor
	line="$(grep -m1 '^REPRO_INSTALLING_BUILD=' "$1" 2>/dev/null)" || return 1
	anchor="${line#REPRO_INSTALLING_BUILD=}"
	# The body writes the value POSIX-quoted when it needs quoting.
	case "$anchor" in
	\'*\') anchor="${anchor#\'}"; anchor="${anchor%\'}"; anchor="${anchor//\'\"\'\"\'/\'}" ;;
	esac
	[ -n "$anchor" ] || return 1
	printf '%s\n' "$anchor"
}

# True only when the recorded anchor $1 IS the required anchor $2: exact
# string equality, never a prefix or pattern match, and only between paths
# already in normal form -- absolute, with no `.`, `..` or empty component
# and no trailing slash. Neither side is normalised first: an anchor that
# merely resolves to the pinned engine (`<pin>/../<pin>/bin/reprobuild`) is
# not the anchor `hooks ensure` records for it, and one that only shares its
# spelling as a prefix (`<pin>-evil/bin/reprobuild`,
# `<pin>/bin/reprobuild-evil`) is another engine.
hook_anchor_is_required() { # $1: recorded anchor, $2: required anchor
	local path
	for path in "$1" "$2"; do
		case "$path" in
		/*) ;;
		*) return 1 ;;
		esac
		case "$path/" in
		*//* | */./* | */../*) return 1 ;;
		esac
	done
	[ "$1" = "$2" ]
}

# Print the repair advice: the re-anchor command, run with the pinned engine.
# When that engine is not on this host (never built or substituted here), the
# command alone would name a binary that does not exist, so the advice
# realises it first, from the installable the pin names.
hook_anchor_repair() { # $1: checkout, $2: required anchor, $3: pin installable
	local root="$1" required="$2" installable="${3:-}" command
	command="$(printf 'cd / && env -u REPROBUILD_REPRO %q hooks ensure --vcs --re-anchor --no-write-report %q' \
		"${required:-<pinned engine>}" "$root")"
	if [ -z "$required" ] || [ -x "$required" ]; then
		printf '%s' "$command"
	elif [ -n "$installable" ]; then
		printf "the pinned engine is not on this host; realise it first with: nix build --no-link '%s'; then run: %s" \
			"${installable//\'/\'\\\'\'}" "$command"
	else
		printf 'the pinned engine is not on this host and the dev shell named no installable for it; realise the pinned reprobuild package first, then run: %s' \
			"$command"
	fi
}
