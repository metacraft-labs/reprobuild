#!/usr/bin/env bash
# Prints the entries .github/sibling-repos holds for the named siblings, on one
# line: what a job that needs only some of them hands to setup-dev-env as
# `siblings:`. The revisions stay in that one file. A name it does not list,
# or lists twice, is an error, never a silently shorter selection.
#
# Usage: scripts/select_siblings.sh <name>...
set -euo pipefail

list="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/.github/sibling-repos"
[ "$#" -gt 0 ] || {
	echo "select_siblings: name at least one sibling" >&2
	exit 2
}

entries=()
for name in "$@"; do
	found=()
	while IFS= read -r line; do
		line="${line%$'\r'}"
		if [ "${line%%=*}" = "$name" ]; then found+=("$line"); fi
	done <"$list"
	if [ "${#found[@]}" -ne 1 ]; then
		echo "select_siblings: $list lists '$name' ${#found[@]} times, not once" >&2
		exit 1
	fi
	entries+=("${found[0]}")
done
echo "${entries[*]}"
