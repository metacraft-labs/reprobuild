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
# index. A `git -c <key>=<value> commit` reaches the hook as
# GIT_CONFIG_PARAMETERS, and GIT_CONFIG_COUNT with GIT_CONFIG_KEY_<n> /
# GIT_CONFIG_VALUE_<n> inject configuration the same way: `core.worktree`
# set there moves the top of the tree just as GIT_DIR does. Anything a hook
# starts that asks Git about a directory of its own -- the dev shell's
# checkout guard, the commit-time lint and every test it runs -- must run
# without them. Every user sources this file, so the list cannot drift between
# them:
#
#   scripts/is_reprobuild_checkout.sh   the dev shell's checkout guard
#   scripts/pre_commit_lint.sh          before it enters the dev shell
#   scripts/pre_push_suite_checks.sh    before it enters the dev shell
#
# The names come from Git itself where it can say: `git rev-parse
# --local-env-vars` lists every variable that binds a repository (the list
# `git -C` and submodule recursion clear), so a variable a newer Git adds is
# dropped too. The static list below is the floor, used alone when there is
# no `git` to ask: what git 2.54 answers, plus GIT_INTERNAL_SUPER_PREFIX
# (listed by older Git) and the two discovery variables Git does not list.
# Every GIT_CONFIG_KEY_<n> and GIT_CONFIG_VALUE_<n> is matched by prefix, as
# no list can name them all.
GIT_HOOK_REPOSITORY_ENV=(
	GIT_DIR
	GIT_WORK_TREE
	GIT_IMPLICIT_WORK_TREE
	GIT_INDEX_FILE
	GIT_PREFIX
	GIT_COMMON_DIR
	GIT_OBJECT_DIRECTORY
	GIT_ALTERNATE_OBJECT_DIRECTORIES
	GIT_NAMESPACE
	GIT_CEILING_DIRECTORIES
	GIT_DISCOVERY_ACROSS_FILESYSTEM
	GIT_CONFIG
	GIT_CONFIG_PARAMETERS
	GIT_CONFIG_COUNT
	GIT_GRAFT_FILE
	GIT_NO_REPLACE_OBJECTS
	GIT_REPLACE_REF_BASE
	GIT_SHALLOW_FILE
	GIT_INTERNAL_SUPER_PREFIX
)

# Print the name of every variable scrub_git_hook_env removes, one per line.
git_hook_env_names() {
	local name derived
	printf '%s\n' "${GIT_HOOK_REPOSITORY_ENV[@]}"
	if derived="$(git rev-parse --local-env-vars 2>/dev/null)"; then
		while IFS= read -r name; do
			[[ $name =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && printf '%s\n' "$name"
		done <<<"$derived"
	fi
	# `${!prefix@}`, not `compgen`: a non-interactive bash build has no
	# `compgen`.
	for name in "${!GIT_CONFIG_@}"; do
		[[ $name =~ ^GIT_CONFIG_(KEY|VALUE)_[0-9]+$ ]] && printf '%s\n' "$name"
	done
	return 0
}

scrub_git_hook_env() {
	local name
	while IFS= read -r name; do
		unset "$name"
	done < <(git_hook_env_names)
}
