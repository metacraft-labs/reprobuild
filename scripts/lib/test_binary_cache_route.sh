# shellcheck shell=bash
# The binary-cache route the test suite's processes run with.
#
#   . scripts/lib/test_binary_cache_route.sh
#   repro_test_own_binary_cache_route   # changes this shell's environment
#
# Rule: CONTRIBUTING.md, "Test fixtures: the binary-cache route is the
# test's own". A test that runs a built `repro` chooses the
# cache route itself and never inherits the caller's. A developer's, release
# or CI shell is often a cache publisher: the cache URL, an operator keypair
# the fleet trusts and, for an apply, REPRO_APPLY_PUBLISH. A test's `repro`
# that inherits them can publish what it realized into a scratch store to the
# shared cache, signed with that key.
#
# The function removes every caller cache variable (the REPRO_BINARY_CACHE_*
# family, REPRO_CACHES_CONFIG, REPRO_APPLY_PUBLISH) and exports
# REPRO_CACHE_DISABLE=1. The switch is needed as well as the removal: a
# caches.conf the client finds by location (the system file, the user file
# under XDG_CONFIG_HOME or the home directory) is read with no variable naming
# it, and the `repro build` publisher aims at http://localhost:7878 when no
# variable names a cache.
#
# It also exports REPRO_TEST_CACHE_ROUTE_CHOSEN=1. A test binary importing
# repro_test_support applies the same rule at start-up
# (libs/repro_test_support/src/repro_test_support/binary_cache_route.nim)
# unless that marker says an enclosing test or this runner already chose the
# route, and so does this function: a shell test, or a suite run, started by
# a test that runs a cache of its own keeps that test's route instead of
# losing it. A test that runs a cache of its own opts out for itself.
#
# The names are matched case-insensitively: on Windows (Git Bash) environment
# names are, and a caller may spell one in lower case.
#
# The exported names come from `export -p`, not `compgen -e`: the dev shell's
# bash is nixpkgs' non-interactive build, which has no programmable-completion
# builtins, so `compgen` is "command not found" there and the removal would
# silently do nothing under scripts/run_tests.sh.
repro_test_own_binary_cache_route() {
  local name
  [[ -z "${REPRO_TEST_CACHE_ROUTE_CHOSEN:-}" ]] || return 0
  while IFS= read -r name; do
    unset "${name}"
  done < <(export -p |
    sed -nE 's/^(declare -x|export) ([A-Za-z_][A-Za-z0-9_]*).*/\2/p' |
    grep -iE '^(REPRO_BINARY_CACHE_.*|REPRO_CACHES_CONFIG|REPRO_APPLY_PUBLISH)$' ||
    true)
  export REPRO_CACHE_DISABLE=1 REPRO_TEST_CACHE_ROUTE_CHOSEN=1
}
