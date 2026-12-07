#!/usr/bin/env bash
# The per-release records of managed-hook contract tokens: written by the
# release step, rebuilt from each tag by the check.
#
# Re-anchoring a hook is explicit; migrating a body an earlier release wrote
# is not (docs/user-guide/workspace-locking.md). Every build carries, for
# each managed hook, the tokens every earlier release generated, so a plain
# `repro hooks ensure` can replace a body an earlier release wrote. Those
# tokens are produced by the releases' own code, never typed by hand:
#
#   record TAG     Compute the tokens of THIS working tree and append them to
#                  the records as release TAG. The release step
#                  (`just bump-version`) runs it, so the record lands in
#                  the release commit the tag names. Refuses a TAG already
#                  recorded and a record the rules below reject.
#   check [TAG..]  For each TAG (default: every recorded release), check out
#                  the tag in a scratch worktree, compute the tokens with the
#                  tag's own sources and dev shell, and fail on any
#                  difference from the record. Also fails when a recorded tag
#                  does not exist or is not an ancestor of HEAD (a build knows
#                  only the releases among its ancestors), and when a v0.2+
#                  release tag that is an ancestor of HEAD has no record.
#   verify-tree TAG
#                  Compute the tokens of THIS working tree and fail unless
#                  they are exactly TAG's record. The release pipeline runs
#                  it on the checkout of the tag it releases, so a release
#                  whose record is missing or wrong is refused before it is
#                  published.
#   seed TAG..     Rebuild the record of each TAG from the tag and append it,
#                  for releases cut before the release step wrote one.
#   validate       Only the rules, no rebuild: format, one token per hook and
#                  release, and that no superseded token returns.
#
# The rules themselves live in Nim
# (libs/repro_cli_support/src/repro_cli_support/managed_hook_releases.nim),
# where they are also enforced when the records are compiled into a build.
#
# Measuring a tag compiles repro_cli_support at that tag (several minutes and
# ~5 GB of memory each); REPRO_HOOK_RECORD_JOBS sets how many run at once
# (default 1).
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
records="${repo_root}/libs/repro_cli_support/src/repro_cli_support/managed_hook_release_contracts.txt"
extractor="${repo_root}/scripts/release/print_managed_hook_contracts.nim"
validator="${repo_root}/scripts/release/validate_managed_hook_release_records.nim"
probe_name="repro_print_managed_hook_contracts_probe"

die() { echo "managed_hook_release_records: $*" >&2; exit 1; }

usage() {
  sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

need_nim() {
  command -v nim >/dev/null 2>&1 ||
    die "nim is not on PATH; run this inside the reprobuild dev shell (nix develop)"
}

scratch="$(mktemp -d "${TMPDIR:-/tmp}/repro-hook-records.XXXXXX")"
cleanup() {
  # Worktrees first, so git forgets them before their directories go.
  if [ -d "${scratch}/wt" ]; then
    for wt in "${scratch}"/wt/*; do
      [ -d "${wt}" ] && git -C "${repo_root}" worktree remove --force "${wt}" >/dev/null 2>&1 || true
    done
  fi
  rm -f "${repo_root}/${probe_name}.nim"
  rm -rf "${scratch}"
}
trap cleanup EXIT

# tokens_of_tree DIR OUT [dev-shell]: compile the extractor at the root of the
# tree DIR and write its tokens to OUT. With "dev-shell", the compile runs in
# DIR's own flake dev shell (a tag measured with the libraries ITS lock names);
# without, in the caller's environment (the release step, already in the dev
# shell of the tree it records).
tokens_of_tree() {
  local dir="$1" out="$2" shell="${3:-}" tag work
  tag="$(basename "${out}")"
  work="${scratch}/build-${tag}"
  mkdir -p "${work}"
  cp "${extractor}" "${dir}/${probe_name}.nim"
  local -a compile=(nim c --hints:off --warnings:off "--nimcache:${work}/nimcache"
    "--out:${work}/${probe_name}" "${dir}/${probe_name}.nim")
  local status=0
  if [ "${shell}" = "dev-shell" ]; then
    (cd "${dir}" && nix develop "${dir}" --command "${compile[@]}") \
      >"${work}/compile.log" 2>&1 || status=$?
  else
    (cd "${dir}" && "${compile[@]}") >"${work}/compile.log" 2>&1 || status=$?
  fi
  rm -f "${dir}/${probe_name}.nim"
  if [ "${status}" -ne 0 ]; then
    tail -n 40 "${work}/compile.log" >&2
    die "could not compile the token extractor in ${dir} (log above)"
  fi
  "${work}/${probe_name}" >"${out}"
  [ -s "${out}" ] || die "the token extractor printed nothing in ${dir}"
}

# tokens_of_tag TAG OUT: the tokens TAG's own sources generate.
tokens_of_tag() {
  local tag="$1" out="$2" wt="${scratch}/wt/$1"
  mkdir -p "${scratch}/wt"
  git -C "${repo_root}" worktree add --quiet --detach "${wt}" "${tag}" >/dev/null 2>&1 ||
    die "could not check out ${tag} in a scratch worktree"
  tokens_of_tree "${wt}" "${out}" dev-shell
  git -C "${repo_root}" worktree remove --force "${wt}" >/dev/null 2>&1 || true
}

# recorded_tokens TAG: the record's tokens for TAG, in record order.
recorded_tokens() {
  awk -v tag="$1" '$1 == tag { print $2 }' "${records}"
}

recorded_tags() {
  grep -v -e '^#' -e '^[[:space:]]*$' "${records}" | awk '{ print $1 }' | uniq
}

validate() {
  need_nim
  nim r --hints:off --warnings:off "--nimcache:${scratch}/validator-cache" \
    "${validator}" "${records}"
}

append_record() {
  local tag="$1" tokens="$2"
  if [ -n "$(recorded_tokens "${tag}")" ]; then
    die "${tag} is already recorded in ${records#"${repo_root}"/}"
  fi
  local backup="${scratch}/records.before"
  cp "${records}" "${backup}"
  while IFS= read -r token; do
    printf '%s %s\n' "${tag}" "${token}" >>"${records}"
  done <"${tokens}"
  if ! validate; then
    cp "${backup}" "${records}"
    die "refused to record ${tag}: the records would break the rules above (left unchanged)"
  fi
  echo "managed_hook_release_records: recorded ${tag} ($(wc -l <"${tokens}") token(s))"
}

cmd_record() {
  [ "$#" -eq 1 ] || usage
  need_nim
  local tag="$1" tokens="${scratch}/tokens-$1"
  tokens_of_tree "${repo_root}" "${tokens}"
  append_record "${tag}" "${tokens}"
}

cmd_verify_tree() {
  [ "$#" -eq 1 ] || usage
  need_nim
  local tag="$1" tokens="${scratch}/tokens-$1"
  validate
  [ -n "$(recorded_tokens "${tag}")" ] ||
    die "${tag} has no record in ${records#"${repo_root}"/}: run the release step ('just bump-version') before tagging"
  tokens_of_tree "${repo_root}" "${tokens}"
  diff -u <(recorded_tokens "${tag}") "${tokens}" \
      --label "recorded ${tag}" --label "generated by this tree" ||
    die "this tree does not generate the tokens recorded for ${tag} (diff above)"
  echo "managed_hook_release_records: this tree generates exactly ${tag}'s record"
}

cmd_seed() {
  [ "$#" -ge 1 ] || usage
  need_nim
  local tag
  for tag in "$@"; do
    git -C "${repo_root}" rev-parse -q --verify "refs/tags/${tag}" >/dev/null ||
      die "no tag ${tag}"
  done
  run_measurements "$@"
  for tag in "$@"; do
    append_record "${tag}" "${scratch}/tokens-${tag}"
  done
}

# run_measurements TAG..: tokens_of_tag for each, REPRO_HOOK_RECORD_JOBS at a
# time, into ${scratch}/tokens-TAG. Fails if any measurement failed.
run_measurements() {
  local jobs="${REPRO_HOOK_RECORD_JOBS:-1}" tag failed=0
  local -a pids=() tags=()
  for tag in "$@"; do
    ( tokens_of_tag "${tag}" "${scratch}/tokens-${tag}" ) &
    pids+=("$!"); tags+=("${tag}")
    while [ "$(jobs -rp | wc -l)" -ge "${jobs}" ]; do wait -n || true; done
  done
  local i
  for i in "${!pids[@]}"; do
    if ! wait "${pids[$i]}"; then
      echo "managed_hook_release_records: measuring ${tags[$i]} failed" >&2
      failed=1
    fi
  done
  for tag in "$@"; do
    [ -s "${scratch}/tokens-${tag}" ] || failed=1
  done
  [ "${failed}" -eq 0 ] || die "one or more tags could not be measured"
}

cmd_check() {
  need_nim
  validate
  local -a tags=("$@")
  local tag problems=0
  if [ "${#tags[@]}" -eq 0 ]; then
    mapfile -t tags < <(recorded_tags)
    # Completeness: every release among HEAD's ancestors from v0.2.0 on is
    # recorded. (v0.1.x predate the per-site-free token; none is recorded.)
    while IFS= read -r tag; do
      git -C "${repo_root}" merge-base --is-ancestor "refs/tags/${tag}" HEAD 2>/dev/null || continue
      if [ -z "$(recorded_tokens "${tag}")" ]; then
        echo "managed_hook_release_records: release ${tag} is an ancestor of HEAD and has no record" >&2
        problems=1
      fi
    done < <(git -C "${repo_root}" tag -l 'v[0-9]*.[0-9]*.[0-9]*' |
      awk -F'[v.]' '($2 > 0) || ($2 == 0 && $3 >= 2)')
  fi
  for tag in "${tags[@]}"; do
    if ! git -C "${repo_root}" rev-parse -q --verify "refs/tags/${tag}" >/dev/null; then
      echo "managed_hook_release_records: ${tag} is recorded but no such tag exists (fetch tags?)" >&2
      problems=1
    elif ! git -C "${repo_root}" merge-base --is-ancestor "refs/tags/${tag}" HEAD; then
      echo "managed_hook_release_records: ${tag} is recorded but is not an ancestor of HEAD" >&2
      problems=1
    elif [ -z "$(recorded_tokens "${tag}")" ]; then
      echo "managed_hook_release_records: ${tag} has no record" >&2
      problems=1
    fi
  done
  [ "${problems}" -eq 0 ] || die "the records do not match the tags (see above)"
  run_measurements "${tags[@]}"
  for tag in "${tags[@]}"; do
    if ! diff -u <(recorded_tokens "${tag}") "${scratch}/tokens-${tag}" \
        --label "recorded ${tag}" --label "rebuilt from ${tag}"; then
      problems=1
    fi
  done
  [ "${problems}" -eq 0 ] || die "a record differs from the tokens its tag generates (diff above)"
  echo "managed_hook_release_records: ${#tags[@]} record(s) match their tags"
}

[ "$#" -ge 1 ] || usage
sub="$1"; shift
case "${sub}" in
  record) cmd_record "$@" ;;
  check) cmd_check "$@" ;;
  seed) cmd_seed "$@" ;;
  verify-tree) cmd_verify_tree "$@" ;;
  validate) [ "$#" -eq 0 ] || usage; validate ;;
  *) usage ;;
esac
