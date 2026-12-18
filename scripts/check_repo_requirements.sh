#!/usr/bin/env bash
set -euo pipefail

failures=0

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

require_file() {
  [ -f "$1" ] || fail "missing file $1"
}

require_dir() {
  [ -d "$1" ] || fail "missing directory $1"
}

require_symlink() {
  local path="$1"
  local target="$2"
  if [ -L "${path}" ]; then
    [ "$(readlink "${path}")" = "${target}" ] || fail "${path} must point to ${target}"
    return
  fi

  # Git checks symlinks out as files containing their targets when the Windows
  # filesystem or checkout has core.symlinks disabled. Accept only that exact
  # representation of an index entry that is still recorded as a symlink.
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      if [ -f "${path}" ] &&
         [ "$(git ls-files -s -- "${path}" | awk '{print $1}')" = "120000" ] &&
         [ "$(cat "${path}")" = "${target}" ]; then
        return
      fi
      ;;
  esac

  fail "missing symlink ${path}"
}

# A path the repo must NOT carry. `-L` is checked as well as `-e` so a dangling
# symlink (which `-e` reports as absent) is still caught.
forbid_path() {
  local path="$1"
  local reason="$2"
  if [ -e "${path}" ] || [ -L "${path}" ]; then
    fail "${path} must not exist: ${reason}"
  fi
}

require_contains() {
  local path="$1"
  local text="$2"
  grep -Fq "${text}" "${path}" || fail "${path} must contain ${text}"
}

require_count() {
  local path="$1"
  local text="$2"
  local expected="$3"
  local actual
  actual="$(grep -Fc -- "${text}" "${path}" || true)"
  [ "${actual}" = "${expected}" ] ||
    fail "${path} must contain ${text} exactly ${expected} time(s), found ${actual}"
}

for path in README.md LICENSE flake.nix flake.lock .envrc .gitignore Justfile reprobuild.nimble config.nims AGENTS.md; do
  require_file "${path}"
done

# The official install channel must be discoverable from the public README
# (repository requirements §7.1). Keep this offline: channel availability is
# deployment evidence, not something a local documentation gate can promise.
require_contains README.md 'curl -fsSL https://get.reprobuild.com/sh | sh'
if grep -Fq 'That host does not exist yet' README.md; then
  fail 'README.md must not deny the official get.reprobuild.com install channel'
fi

# The public docs must describe what this version does. Terraform/OpenTofu
# provider reuse and cloud-resource management are planned (reprobuild-pm
# spec/Terraform-Provider-Host.md: "Nothing in this document is implemented"),
# so README.md, docs/user-manual.md and docs/agents/ must not state them as
# current behaviour. This is a regression guard for the sentences that once
# said so and close rewordings of them, not a general claim detector; it also
# matches accurate denials ("does not manage cloud resources"), so keep such
# sentences out of these files or narrow the pattern. Newlines are folded first
# so a line wrap cannot hide a phrase. Remove this check when provider reuse ships. reprobuild-pm issue
# 2026-11-12-readme-says-reprobuild-reuses-terraform-providers-and-manages-cloud-resources.md.
unshipped_cloud_claims='\b(can|does|will|it) reuses? ((all|your|existing|any) )*(terraform|opentofu)|\breuses ((all|your|existing|any) )*(terraform|opentofu)|\b(reprobuild|repro|it) (also |can |will )?(manag|provision|reconcil)[a-z]* ([a-z-]+ ){0,3}cloud resources|reconciliation for [^.]*cloud resources|\b(and|or|required) (a )?cloud resources?[.,]|cloud fleets|cloud/terraform-provider'
for path in README.md docs/user-manual.md $(find docs/agents -name '*.md' | sort); do
  if tr '\n' ' ' < "${path}" | tr -s ' ' | grep -Eqi -- "${unshipped_cloud_claims}"; then
    fail "${path} must not claim Terraform/OpenTofu provider reuse or cloud-resource management as current behaviour (planned, not implemented)"
  fi
done

for path in .github .github/workflows nix docs libs apps tests benchmarks scripts examples tools references vendor; do
  require_dir "${path}"
done

# metacraft-dev-guidelines policies/repo-requirements.md §7: Claude Code reads
# AGENTS.md itself, and a CLAUDE.md shadows it — on Windows with
# core.symlinks=false the old CLAUDE.md -> AGENTS.md symlink is checked out as
# a file holding the single word "AGENTS.md", which is all a session then sees.
forbid_path CLAUDE.md "Claude Code reads AGENTS.md directly and a CLAUDE.md shadows it"
require_symlink .github/copilot-instructions.md ../AGENTS.md
require_file .github/workflows/ci.yml
require_file .github/workflows/benchmark.yml

require_contains .envrc "use flake"
# Distribution-And-Packaging M4 moved the reprobuild DERIVATION out of
# flake.nix and into nixpkgs `pkgs/by-name/` form; flake.nix now callPackages
# it. Every requirement below that is about the derivation (its `env`, its
# install phase, its wrapProgram loop) therefore names this file, while the
# requirements about the dev shell, the inputs and the packaged-runtime-compile
# table still name flake.nix. Keeping each requirement on the file that states
# the fact is what stops it being satisfied by an unrelated mention elsewhere.
package_nix=nix/pkgs/by-name/re/reprobuild/package.nix
require_file "${package_nix}"

require_contains flake.nix 'nixos-modules.url = "github:metacraft-labs/devops-modules"'
require_contains flake.nix 'nixpkgs.follows = "nixos-modules/nixpkgs-unstable"'
require_contains flake.nix 'flake-parts.follows = "nixos-modules/flake-parts"'
require_contains flake.nix 'git-hooks.follows = "nixos-modules/git-hooks-nix"'
# metacraft-dev-guidelines repo-requirements.md §1 lists the flake systems.
# x86_64-darwin is not among them here: the pinned nixpkgs (26.11) dropped it,
# so nothing can be built or evaluated for it. Its absence is required, so a
# re-added entry (which fails `nix flake check --all-systems`) is caught here.
for system in x86_64-linux aarch64-linux aarch64-darwin; do
  require_contains flake.nix "\"${system}\""
done
if sed -n '/^      systems = \[/,/^      \];/p' flake.nix | grep -Fq '"x86_64-darwin"'; then
  fail "flake.nix systems must not list x86_64-darwin: the pinned nixpkgs dropped it"
fi
require_contains flake.nix "devShells.default"
require_contains flake.nix "packages.default"
require_contains flake.nix "checks ="
require_contains flake.nix "git-hooks.lib"
# The dev shell must install the committed .pre-commit-config.yaml as the
# pre-commit hook, run by the flake's pre-commit. git-hooks.nix's own installer
# refuses to replace a committed config and installs nothing, so it must not be
# what the shell runs. Reprobuild's own hook reconciliation runs after the
# installer; the requirement is that the installer is composed in, not that
# nothing else is.
require_contains flake.nix "\${./scripts/install-git-hooks.sh} \${pkgs.lib.getExe pre-commit-check.config.package}"
if grep -Fq "+ pre-commit-check.shellHook" flake.nix; then
  fail "flake.nix must not compose git-hooks.nix's installer into the dev shell; it refuses the committed .pre-commit-config.yaml"
fi

# CodeTracer's canonical native target imports span_stream. The trace-format
# source and every Nix execution surface must therefore agree on one immutable
# source root. Exact counts make removal of any one surface fail this quick
# repository check instead of surfacing after a minute-long CodeTracer compile.
#
# The source is not written down here or in flake.nix: it is the revision the
# pinned CodeTracer's repro.lock names, derived in nix/codetracer-pin.nix
# (`ctTraceFormatSrc`). flake.lock must therefore lock no trace-format node at
# all -- t_flake_lock_has_no_competing_reprobuild_pin checks the parsed graph --
# and the flake check `ct-trace-format-pin-coherence` holds the hand-written CI
# copy (.github/sibling-repos) to the derivation.
require_count flake.lock '"repo": "codetracer-trace-format-nim"' 0
require_count flake.nix 'codetracerPin = import ./nix/codetracer-pin.nix metacraft-github-actions.pins;' 1
require_contains "${package_nix}" 'requiredModule = "${sourceRoot}/codetracer_trace_writer/span_stream.nim";'
# ONE definition of the guarded source root, in the derivation, read back by
# the flake through passthru -- so the dev shell and the packaged-runtime
# table cannot point at a different tree than the package was built against.
require_count flake.nix 'codeTracerTraceFormatNimSrc = reprobuild.codeTracerTraceFormatNimSrc;' 1
require_count flake.nix 'export CODETRACER_TRACE_FORMAT_NIM_SRC=${codeTracerTraceFormatNimSrc}' 1
require_count "${package_nix}" 'CODETRACER_TRACE_FORMAT_NIM_SRC = codeTracerTraceFormatNimSrc;' 1
require_count flake.nix 'CODETRACER_TRACE_FORMAT_NIM_SRC = codeTracerTraceFormatNimSrc;' 1
require_count "${package_nix}" '--set-default REPRO_ENGINE_CODETRACER_TRACE_FORMAT_NIM_SRC ${codeTracerTraceFormatNimSrc} \' 1
require_count flake.nix 'REPRO_ENGINE_CODETRACER_TRACE_FORMAT_NIM_SRC|${codeTracerTraceFormatNimSrc}' 1
require_count flake.nix '                                      ${ctTraceFormatSrc} \' 1

# The incremental-test seam (``ct_incremental_adapter.nim``), for the same
# reason and with one extra requirement the trace-format case does not have.
#
# ``config.nims`` resolves the seam from ``$CODETRACER_SRC`` (a USER override),
# then a ``../codetracer`` sibling, then ``$CODETRACER_PINNED_SRC`` (the flake
# pin), then a standalone copy in ``reprobuild-ct-test-runner``. Nothing fails
# when a tier is missing — the build just silently compiles a DIFFERENT file —
# so the tiers have to be asserted here, where the answer is instant, rather
# than discovered by two builds disagreeing about what they compiled.
#
# THE FIRST FOUR LINES ARE NEGATIVE AND THAT IS THE POINT. The flake must never
# export ``CODETRACER_SRC``: seeding the user's override from the flake makes
# "unset" unreachable, and the sibling checkout a developer is editing stops
# being consulted. The pin gets its own name so both can exist at once.
require_count flake.nix 'export CODETRACER_SRC=' 0
require_count flake.nix 'CODETRACER_SRC = "' 0
require_count flake.nix '--set-default CODETRACER_SRC ' 0
require_count flake.nix 'CODETRACER_SRC|' 0
# The same four negatives against the derivation, which is where the package
# environment and the wrapper now live -- the file a leak would have to appear
# in for it to reach an installed package at all.
require_count "${package_nix}" 'export CODETRACER_SRC=' 0
require_count "${package_nix}" 'CODETRACER_SRC = "' 0
require_count "${package_nix}" '--set-default CODETRACER_SRC ' 0
require_count "${package_nix}" 'CODETRACER_SRC|' 0
require_count flake.nix 'export CODETRACER_PINNED_SRC=${codetracerSrc}/src' 1
require_count flake.nix 'CODETRACER_PINNED_SRC = "${codetracerSrc}/src";' 1
# In the derivation the source is an ARGUMENT (`codetracerSrc`, the same
# spelling as the flake's resolved source), because a nixpkgs consumer has no
# flake inputs.
require_count "${package_nix}" 'CODETRACER_PINNED_SRC = "${codetracerSrc}/src";' 1
require_count "${package_nix}" '--set-default CODETRACER_PINNED_SRC ${codetracerSrc}/src \' 1
require_count flake.nix 'CODETRACER_PINNED_SRC|${codetracerSrc}/src' 1
require_count flake.nix '                                      ${codetracerSrc} \' 1
require_contains config.nims 'getEnv("CODETRACER_SRC")'
require_contains config.nims 'getEnv("CODETRACER_PINNED_SRC")'

# Compiler macro source maps are package data. If they regain executable mode
# or enter the wrapper loop, the Darwin runtime audit sees a hidden non-Mach-O
# "entry point" and the packaged-runtime gate cannot reach its compile checks.
require_count "${package_nix}" 'nim-macro-sourcemaps/' 4
require_count "${package_nix}" 'install -m644' 2
require_count "${package_nix}" 'test -x "$b" || continue' 1
require_contains flake.nix 'unexpected non-executable bin artifact: $wrapper'
require_count flake.nix 'CODESIGN=/usr/bin/codesign \' 1
require_count flake.nix "loaderStrings=\$(strings \"\$candidate\" | sed -e 's/^@//')" 1
require_count flake.nix '<<< "$loaderStrings"' 3

# EVERY `just lint` gate is `<check> 2>&1 | tee -a test-logs/lint.log`, so the
# recipe's exit status is the PIPELINE's, and without `pipefail` that is
# `tee`'s — a logging utility that succeeds whatever the gate decided. The
# Justfile's `set shell` supplies the `-o pipefail` that makes the gate's
# verdict the recipe's verdict; measured on 2026-09-01, `just lint` on `dev`
# exits 1 and names line 435 (the dev-shell gate) because of it.
#
# That is one line at the top of one file, and nothing else in the repository
# would notice its removal: the lint log would still carry every FAIL line, the
# pre-commit hook would still `exec just lint`, and the hook would go green
# while the gates went red. This repository has already paid for that exact
# shape once — three of four io-mon CI checks reported `tee`'s status — so the
# invariant is asserted here rather than left to survive on its own.
require_count Justfile 'set shell := ["bash", "-eu", "-o", "pipefail", "-c"]' 1

# Capture `just --summary` once and check it through a here-string. Piping into
# `grep -q` under `set -o pipefail` can surface SIGPIPE as a false "missing
# recipe" result when grep finds an early match and closes the pipe.
just_recipes="$(just --summary | tr ' ' '\n')"
for recipe in build bootstrap test lint format fmt t bump-version bench bench-quick bench_reprobuild_core_mvp_performance bench_cmake_reprobuild_vs_ninja bench_cmake_reprobuild_vs_ninja_quick bench_cmake_reprobuild_vs_ninja_medium e2e_reprobuild_mvp_acceptance repomix check-repo-requirements; do
  grep -Fxq "${recipe}" <<< "${just_recipes}" || fail "missing Justfile recipe ${recipe}"
done

# Shared-dev-env policy
# (metacraft-dev-guidelines/policies/ci-shared-dev-env.md): CI runs
# every build/test command through `dev-exec` from the shared
# `setup-dev-env` action so the toolchain matches the local nix shell
# exactly. The literal `nix develop --command` forms enforced before
# the migration are explicitly forbidden going forward.
# Each one runs inside scripts/ci_nix_builder_logs.sh, which keeps the
# builder log of any derivation that fails (reprobuild-pm
# spec/Testing/CI-Bootstrap-Failure-Evidence.md, "Derivation builder logs").
require_contains .github/workflows/ci.yml "metacraft-labs/metacraft-github-actions/setup-dev-env"
require_contains .github/workflows/ci.yml "run: bash scripts/ci_nix_builder_logs.sh run test-logs lint -- dev-exec just lint"
require_contains .github/workflows/ci.yml "run: bash scripts/ci_nix_builder_logs.sh run test-logs test -- dev-exec just test"
require_contains .github/workflows/ci.yml "git diff --exit-code -- flake.lock"
require_contains .github/workflows/ci.yml "dev-exec nix flake metadata --no-update-lock-file --json"
# ``--log-lines 200`` is part of the pinned literal, not incidental: nix's
# default 25-line failure tail is shorter than the trailer
# ``scripts/build_apps.sh`` prints after a failed entrypoint, so with the
# default a failing build shows a LATER entrypoint's successful link and the
# summary while the actual compiler diagnostic scrolls off. Keeping it in the
# literal is what stops it being dropped again.
require_contains .github/workflows/ci.yml "run: bash scripts/ci_nix_builder_logs.sh run test-logs nix-build -- dev-exec nix build --no-update-lock-file --log-lines 200 .#default"
require_contains .github/workflows/ci.yml "if: always()"
require_contains .github/workflows/ci.yml "actions/upload-artifact@v4"
# The benchmark job's steps are in benchmark-run.yml, which benchmark.yml
# calls from two jobs that differ only in their permissions.
require_file .github/workflows/benchmark-run.yml
require_contains .github/workflows/benchmark-run.yml 'runner: '\''["linux", "x64", "benchmark"]'\'''
# Both measurement legs require dedicated benchmark runners.
require_contains .github/workflows/benchmark-run.yml 'runner: '\''["self-hosted", "macOS", "ARM64", "benchmark"]'\'''
require_contains .github/workflows/benchmark-run.yml "metacraft-labs/runquota"
require_contains .github/workflows/benchmark-run.yml "metacraft-labs/reprobuild-cmake"
require_contains .github/workflows/benchmark-run.yml "ref: 5ac5a800ca0b284e76670759a23f5beb72e0fbe6"
require_contains .github/workflows/benchmark-run.yml "cmake --build build --target cmake"
require_contains .github/workflows/benchmark-run.yml "run: nix develop --command just bench --quick"
require_contains .github/workflows/benchmark-run.yml "actions/upload-artifact@v4"
require_contains .github/workflows/benchmark-run.yml "max-parallel: 1"
# Results are recorded in, and compared with, the RunQuota fleet store
# (continuous-benchmarking policy § 4): the job's OIDC token proves the
# run's provenance, and no job may write a baseline itself.
require_contains .github/workflows/benchmark-run.yml "runquota bench record --suite reprobuild-quick"
require_contains .github/workflows/benchmark-run.yml "runquota bench compare --suite reprobuild-quick --threshold 120%"
require_contains .github/workflows/benchmark-run.yml "<!-- runquota-bench:reprobuild-quick:"
# The OIDC token is granted by one job of benchmark.yml, on a push to `dev`
# only (tests/unit/test_continuous_benchmarking_policy.py checks where);
# the called workflow never grants a permission itself.
require_contains .github/workflows/benchmark.yml "id-token: write"
require_contains .github/workflows/benchmark.yml "if: github.event_name == 'push' && github.ref == 'refs/heads/dev'"
require_contains .github/workflows/benchmark.yml "pull-requests: write"
require_contains .github/workflows/benchmark.yml "contents: read"
if grep -q "id-token" .github/workflows/benchmark-run.yml; then
  fail ".github/workflows/benchmark-run.yml must not grant id-token (its callers decide)"
fi
for workflow in .github/workflows/benchmark.yml .github/workflows/benchmark-run.yml; do
  if grep -q "contents: write" "$workflow"; then
    fail "$workflow must not grant contents: write (no job writes a baseline)"
  fi
  # Named secrets only (tests/unit/test_continuous_benchmarking_policy.py
  # checks which): inherit would hand the called job every secret.
  if grep -qE "^[[:space:]]*secrets:[[:space:]]*inherit" "$workflow"; then
    fail "$workflow must pass named secrets, not secrets: inherit"
  fi
done
require_contains scripts/collect-benchmark-metrics.sh "REPROBUILD_BENCH_SUITES"
require_contains scripts/collect-benchmark-metrics.sh "run-m23-benchmark.sh"
require_contains scripts/collect-benchmark-metrics.sh "run-cmake-generator-competitiveness-benchmark.sh"
require_contains scripts/collect-benchmark-metrics.sh "bench-results/report.html"
require_contains scripts/collect-benchmark-metrics.sh "ratioSummary"

for pattern in "repomix/" "bench-results/" "nimcache/" "result"; do
  require_contains .gitignore "${pattern}"
done

for forbidden in .github/sibling-pins .github/sibling-pins.json .github/rr-backend-pin.txt; do
  [ ! -e "${forbidden}" ] || fail "forbidden workspace pin file present: ${forbidden}"
done

while IFS=$' \t\r' read -r lib _; do
  case "${lib}" in
    ""|\#*) continue ;;
  esac
  require_dir "libs/${lib}"
  require_file "libs/${lib}/${lib}.nimble"
  require_file "libs/${lib}/README.md"
  require_file "libs/${lib}/src/${lib}.nim"
done < libs/libraries.txt

# EVERY ENTRYPOINT LIVES IN ITS OWN DIRECTORY UNDER `apps/`, and that is what
# is checked -- derived from the SOURCE PATH, not from the output name.
#
# This used to be `require_dir "apps/${name}"`, i.e. it required the output
# basename and the directory name to be the same word. That coupling stopped
# holding when the thin daemon client took over the name `repro`: the engine is
# built from `apps/repro/repro.nim` and installed as `reprobuild`, and the thin
# client is built from `apps/repro-client/repro_client.nim` and installed as
# `repro`. Under the old rule the first row demanded a directory `apps/reprobuild`
# that does not exist, and -- worse, because it was silent -- the second row was
# SATISFIED by `apps/repro`, a directory that holds a different image. A check
# that fails on one true row and passes on one misleading row is not checking
# the thing it names.
#
# The invariants that survive the decoupling are both kept, because dropping
# them is what would make this loop vacuous:
#
#   * the source file exists, and
#   * it sits directly in `apps/<dir>/`, one directory per entrypoint, so no
#     two entrypoints share a source directory and none reaches outside `apps/`.
#
# The second clause is the one the old rule implied by accident. Without it,
# `name path` could name any file anywhere and this loop would only be
# asserting that the path exists.
declare -a seen_app_dirs=()
while IFS=$' \t\r' read -r name path _; do
  case "${name}" in
    ""|\#*) continue ;;
  esac
  require_file "${path}"
  app_dir="$(dirname "${path}")"
  case "${app_dir}" in
    apps/*/*|apps|apps/)
      fail "entrypoint ${name} source ${path} must sit directly in apps/<dir>/" ;;
    apps/*)
      require_dir "${app_dir}" ;;
    *)
      fail "entrypoint ${name} source ${path} must live under apps/" ;;
  esac
  for prev in ${seen_app_dirs[@]+"${seen_app_dirs[@]}"}; do
    if [ "${prev}" = "${app_dir}" ]; then
      fail "two entrypoints share the source directory ${app_dir}; one directory per entrypoint"
    fi
  done
  seen_app_dirs+=("${app_dir}")
done < apps/entrypoints.txt

for path in tests/unit tests/integration tests/compatibility tests/fixtures tests/e2e benchmarks/suites benchmarks/lib benchmarks/fixtures benchmarks/reports; do
  require_dir "${path}"
done

for suite in local-build-engine external-packages io-monitor monitored-cache multi-project windows-dev-env hcr-agent-ipc hcr-direct-linker hcr-debug-unwind; do
  require_dir "tests/e2e/${suite}"
done

for suite in build-engine-throughput cache-consultation-latency monitor-overhead runquota-integration hcr-linker-latency cmake-generator-competitiveness; do
  require_dir "benchmarks/suites/${suite}"
done

for example in hello-c hello-nim depfile-c io-monitor-tool monitored-opaque-tool multi-project codetracer-subset windows-dev-env; do
  require_dir "examples/${example}"
  require_file "examples/${example}/README.md"
done

if [ "${failures}" -ne 0 ]; then
  exit 1
fi

echo "reprobuild repository requirements passed"
