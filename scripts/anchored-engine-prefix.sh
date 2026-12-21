#!/usr/bin/env bash
# Print the prefix (store path) of the engine the managed git hooks of the
# checkout at $1 (default: $PWD) are anchored to: the directory above the
# `bin/reprobuild` its managed pre-push body records as
# `REPRO_INSTALLING_BUILD=`. Exit 1, printing nothing, when no anchor is
# recorded or the anchored engine is gone.
#
# It reads the hook file and nothing else (SEC-1015): no `repro` is resolved
# from PATH or run. The same reading as `repro hooks anchor`, for a shell
# hook that has no engine it may run yet (flake.nix, the cargo shim).
root="${1:-$PWD}"
hooks_dir="$(git -C "$root" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)" || exit 1
line="$(grep -m1 '^REPRO_INSTALLING_BUILD=' "$hooks_dir/pre-push.repro-managed" 2>/dev/null)" || exit 1
anchor="${line#REPRO_INSTALLING_BUILD=}"
case "$anchor" in
\'*\') anchor="${anchor#\'}"; anchor="${anchor%\'}"; anchor="${anchor//\'\"\'\"\'/\'}" ;;
esac
[ -n "$anchor" ] && [ -x "$anchor" ] || exit 1
printf '%s\n' "$(dirname -- "$(dirname -- "$anchor")")"
