#!/usr/bin/env bash
# Refuse a flake.nix/flake.lock that the oldest Nix we support cannot evaluate.
#
# Reprobuild provisions its own `nix` for `useFlakeDevShell()` recipes: the
# stdlib's `package nix` (libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/
# nix.nim), at the canonical nixpkgs pin. That is the Nix that evaluates THIS
# flake whenever a consumer reaches it through `builtins.getFlake` (runquota's
# dev shell reads the pinned reprobuild's `nim-cli-spec-src` that way), and it
# is older than the fleet's Nix. A flake that only a newer Nix can read
# therefore passes every local check here and breaks the consumers' CI.
#
# It happened: `nixos-modules.inputs.microvm.inputs.spectrum.follows = "";`
# (an override two inputs deep) evaluates under Nix 2.34 and fails under the
# stdlib's 2.28.5 with "cannot find flake 'flake:microvm' in the flake
# registries" (pure mode: "cannot update unlocked flake input
# 'nixos-modules/microvm'"). runquota's linux-x64 lane was red from it.
#
# The Nix is resolved from the stdlib's own selector, so this check follows
# the floor when the stdlib moves it. Not offline: the first run substitutes
# that Nix and the pinned nixpkgs source; later runs hit the store.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${repo_root}"

stdlib_dir=libs/repro_dsl_stdlib/src/repro_dsl_stdlib
pin_file="${stdlib_dir}/nixpkgs_pin.nim"
nix_pkg_file="${stdlib_dir}/packages/nix.nim"

field() { # field <file> <Name>: the string literal assigned to Name
  sed -n "s/^[[:space:]]*$2\*\{0,1\}[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$1" | head -1
}
rev="$(field "${pin_file}" CanonicalNixpkgsRev)"
nar_hash="$(field "${pin_file}" CanonicalNixpkgsNarHash)"
attr="$(sed -n 's/.*nixPackage "nixpkgs#\([^"]*\)".*/\1/p' "${nix_pkg_file}" | head -1)"
if [[ -z "${rev}" || -z "${nar_hash}" || -z "${attr}" ]]; then
  echo "check_flake_evaluates_with_oldest_nix: could not read the stdlib's Nix selector" >&2
  echo "  rev='${rev}' narHash='${nar_hash}' attr='${attr}' (from ${pin_file}, ${nix_pkg_file})" >&2
  exit 1
fi

nixpkgs_ref="github:NixOS/nixpkgs/${rev}?narHash=${nar_hash}"
if ! old_nix_out="$(nix build --no-link --print-out-paths "${nixpkgs_ref}#${attr}")"; then
  echo "check_flake_evaluates_with_oldest_nix: could not build ${attr} at nixpkgs ${rev}" >&2
  exit 1
fi
old_nix=""
while IFS= read -r out_path; do # the package has several outputs (man, dev, ...)
  if [[ -x "${out_path}/bin/nix" ]]; then old_nix="${out_path}/bin/nix"; break; fi
done <<< "${old_nix_out}"
if [[ -z "${old_nix}" ]]; then
  echo "check_flake_evaluates_with_oldest_nix: no output of ${attr} has bin/nix:" >&2
  printf '  %s\n' ${old_nix_out} >&2
  exit 1
fi
version="$("${old_nix}" --version)"
features=(--extra-experimental-features 'nix-command flakes')

status=0
# 1. The committed lock is complete and readable: nothing would be re-resolved.
if ! out="$("${old_nix}" "${features[@]}" flake lock --no-update-lock-file . 2>&1)"; then
  printf '%s\n' "${out}" >&2
  echo "FAIL: ${version} cannot read flake.lock without updating it" >&2
  status=1
fi
# 2. The consumer path: `builtins.getFlake` of this tree, reading an input.
expr="(builtins.getFlake \"git+file://${repo_root}\").inputs.nim-cli-spec-src.outPath"
if ! out="$("${old_nix}" "${features[@]}" eval --impure --raw --expr "${expr}" 2>&1)"; then
  printf '%s\n' "${out}" >&2
  echo "FAIL: ${version} cannot evaluate this flake through builtins.getFlake" >&2
  status=1
fi
if (( status != 0 )); then
  echo "  The stdlib provisions ${version} (${attr} at nixpkgs ${rev}) for consumers' dev shells." >&2
  echo "  Express the change in a form that Nix reads, or move the stdlib's package nix first." >&2
  exit 1
fi
echo "ok: flake.nix and flake.lock evaluate with ${version}, the stdlib's package nix"
