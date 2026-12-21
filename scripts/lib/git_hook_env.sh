# shellcheck shell=bash
#
# scripts/lib/git_hook_env.sh -- the repository bindings Git exports to a hook,
# and the one function that removes them (SEC-1015).
#
# Git runs a hook with GIT_INDEX_FILE and GIT_PREFIX set, and in a linked
# worktree with GIT_DIR too (measured with git 2.54). Under GIT_DIR,
# `git rev-parse --show-toplevel` answers the current directory and
# `git -C <other repo>` still answers about the hooking repository; under
# GIT_INDEX_FILE a `git` in another repository reads and writes this one's
# index. Anything a hook starts that asks Git about a directory of its own --
# the dev shell's checkout guard, the commit-time lint and every test it runs
# -- must run without them. Both users source this file, so the list cannot
# drift between them:
#
#   scripts/is_reprobuild_checkout.sh   the dev shell's checkout guard
#   scripts/pre_commit_lint.sh          before it enters the dev shell
GIT_HOOK_REPOSITORY_ENV=(
	GIT_DIR
	GIT_WORK_TREE
	GIT_INDEX_FILE
	GIT_PREFIX
	GIT_COMMON_DIR
	GIT_OBJECT_DIRECTORY
	GIT_ALTERNATE_OBJECT_DIRECTORIES
	GIT_NAMESPACE
	GIT_CEILING_DIRECTORIES
	GIT_DISCOVERY_ACROSS_FILESYSTEM
)

scrub_git_hook_env() {
	unset "${GIT_HOOK_REPOSITORY_ENV[@]}"
}
