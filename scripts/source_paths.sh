#!/usr/bin/env bash

# Prints the directory that holds <marker>: the variable's, else the sibling's.
# Nix is never asked: evaluating this checkout's own flake copies the whole tree
# into the Nix store each time it has changed. The dev shell exports every
# variable resolved here.
resolve_repo_source_path() {
  local env_name="$1"
  local marker="$2"
  local sibling="$3"
  local value="${!env_name:-}"

  if [ -n "${value}" ] && [ -f "${value}/${marker}" ]; then
    printf '%s\n' "${value}"
    return 0
  fi
  if [ -n "${sibling}" ] && [ -f "${sibling}/${marker}" ]; then
    printf '%s\n' "${sibling}"
    return 0
  fi
  return 1
}

# clispec: the `cli:` language and typed CLI model repro_project_dsl builds on,
# so every DSL compile needs it.
resolve_cli_spec_src() {
  if resolve_repo_source_path "CLI_SPEC_SRC" "clispec.nim" "../nim-cli-spec/src"; then
    return 0
  fi
  echo "missing nim-cli-spec source; build inside the dev shell (nix develop, or scripts/dev-shell.sh), which exports CLI_SPEC_SRC, or set CLI_SPEC_SRC, or provide ../nim-cli-spec/src" >&2
  return 2
}

# entrypoints: the declarative description of a program's entry points.
resolve_entrypoints_src() {
  if resolve_repo_source_path "ENTRYPOINTS_SRC" "entrypoints.nim" "../nim-entrypoints/src"; then
    return 0
  fi
  echo "missing nim-entrypoints source; build inside the dev shell (nix develop, or scripts/dev-shell.sh), which exports ENTRYPOINTS_SRC, or set ENTRYPOINTS_SRC, or provide ../nim-entrypoints/src" >&2
  return 2
}

# exec_protocols: the Executable Protocol Note's library, which later
# entrypoints and clispec revisions import.
resolve_exec_protocols_src() {
  if resolve_repo_source_path "EXEC_PROTOCOLS_SRC" "exec_protocols.nim" "../nim-exec-protocols/src"; then
    return 0
  fi
  echo "missing nim-exec-protocols source; build inside the dev shell (nix develop, or scripts/dev-shell.sh), which exports EXEC_PROTOCOLS_SRC, or set EXEC_PROTOCOLS_SRC, or provide ../nim-exec-protocols/src" >&2
  return 2
}

# confutils (the metacraft-labs fork), rooted at its checkout: repro's own
# command line is instantiated through ``confutils/clispec_config``.
resolve_confutils_src() {
  if resolve_repo_source_path "CONFUTILS_SRC" "confutils.nim" "../nim-confutils"; then
    return 0
  fi
  echo "missing nim-confutils source; build inside the dev shell (nix develop, or scripts/dev-shell.sh), which exports CONFUTILS_SRC, or set CONFUTILS_SRC, or provide ../nim-confutils" >&2
  return 2
}

# The marker for nim-bearssl is the module the build actually needs, not the
# package's root file.
#
# `bearssl.nim` sits at the root of EVERY revision of the package, including
# ones predating the `bearssl/abi/` module tree that `repro_deploy_agent`
# imports. A probe testing only for the root file therefore accepts a checkout
# that cannot satisfy the import, and the build dies several layers later on
# `cannot open file: bearssl/abi/consttypes` — a message naming the module
# rather than the wrong checkout that lacks it. Probing for the module itself
# makes the check reject exactly what the compiler would reject.
bearssl_layout_marker="bearssl/abi/consttypes.nim"

resolve_bearssl_src() {
  # An explicitly supplied BEARSSL_SRC that does not carry the module tree is
  # an ERROR, not a reason to go looking elsewhere. Quietly substituting a
  # different checkout for the one the caller named is how the wrong bearssl
  # came to be used in the first place, and it would hide a stale pin in
  # whatever set the variable.
  if [ -n "${BEARSSL_SRC:-}" ] && [ ! -f "${BEARSSL_SRC}/${bearssl_layout_marker}" ]; then
    echo "BEARSSL_SRC=${BEARSSL_SRC} has no ${bearssl_layout_marker};" >&2
    echo "  that checkout predates the bearssl/abi/ module tree reprobuild needs." >&2
    echo "  Enter the dev shell (nix develop, or scripts/dev-shell.sh), which sets" >&2
    echo "  BEARSSL_SRC to the pinned nim-bearssl, or point it at a checkout" >&2
    echo "  carrying that file." >&2
    return 2
  fi
  # `libs/` first, then the env value / sibling chain. The dev shell exports the
  # flake's pinned input as the value, so it is authoritative — unlike a scan of
  # /nix/store, which returns whichever nim-bearssl some other derivation
  # happens to have left behind.
  if [ -f "libs/nim-bearssl/${bearssl_layout_marker}" ]; then
    printf '%s\n' "libs/nim-bearssl"
    return 0
  fi
  if resolve_repo_source_path "BEARSSL_SRC" "${bearssl_layout_marker}" "../nim-bearssl"; then
    return 0
  fi
  echo "missing nim-bearssl source carrying ${bearssl_layout_marker}." >&2
  echo "  Build inside the dev shell (nix develop, or scripts/dev-shell.sh), which" >&2
  echo "  exports BEARSSL_SRC from the flake's pinned input; or set BEARSSL_SRC to a" >&2
  echo "  checkout of it; or place one at ../nim-bearssl." >&2
  return 2
}
