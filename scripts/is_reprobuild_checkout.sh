#!/usr/bin/env bash
# Limit repository-specific dev-shell hook installation to this project.
#
# Probed with the repository bindings Git exports to a running hook removed
# (SEC-1015; scripts/lib/git_hook_env.sh). Inside a hook in a linked worktree
# Git exports GIT_DIR, and with GIT_DIR set `git rev-parse --show-toplevel`
# answers the CURRENT directory, so the check below passed in
# <worktree>/scripts: a dev shell entered from there by the commit-time lint
# (scripts/pre_commit_lint.sh) ran the repository's hook installation
# mid-commit. The probe asks about the directory it is in, never about the
# repository a caller's environment names.
#
# The flake runs a store copy of this file, which has no sibling lib/, so it
# names the helper in REPRO_GIT_HOOK_ENV_LIB.
set -eu
# shellcheck source=scripts/lib/git_hook_env.sh
. "${REPRO_GIT_HOOK_ENV_LIB:-$(dirname -- "${BASH_SOURCE[0]}")/lib/git_hook_env.sh}"
scrub_git_hook_env

root="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 1
[ "$(pwd -P)" = "$(cd "$root" && pwd -P)" ] || exit 1
git ls-files --error-unmatch -- \
  flake.nix repro.nim scripts/pre_commit_hook_handoff.sh \
  >/dev/null 2>&1
