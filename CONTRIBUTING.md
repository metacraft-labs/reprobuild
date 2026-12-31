# Contributing to Reprobuild

This repository is the public `metacraft-labs/reprobuild` product repository.
When your change alters behavior, describe the change in your pull request,
so that a maintainer can review it against the intended design. The
documentation of that behavior is [`docs/`](./docs); update it in the same
change whenever it covers the behavior you touched.

## Local Tooling

- `just build` compiles all app entry points listed in `apps/entrypoints.txt`.
- `just test` runs the local Nim test suite.
- `just lint` runs repository requirement and Nim source checks.

### How many C compilers `just build` runs

Each `nim c` in `just build` runs at most N C compilers at once
(`--parallelBuild:N`). `scripts/lib/build_width.sh` chooses N. It takes the
first of these that applies:

1. `REPRO_BUILD_JOBS`, if you set it. A value that is not a positive integer
   stops the build before anything compiles.
2. `RUNQUOTA_RUN_WIDTH`, the width granted to a build that runs under a
   RunQuota lease.
3. `NIX_BUILD_CORES`, but only in a real Nix build. The `nix develop` shell
   (and direnv) overwrites `NIX_BUILD_CORES` with its own value, which is the
   CPU count when Nix's `cores` setting is `0`. That value is not used.
4. `min(cores / 2, GiB of available memory, 8)`, and at least 1.

The first line of the build log names the width and where it came from. To
change it, set the variable inside the shell, or export it before you enter
the shell, which leaves it untouched:

```sh
REPRO_BUILD_JOBS=4 nix develop --command just build
```

## Test-helper dependency lists, and hosts that deny ptrace

Some tests run helper binaries from `build/bin` (the Evidence sink
`repro-evidence-sink` and the binary cache `repro-binary-cache`). They
use a helper only when a dependency list written for that very binary
says no source changed since it was built
(`libs/repro_test_support/src/repro_test_support/fresh_binary.nim`).
`scripts/write_helper_deps.sh` writes the list. To see the files the Nim
compiler reads at compile time (`staticRead`, and what a `staticExec`
command reads), it traces the compiler with `strace`, which needs ptrace.
It reads only the `strace -ff -y -xx` format, and it writes no list from a
trace it cannot parse, or from one that does not show the compiler opening
the entry module. The script prints the strace it ran; the dev shell's
pinned one is the one it is tested with.

The list also records what can change how the compiler resolves an
import: the Nim sources, configuration files and subdirectories of every
directory on the compiler's search path and of the checkout root, and the
`nim.cfg`, `config.nims` and `*.nims` files of every directory from the
entry module's up to `/`. So a new subdirectory in the checkout root (a
`tmp/` or `docs/`, say) or a new `nim.cfg` in the workspace directory makes
the tests refuse the helpers until `just build` runs again. The checkout's
tool directories never count: `.nimcache`, `build`, `.git`, `result`,
`.direnv`, `.repro`, `nimcache`, `htmldocs` and `test-logs`. (Inside a
directory an import's later path component is looked up in, those names
count too: a new `pkgx/build/` can shadow `import pkgx/build/util`.) The
helpers are built with `--skipUserCfg`, so your own Nim configuration
(`~/.config/nim`) neither changes them nor makes the tests refuse them,
and with `--noNimblePath`, so a `nimble install` anywhere on the machine
(into `~/.nimble/pkgs2`) does not either: every module a helper imports
comes from this tree and its develop set.

`just build` (`scripts/build_apps.sh`) has two modes:

- `REPRO_BUILD_APPS_HELPER_DEPS=write`, the default on Linux, writes
  each list. If a list cannot be written, the build fails. It names the
  helper and this variable.
- `REPRO_BUILD_APPS_HELPER_DEPS=none` writes no list and removes old
  ones. It is the default on other systems, and the Nix package uses it.

On a host or container that denies ptrace (Yama
`kernel.yama.ptrace_scope` 2 or 3, or a seccomp profile without
`ptrace`), strace cannot run, so `write` mode fails. Build with:

```sh
REPRO_BUILD_APPS_HELPER_DEPS=none just build
```

The tests that run those helpers then refuse them ("has no dependency
list"), because nothing proves they were built from the tree. Run those
tests on a host that allows ptrace. `repro build .#apps` writes the
binary cache's list through a graph edge, and on such a host that edge
fails too.

## Windows Toolchain Pins

`windows/toolchain-versions.env` pins the Windows cold-start toolchain for
both architectures. Unsuffixed keys are the x64 leg; a windows-aarch64 pin
carries `_WIN_ARM64` after its component (`OPENSSL_WIN_ARM64_SHA256`), and
`NIM_VERSION`, `CLINGO_VERSION` and `OPENSSL_VERSION` are shared by both.
`windows/tests/test-toolchain-arch-pins.ps1` checks those rules and the
`Get-ToolchainArchPin` reader; it needs no network and runs under any
PowerShell, including `pwsh` on Linux.

## Windows OpenSSL Download Checks

Run `windows/tests/test-openssl-mirrors.ps1` with PowerShell to exercise
HTTP failures, corrupt and truncated responses, timeout cleanup, and the real
OpenSSL provisioning path against a local HTTP fixture. It also checks reuse
of verified downloads. Run `windows/tests/test-openssl-mirrors-live.ps1`
separately to fetch the pinned archive from the official HTTPS mirrors and
verify checksum rejection. The live check requires network access and fails
when no mirror can supply the pinned bytes.

## Windows Nim Download Checks

`windows/ensure-nim.ps1` fetches the official x64 Nim archive from
nim-lang.org and, when that address cannot supply it, from the `downloads`
release of `nim-lang/website` on GitHub. `NIM_WIN_X64_SHA256` decides for
both; the `.sha256` file beside the archive is a cross-check that refuses a
disagreeing pin but is not required. Run `windows/tests/test-nim-mirrors.ps1`
with PowerShell (`pwsh` on Linux works too) to check the fallback, refusals
of a wrong archive or a disagreeing checksum file, a missing checksum file,
and the bound on a stalled first address, against a local HTTP fixture.

`windows/tests/test-openssl-redirects.ps1` uses an owned local HTTPS server
with an ephemeral certificate. A scoped handler-construction override trusts
only that exact certificate while retaining hostname, validity and chain-error
checks; production uses default system trust, which the test verifies before
and after the override. The fixture requires the built-in CertificateRequest
APIs (.NET Framework 4.7.2+ or current .NET), creates no certificate-store entries,
and installs no packages.

The deadline oracle requires TLS authentication, the exact request, response
headers and body progress from the actual timed transaction. Same-URI controls
that stall before TLS or after headers must fail that oracle even after a prior
successful request. These local controls need no public test service. The live
archive script separately verifies the official ACC HTTPS redirect and pin.

All three checks run in the Windows CI boundary job. Its
`scripts/check_windows_bootstrap_syntax.ps1` gate recursively parses bootstrap
scripts and their tests under Windows PowerShell 5.1. Running the download
checks under PowerShell 7 on Linux or macOS does not qualify Windows PowerShell
5.1 parsing, Windows extraction or native DLL loading.

## Windows HCR Test Environment

Enable the same pinned Python runtime and LLVM compilers used by the Windows
HCR CI job:

```powershell
$env:WINDOWS_DIY_HCR_TESTS = "1"
. ./env.ps1
./scripts/check_windows_python_provisioning.ps1
./scripts/check_windows_llvm_provisioning.ps1
python tests/windows/hx_w0_windows_publication_decision_is_recorded_and_measured.py
```

The opt-in uses the version and archive checksum in
`windows/toolchain-versions.env`, installs only under `WINDOWS_DIY_INSTALL_ROOT`,
and updates only the calling process's environment. It does not install pip,
require administrator access, or change PowerShell execution policies. Without
the opt-in, compiler-only bootstrap is unchanged. LLVM uses the upstream archive
and Windows' built-in `tar.exe`, not a machine-wide installer.

Install Visual Studio's x64 C++ build tools and the Windows SDK's x64 Debugging
Tools for Windows (`cdb.exe`) separately. The opt-in checks those prerequisites
using the HCR drivers' own discovery rules and fails before reporting the
environment ready if any required tool is missing. It does not install MSVC or
the debugger, or convert missing prerequisites into skipped tests. Recheck with
`python scripts/check_windows_hcr_environment.py` after changing installed tools.

## Adding or removing test cases


`scripts/reprobuild-suite-static-case-counts.tsv` records how many test cases
each declared test source contains. When you add or remove a `test "…":`
declaration — or add or remove a test source — refresh it and commit the diff
alongside the change:

```bash
python3 scripts/reprobuild_suite_inventory.py --write-static-case-counts
python3 scripts/reprobuild_suite_inventory.py --write-inventory-sources
```

It needs no built binaries and takes well under a minute. Review what it
writes: a row that **decreases or disappears** means test cases left the
suite, which is the event this file exists to make visible. The check runs in
`tests/unit/test_reprobuild_suite_inventory.py` and names the source and both
numbers when it fails, so there is never a total to reconcile by hand.

Refresh both records: the source inventory also records each source's static
case count. Refresh the source inventory when changing a test's local library
imports too, since it records that dependency list even when no file is added.

## Adding or removing test sources

Enrolling a new test source in `repro_tests.nim` — or renaming or withdrawing
one — also moves
`benchmarks/reports/reprobuild-suite-m0-inventory-sources.json`, the tracked
record of the suite's entry set. Refresh it the same way, and commit the diff
with the change:

```bash
python3 scripts/reprobuild_suite_inventory.py --write-inventory-sources
```

It records, per source: language, owner, output binary, class, classification
reason, static case count, dependency shape and whether the test body reaches
a compiler. Like the case-count baseline, it is a pure source scan — no
compiler, no built binaries, no nix.

It exists as a separate file because the full M0 inventory beside it,
`benchmarks/reports/reprobuild-suite-m0-inventory.json`, cannot be
regenerated without building every test binary: its case counts come from
each built binary's own `--list-json`. That artifact went stale six times, and
every one of the six was an entry-set change — visible to a source scan, but
fixable only by a four-hour build, so nothing gated it. Splitting the document
along that line is what lets the entry set be gated at every push while the
catalog-derived half requires a complete build. `just test` checks the tracked
snapshot; it does not rewrite it before checking. After an intentional suite
change, refresh the full snapshot from a completely built tree:

```bash
python3 scripts/reprobuild_suite_inventory.py
python3 tests/unit/test_reprobuild_suite_inventory.py
```

Review the generated diff, especially lost cases and quarantine membership.
Do not hand-edit catalog counts or regenerate from a partially built tree.
The snapshot records the catalog's OS and CPU. Its built-tree gates compare
every source across Linux x86_64 and Darwin arm64 using the exact named
platform-case ledger, while retaining exact raw comparisons on the recording
host; a platform-conditioned source is never exempted from comparison.

## Adding a test file in a new place

The two refreshes above both answer "has the checked-in description of the
suite gone stale?", and both derive the set they compare from
`repro_tests.nim`. That file is written by `scripts/generate_test_edges.nim`
from a filesystem walk. A test file the walk does not pick up is therefore
outside both of them **by construction** — it is not reported as missing, it
is not reported at all — and because nothing gives it a build edge, nothing
compiles it and nothing runs it either. A green `just lint` says nothing
whatsoever about it.

Two files sat in exactly that state: `apps/repro-harvest-apt/tests/
t_c2_signature.nim` (6 cases) and `recipes/sandbox-tools/
test_sandbox_tools.nim` (12 cases). Both pass. Neither had ever been run by
the suite, because `apps` was not a walked root and the `recipes` rule
accepted only `recipes/packages/source/<pkg>/`.

`scripts/check_suite_case_counts.sh` now also runs

```bash
python3 scripts/reprobuild_suite_inventory.py --check-declared-sources
```

which walks the **tree** rather than `repro_tests.nim`, and fails when a
test-shaped source is in no build edge. Its rule is deliberately wider than
the generator's: a `.nim` file whose stem starts with `t_` or `test_`, living
inside a directory named `tests` (or anywhere under `recipes/`), is a test.
A copy of the generator's own accept predicates could only ever have agreed
with the generator's blind spots.

So when you add a test **in a directory that has never held one**, regenerate
the edge table and commit `repro_tests.nim` with the change:

```bash
nim r scripts/generate_test_edges.nim
```

If the generator runs and still does not pick your file up, the accept
predicates in `scripts/generate_test_edges.nim` are what need widening. That
is the defect — do not work around it by renaming the file out of the gate's
view. A test that needs its own `--path` or `-d:` flag carries it in a
sibling `<test>.nim.cfg`; `TestSpec` has no field for either, and every build
route honours the `.cfg`.

## Test fixtures: one process per case

The suite runner probes every test binary with `--list-json` and then runs each
case in a process of its own (`<binary> --run "<suite>::<test>"`). Every one of
those processes executes the file's module-level code, and none of them sees
what another one did. So:

- **Acquire a fixture lazily, from inside the case that needs it** — not at
  module scope, where the `--list-json` probe and every unrelated case pay for
  it.
- **Release it in the process that acquired it**, with
  `repro_test_support/process_fixtures`: `releaseDirAtProcessExit(path)` for a
  scratch directory (register it before creating the directory),
  `terminateAtProcessExit(pid)` for a daemon you started. Never in a final
  "teardown" case: that case runs in one process and releases only what that
  process acquired, so every other case's fixture is leaked for good.
- **Do not release through an `addExitProc` closure over module globals.**
  Under ORC the compiler destroys every heap-backed global (strings, seqs,
  refs, closures) when the main module's top-level code ends, before any exit
  hook runs; such a closure reads freed memory, usually works, and sometimes
  crashes or silently removes nothing. `process_fixtures` keeps its state
  outside the Nim heap for that reason.

`tests/integration/t_when_each_case_runs_alone_no_fixture_outlives_its_process.nim`
runs files that once had the teardown-as-a-case shape exactly as the runner
does and fails when anything they created survives; add a file there when it
acquires fixtures the gate can attribute (under `$TMPDIR`/`$HOME`, or named
with the pid). `repro_test_support/per_case_runs` is the runner emulation it
uses.

## Test fixtures: the binary-cache route is the test's own

A developer's, release or CI shell is often a binary-cache publisher: it
exports `REPRO_BINARY_CACHE_URL`, an operator keypair
(`REPRO_BINARY_CACHE_KEY_PATH`, `REPRO_BINARY_CACHE_CERT_PATH`) and, for an
apply, `REPRO_APPLY_PUBLISH`. A `repro` that a test starts must not inherit
that role, or it can publish what the test realized into a scratch store to
the shared cache, signed with the operator's key.

- **Importing `repro_test_support` handles it.** Its
  `binary_cache_route` module runs on import. It removes every
  `REPRO_BINARY_CACHE_*` variable, `REPRO_CACHES_CONFIG` and
  `REPRO_APPLY_PUBLISH` from the test process, and sets
  `REPRO_CACHE_DISABLE=1`. The switch is needed as well, because the client
  also reads a `caches.conf` it finds by location, such as the system file.
  Every child that inherits the environment gets the same route.
- **A test that runs the built `repro` must import it**, either
  `repro_test_support` or `repro_test_support/binary_cache_route`.
  `tests/unit/t_tests_that_run_repro_choose_their_binary_cache_route.nim`
  fails and names each test that does not, so the rule also holds when you
  run a test binary by hand. A test that runs another build of `repro`, such
  as a release bundle or a Nix package, imports it too. When it builds the
  child's environment from nothing, it also sets `REPRO_CACHE_DISABLE=1`
  there.
- **`scripts/run_tests.sh` applies the same rule** to the whole suite after
  its build phases (`scripts/lib/test_binary_cache_route.sh`). A standalone
  shell gate that runs `repro` sources that file and calls
  `repro_test_own_binary_cache_route`.
- **A test that runs a cache of its own opts out.** It holds the result of
  `useTestOwnedBinaryCache()` (`let ownCache = useTestOwnedBinaryCache()`)
  while it sets and uses its own variables. The switch comes back when the
  holder goes out of scope. Or it names
  `REPRO_CACHE_DISABLE` empty (or `0`) in the environment it builds for its
  child. All of its cache files live under its scratch root. A test that
  copies the caller's environment into a table calls
  `withoutCallerCacheRoute` on that table.

## Why these refreshes are enforced

Forgetting either refresh used to be somebody else's problem: `just lint` went
red for everyone, and the next branch had to carry the regeneration in order
to land. `scripts/check_suite_case_counts.sh` runs all three checks at four
points, so it cannot get that far:

- as a **pre-push hook**, the `suite-description` hook of the committed
  `.pre-commit-config.yaml`, which entering the Nix dev shell installs
  (`scripts/install-git-hooks.sh`; under a Reprobuild dispatcher it is
  `.git/hooks/pre-push.repro-local`, run before the publication gate).
  `scripts/pre_push_suite_checks.sh` runs it on the **pushed commit**, in the
  dev shell, and the refusal names `just regen-suite-artifacts`. `agents` has
  no CI, so on `agents` this hook is the gate. Until 2026-11-27 the hook was
  declared only in `flake.nix`'s `pre-commit-check`, which is never installed,
  so no push ran it;
- as its own hosted workflow, `.github/workflows/suite-case-counts.yml`, which
  has no concurrency cancellation and so reaches a verdict on every commit;
- as an early step of the CI lint job, ahead of the whole-tree compile;
- inside `just lint`, where the case-count half always ran.

All three are source scans — no compiler, no built binaries, a couple of
minutes on the full tree against the hours a build costs — which is what
makes them affordable at every push.

## Integrating: these artifacts are never merged, only regenerated

The five files that `just regen-suite-artifacts` writes whole —

- `repro_tests.nim`
- `scripts/reprobuild-test-shape-parity.tsv`
- `scripts/reprobuild-suite-static-case-counts.tsv`
- `benchmarks/reports/reprobuild-suite-m0-inventory-sources.json`
- `benchmarks/reports/ct-test-surface-addressability.json`

— are marked `-merge` in `.gitattributes`. When a merge, rebase or cherry-pick
finds that **both** sides moved one of them, git stops with the path unmerged
(`UU`) instead of text-merging it. There is nothing to resolve by hand:

```bash
just regen-suite-artifacts
git add repro_tests.nim scripts/reprobuild-test-shape-parity.tsv \
        scripts/reprobuild-suite-static-case-counts.tsv \
        benchmarks/reports/reprobuild-suite-m0-inventory-sources.json \
        benchmarks/reports/ct-test-surface-addressability.json \
        benchmarks/reports/ct-test-surface-addressability.md
```

Run it in the dev shell, which provides `ct-test`. It also renders the generated
block of `ct-test-surface-addressability.md`. That file is not marked, because
people write the prose around the block. If the prose conflicts, resolve it by
hand first, then regenerate.

Do not pick a side, and do not hand-edit. The content of these files is derived
from the tree (the last one also records which `ct-test` build measured it), so the correct post-merge value is a function of the **merged
tree** — not of the two edits. Taking `--ours`, taking `--theirs` or splicing
the two all produce a document no generator ever emitted, which is why the
gates then fail on whoever branches next rather than on whoever merged.

Nothing has to be installed for this to work. `.gitattributes` is a tracked
file, so every clone and every linked worktree has it; unlike a custom merge
driver, whose `merge.<name>.driver` half lives in the unversioned `.git/config`
and which git silently ignores — no warning, exit 0, ordinary "Auto-merging"
line — in any clone that never registered it.

The mark costs nothing when only one side moved the file, or when both sides
generated identical bytes: git resolves those trivially, as before. It fires
only on the case that was previously silent. Over the 182 two-parent merges in
the last 795 commits before it was added to the first four files, 51 (28%) were that case. In 43 of the
51 every two-sided artifact came out matching neither parent. In the other 8 at
least one artifact came out byte-identical to one parent while its siblings
were blended — the worse shape, because that is how the artifacts come to
contradict each other, and those 8 can be shown wrong from the commit alone:
`repro_tests.nim`, the JSON and the TSV disagree about which test sources
exist, by one to four sources. The rest cannot be settled without regenerating
a historical tree, which is exactly why nothing caught them.

`tests/unit/test_generated_artifact_merge_policy.py` reproduces the silent
failure, asserts the refusal against this repository's own `.gitattributes`,
and derives the protected set from the generators' path constants — so an
artifact these generators gain cannot arrive without a mark.

## Changing the CLI: regenerate the user docs in the same commit

The command tables in `docs/users/content/reference/commands/index.md`, the
`repro health` check table, the installer help and `llms.txt` are rendered from
their sources (the CLI description in
`libs/repro_cli_support/src/repro_cli_support/cli_description.nim`, the health
checks, the installers and the docs front matter) by
`scripts/render_user_docs_generated.py`. A commit that changes one of those
sources runs it and commits the result:

```bash
python3 scripts/render_user_docs_generated.py
```

`just lint` and the docs build run its `--check`, and so does the pre-push
hook above (`scripts/pre_push_suite_checks.sh`), on the pushed commit. Before
the push ran it, a CLI change that skipped the regeneration reached `agents`,
and every later commit was refused by `just lint` until someone else
regenerated the page. When the drift is inherited, regenerate in a
`chore(docs)` commit of its own.

## Pushing to `agents`: which `repro` runs your hooks

The managed pre-commit and pre-push hooks run whichever `repro` they resolve:
`$REPROBUILD_REPRO` when it is set and executable, otherwise the first `repro`
on `PATH`. That binary compiles this repository's own recipe and judges the
siblings, so its revision matters, not just its version string. Four
consequences catch pushers who reach for an older or interim build.

**The engine must be at least as new as the recipe it compiles.** The recipe
in this repository uses the engine's DSL as of the commit you are pushing. A
`repro` built before a DSL change refuses the newer recipe. For example, from
`5f45f0b7ca` the recipe passes a `ToolDependencySite` to `installedPrefix`, and
a `repro` built from `b8837f8f4` cannot compile it. Build the `repro` that runs your hooks from the current `agents` tip, or from the
tree you are pushing.

**A newer engine may speak a newer hook protocol.** The installed hooks embed a
contract token and refuse a `repro` that would generate a different hook body
(`repro hooks: … could not be evaluated`). The non-invasive fix is to point
`REPROBUILD_REPRO` at a build that matches the installed hooks.
`repro hooks ensure --vcs` instead rewrites the hooks under `.git/hooks`, which
every linked worktree of that clone shares. Run it only when you mean to move
every user of that clone to your build's protocol.

**The engine takes io-mon and its libraries from one side.** Since
`4b2f42a565` a recipe compile takes io-mon, nim-stackable-hooks, nim-shm-gset
and nim-cli-spec either all from the project's checkouts or all from the
engine's own copies, and refuses a mix before compiling. When the project's
io-mon is used, the sibling checkouts of those libraries must sit at the
revisions this tree pins (`flake.nix` and `.github/sibling-repos`): they pass
the same pin check as any other sibling, and a mix is refused with both
packages and their origins named. Bring those checkouts to the
pins before pushing; do not move the pins to match a stale checkout.

**GC-root an interim `repro`.** `nix build --no-link` registers no garbage
collector root, and a NixOS host's automatic GC (`min-free`) can delete the
store path while you are still using it. In one observed case it did so within
minutes of the build. Keep it alive for as long as you use it:

```bash
nix build --out-link ~/.cache/repro-interim/<rev> "github:metacraft-labs/reprobuild/<rev>#default"
export REPROBUILD_REPRO=~/.cache/repro-interim/<rev>/bin/repro
```

Remove the link when you are done, and the next collection reclaims the path.

## Nix Dev Shell

`nix develop` activates the compiler and library toolchain. Every input this
flake declares is fetchable without credentials, so entering the shell needs
no overrides and no tokens:

```bash
# Enter the dev shell (equivalently: `nix develop`, from the repo root):
bash scripts/dev-shell.sh
```

If you are adding an input, keep that property.
`tests/unit/t_flake_lock_names_no_private_input.nim` refuses an input whose
repository is not public, and refuses one on a host it has no way to ask —
so an input an outside contributor cannot fetch fails before it reaches a
lock. It does **not** check whether anything reads the input: a source input
nothing consumes still costs every downstream lock a node, and only review
catches that.

The build needs this shell:

- Run the build **from inside** the dev shell. `just build` / `just bootstrap`
  invoked outside it fail early on a vendored header the shell puts on the
  include path (e.g. `cannot open file: bearssl/rand`). When your shell is not
  already activated, use `nix develop --command just build`.
- The **resulting binary does not**. `./build/bin/repro` `dlopen`s `libclingo`
  (the concretizer) at startup and `libzstd` (the binary-cache client) on
  demand, both by bare soname, but `scripts/build_apps.sh` threads their
  directories into the binary's own RPATH at link time, so a bootstrapped
  `repro` runs from any shell — including the far side of an SSH transport,
  where `sshd` does not propagate `LD_LIBRARY_PATH`. If you ever see
  `could not load: libclingo.so`, do **not** paper over it by exporting the
  dev shell's `LD_LIBRARY_PATH`: the binary was linked without that RPATH, and
  `tests/integration/t_repro_runtime_dlopen_without_library_path.nim` is the
  gate that should have caught it.
- The Nix-installed `repro` on `PATH` can lag your checkout. When behavior
  disagrees with the specs, check `repro --version` and prefer `./build/bin/repro`.
