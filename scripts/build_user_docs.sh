#!/usr/bin/env bash
#
# Build and check the user documentation site (docs/users/).
#
#   scripts/build_user_docs.sh fetch   # check out the site's framework repos
#   scripts/build_user_docs.sh build   # check and build docs/users/public/
#
# The site is an isonim-docs consumer (see docs/users/README.md). Its framework
# and the framework's dependencies are separate repositories, checked out next
# to this one, in the directory REPRO_DOCS_SIBLING_ROOT (default: the parent of
# this checkout, as in a reprobuild workspace).
#
# WHICH REVISIONS. `fetch` checks out isonim-docs at the revision named by
# REPRO_DOCS_ISONIM_DOCS_REF (default: the revision `fetch` names below), then
# every other repository at the revision isonim-docs' own committed repro.lock
# names. The framework's lock is therefore the one source of those revisions:
# nothing here pins them a second time. An existing checkout is moved to the
# locked revision, never re-cloned, and a checkout with local changes is
# refused. The default must be an isonim-docs whose lock pins an isonim that
# has isonim/testing/legacy_api_gate, the scanner the retired-API gate calls.
#
# `build` runs in an environment that provides a Nim 2.2 compiler, just and
# Python 3; CI enters isonim's development shell for that. It runs the site's
# `just check` (docs/users/Justfile: the retired-API gate, the reference gate, a
# compile check of the server-side render entry and the command-equivalents
# check), then the generated-pages check and the static build, in that order,
# and stops at the first failure. The checks are named once, in the site's
# Justfile, so the recipe a developer runs is the one the deploy runs.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
sibling_root="${REPRO_DOCS_SIBLING_ROOT:-$(dirname "${repo_root}")}"
site="${repo_root}/docs/users"
remote_base="${REPRO_DOCS_REMOTE_BASE:-https://github.com/metacraft-labs}"

die() {
  echo "build_user_docs.sh: $*" >&2
  exit 1
}

# Check out <name> at <revision> in the sibling root. A missing checkout is
# cloned shallow; an existing one must be clean and is fetched and detached.
checkout_at() {
  local name=$1 revision=$2
  local dir="${sibling_root}/${name}"
  if [[ ! -d "${dir}/.git" ]]; then
    git init -q "${dir}"
    git -C "${dir}" remote add origin "${remote_base}/${name}.git"
  elif [[ -n "$(git -C "${dir}" status --porcelain)" ]]; then
    die "${dir} has local changes; commit or remove them, or point REPRO_DOCS_SIBLING_ROOT elsewhere"
  fi
  git -C "${dir}" fetch -q --depth 1 origin "${revision}"
  git -C "${dir}" checkout -q --detach FETCH_HEAD
  echo "  ${name} -> $(git -C "${dir}" rev-parse --short=12 HEAD)"
}

fetch() {
  mkdir -p "${sibling_root}"
  echo "build_user_docs.sh: framework checkouts in ${sibling_root}"
  local framework_ref="${REPRO_DOCS_ISONIM_DOCS_REF:-bbcc5b47b8d3b9df2613d87f4d264bdbb4f5bba6}"
  checkout_at isonim-docs "${framework_ref}"
  local lock="${sibling_root}/isonim-docs/repro.lock"
  [[ -f "${lock}" ]] || die "${lock} is missing; isonim-docs records its dependencies there"
  # The lock's dependency table: one `name revision` pair per repository,
  # skipping the framework's own entry.
  local pairs
  pairs="$(python3 - "${lock}" <<'EOF'
import sys, tomllib
with open(sys.argv[1], "rb") as handle:
    lock = tomllib.load(handle)
for dep in lock["lock"]["deps"]:
    if dep.get("self") != "true":
        print(dep["name"], dep["revision"])
EOF
)"
  [[ -n "${pairs}" ]] || die "${lock} names no dependencies"
  while read -r name revision; do
    checkout_at "${name}" "${revision}"
  done <<< "${pairs}"
}

build() {
  command -v nim >/dev/null 2>&1 || die "nim is not on PATH; run this inside isonim's development shell"
  command -v just >/dev/null 2>&1 || die "just is not on PATH; run this inside isonim's development shell"
  export REPRO_DOCS_SIBLING_ROOT="${sibling_root}"
  # Every check that needs no browser, as the site's Justfile names them; the
  # recipes run in docs/users/ and pass --skipParentCfg, which keeps the
  # reprobuild engine's own config.nims, at the repository root, out of the
  # site's compiles (see src/config.nims). Called from the repository root
  # with the Justfile's path spelled out, so the call names the site's
  # Justfile and not the root's.
  cd "${repo_root}"
  just --justfile docs/users/Justfile check
  cd "${site}"
  python3 "${repo_root}/scripts/render_user_docs_generated.py" --check
  nim c -r --skipParentCfg --hints:off -o:build/build src/build.nim
  [[ -f public/index.html ]] || die "the build wrote no public/index.html"
}

case "${1:-}" in
  fetch) fetch ;;
  build) build ;;
  *) die "usage: build_user_docs.sh fetch|build" ;;
esac
