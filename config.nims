import std/[algorithm, os, strutils, compilesettings]
# The sibling-source decision, shared with the engine's recipe compiles
# (`repro_interface_artifacts.bootstrapSiblingPackagePathFlags`). Pure, so
# NimScript can run it; imported by path because no `--path` is set yet.
import "libs/repro_core/src/repro_core/sibling_source_policy"

# A compile for a Windows TARGET on a non-Windows HOST: generate C for
# `--os:windows` from Linux, as scripts/check_portable_engine_closure.sh does.
# In NimScript `std/os` follows the target, so `/` and `parentDir` would build
# `\`-separated paths that the host compiler then cannot open (every
# `--path` below became `libs\<lib>\src`, and the compile died at
# `cannot open file: repro_cli_support`). Joining with the host's separator is
# what every path in this file needs: each one is probed and searched on the
# machine running nim, never on the target. A native compile -- Windows on
# Windows, Linux on Linux -- takes the `std/os` procs unchanged.
when defined(windows) and buildOS != "windows":
  proc `/`(head, tail: string): string =
    os.`/`(head, tail).replace('\\', '/')

  proc parentDir(path: string): string =
    os.parentDir(path).replace('\\', '/')

# The directory holding THIS file, resolved independently of whatever project
# nim happens to be compiling.
#
# `thisDir()` cannot be used for this and the difference is not academic.
# `repro_profile_compile` compiles a profile that lives outside this repo, and
# it makes this config reachable by STAGING a wrapper `config.nims` next to the
# profile which `include`s this file (see `compile.nim`). Under an `include`,
# `thisDir()` reports the INCLUDER's directory — the profile's — while
# `currentSourcePath()` reports this file. Measured during a real profile
# compile:
#
#   thisDir()           -> C:\rt\cspprobe            (the profile's directory)
#   currentSourcePath() -> ...\reprobuild\src\config.nims
#
# So every relative path below is relative to the PROFILE when a profile is
# being compiled, and to this repo the rest of the time. Anything that must
# denote a location in THIS repository has to be anchored here instead.
let reproRepoRoot = currentSourcePath().parentDir()

# The project DSL's in-process evaluation mode (`repro_project_dsl/mode`).
# Without a mode define, `import reprobuild` compiles the thin mode a
# program gets when it imports its project's `repro.nim`; the engine, its
# apps and its tests evaluate recipes in process, so every compile in this
# tree (and every compile that includes this file) selects the full DSL. A
# provider or interface compile also defines its own mode, which wins.
switch("define", "reproEvalMode")

# A compile for another machine. `nim.c` under a zig target defines
# `reproZigTarget=<triple>` (repro_dsl_stdlib/packages/nim). Its image is
# installed elsewhere, as a prefix (Distribution-And-Packaging §5.3), and
# must name no path of this build host:
# * `--filenames:canonical`: the file names Nim plants in messages and
#   stack traces are package-relative, not absolute.
# * `reproInstalledPrefix`: the compiled-in source anchors
#   (`currentSourcePath()` constants such as
#   `repro_core/source_root.CompiledSourceRoot`) are empty, and the image
#   finds its sources through the installed layout beside it, which §5.1
#   already ranks ahead of them.
# * `reproBuiltCCompiler=` (empty): the C compiler this image was built with
#   is a build-host path that means nothing on the target
#   (`repro_core/c_compiler`).
# * No debug-information switch here. Debug info names every source
#   directory, but whether an image has any is the build's `debugInfo`
#   choice, which `nim.c` applies by flags for every target alike: by
#   default none (`-g0` on the compiles and `-Wl,-S` at the link, which also
#   keeps out the DWARF zig compiles into its own start-up objects), and full
#   when the build asks for it (`--variant debugInfo=full`). A link strip
#   here would override that request, and the prefix's assembly strips any
#   debug section an image does carry before the builder-path gate reads it.
# * the vendored blake3 / xxhash (`useSystemHashLibs` below): the dev shell
#   exports REPROBUILD_USE_SYSTEM_HASH_LIBS=1, and what a prefix image links
#   must not depend on the shell it was built from. Under it the providers
#   needed `libblake3.so.0` and `libxxhash.so.0`, which the prefix does not
#   ship (measured 2026-11-03).
# * `--typeHashPathMap`: the Nim fork hashes a type by the absolute path of
#   the file defining it (metacraft-labs/nim 9a49ee3c), so two checkouts of
#   one commit gave the armv7 images different bytes (measured 2026-11-04).
#   The repository hashes as `/reprobuild/` and the workspace around it as
#   `/workspace/`, the maps scripts/build_addon_static.sh uses; the first
#   that matches applies, so the repository comes first. Both are uniform
#   (every file under each root), so no two files collide.
when defined(reproZigTarget):
  switch("typeHashPathMap", reproRepoRoot & "/=/reprobuild/")
  switch("typeHashPathMap", reproRepoRoot.parentDir & "/=/workspace/")
  switch("filenames", "canonical")
  switch("define", "reproInstalledPrefix")
  switch("define", "reproBuiltCCompiler=")

# Every existence probe below goes through these, never through a bare
# `fileExists` / `dirExists`, and every path a probe admits is handed to
# `switch("path", ...)` through `repoPath` too. A bare `fileExists` resolves a
# relative path against the compiler's WORKING DIRECTORY, and a bare relative
# `switch("path", ...)` against the directory of the outermost config file:
# this one, or during a profile compile the wrapper beside the profile (see
# the top of this file) -- so a probe and the switch it guards agreed only for as long as nim
# happened to be started in the repo root, on this repository's own config. Compiles do not have to be: the `apps` edges run in their module's own
# directory (`nim.c(runInSourceDir = true)` in `repro.nim`), and from there a
# cwd-relative probe of `../io-mon/src` looks inside `apps/` and finds
# nothing. Anchoring a relative probe here makes it test exactly the
# directory the switch would add, whatever the working directory. Absolute
# paths are unaffected.
proc repoPath(path: string): string =
  if path.len == 0 or path.isAbsolute: path
  else: reproRepoRoot / path

proc repoFileExists(path: string): bool = fileExists(repoPath(path))

proc repoDirExists(path: string): bool = dirExists(repoPath(path))

switch("styleCheck", "hint")

if defined(windows):
  # Nim's std/openssl loads libssl-<sslVersion>.dll by name. The suffix is the
  # Windows architecture OpenSSL was built for (reprobuild-pm
  # Distribution-And-Packaging.md §7.1, W4): x64 on the x64 leg, arm64 on
  # windows-aarch64, matching windows/toolchain-utils.ps1's
  # Get-WindowsArchRuntimeNames.
  if defined(arm64):
    switch("define", "sslVersion=3-arm64")
  else:
    switch("define", "sslVersion=3-x64")



# M9.R.47.2 — undefine ``nixbuild`` so Nim's ``{.dynlib: <const>.}`` pragma
# does NOT bake an absolute ``/nix/store/<hash>-<pkg>/lib/<lib>.so`` path
# into the binary's ``.rodata`` at compile time.
#
# Background: nixpkgs's Nim ships ``define:nixbuild`` in its ``nim.cfg``
# (line 365 of ``<nim>/nim/config/nim.cfg``).  With ``nixbuild`` active,
# ``stdlib.dynlib.libCandidates`` walks ``NIX_LDFLAGS`` ``-L`` entries +
# ``LD_LIBRARY_PATH`` at COMPILE time and replaces a bare-name candidate
# such as ``libclingo.so`` with its resolved absolute path.  Nim's
# ``cgen.loadDynamicLib`` then emits that absolute path verbatim as a C
# string literal, and ``nimLoadLibrary`` dlopens it at module init.
#
# Once the staged ReproOS rootfs relocates /nix/store -> /repro/store
# (M9.R.46.2), the baked absolute path no longer exists; dlopen fails
# with ENOENT and ``repro hardware probe`` aborts with
# ``could not load: libclingo.so`` (and any other Nim-dynlib library).
# patchelf cannot rewrite ``.rodata``.
#
# Undefining ``nixbuild`` restores Nim's default behaviour:
# ``libCandidates("libclingo.so") -> @["libclingo.so"]`` and the codegen
# emits ``dlopen("libclingo.so", RTLD_NOW)``.  The dynamic loader then
# resolves the soname through DT_RUNPATH (which patchelf rewrites at
# stage time) and ``ld.so.cache`` (M9.R.46.6 forwards its baked path
# via the carve-out symlinks).  See
# ``recipes/reproos-iso/run-evidence/m9r47_phaseA_audit.txt``.
#
# reprobuild does not use the ``nixbuild`` define anywhere else, so the
# undef is a safe one-line guard for every ``nim c`` invocation that
# config.nims governs (i.e. every reprobuild binary built from the repo).
switch("undef", "nixbuild")

# THE ORDER OF ``switch("path", …)`` IN THIS FILE IS THE REVERSE OF THE ORDER
# NIM SEARCHES. ``nimblecmd.addPath`` does ``conf.searchPaths.insert(path, 0)``,
# so every entry is PREPENDED: the LAST ``--path`` added is the FIRST one
# ``rawFindFile`` probes, and the first one added is probed last. A block placed
# at the top of this file therefore ends up at the BACK of the search path,
# where it costs a miss only for the lookups that get all the way down to it.
#
# That is why the RunQuota block is here rather than at the bottom, which is
# where it used to sit. Measured against the cold ``nim c`` of
# ``apps/repro/repro.nim`` at 9a44bf28 (strace -f -e trace=newfstatat, counting
# probes on ``*.nim`` paths): from the bottom of this file its 16 entries
# occupied search indices 0-15 — probed FIRST by every single module lookup —
# and absorbed 19,284 of the 94,968 raw search-path misses (20.3%) while
# resolving 14 modules. Moving the block here moves those entries to the back
# and removes the bulk of that cost with no change to what anything resolves to
# (see the search-order note at the end of this file for how that is checked).
#
# Nothing else about the block changed: these are still RunQuota's libraries,
# resolved from ``$RUNQUOTA_SRC`` or the sibling checkout, and the list still
# mirrors ``runquota``'s own ``libs/`` set.
let runquotaRoot = block:
  let fromEnv = getEnv("RUNQUOTA_SRC")
  if fromEnv.len > 0:
    fromEnv
  else:
    ".." / "runquota"

for libName in [
  "runquota_core",
  "runquota_ladder",
  "runquota_codec",
  "runquota_protocol",
  "runquota_ipc",
  "runquota_client",
  "runquota_process",
  "runquota_exec",
  "runquota_admission",
  "runquota_host",
  "runquota_host_linux",
  "runquota_host_macos",
  "runquota_host_windows",
  "runquota_persistence",
  "runquota_daemon",
  "runquota_cli_support",
  "runquota_partition",
]:
  switch("path", repoPath(runquotaRoot / "libs" / libName / "src"))

# Project-DSL-Composition M6: ``repro.nim`` ``import``s the generated
# ``repro_tests.nim`` (data table of declared test edges) that lives
# alongside it at the repo root. Adding ``.`` to ``--path`` lets
# library-local tests in ``libs/*/tests/`` also import the table for
# the M6 smoke check.
#
# It is ALSO the repository's package-root anchor, and that second role is
# load-bearing in a way the first is not. The compiler renders the source
# location it plants inside `check` / `require` / `expect` / `assert` — and
# therefore inside every test's `--list-json` `bodyHash` — relative to the
# package root, which `canonicalImportAux` finds from the stdlib directories,
# the `--path:` search roots, or the nearest enclosing `.nimble` file. Every
# reprobuild test is compiled as its own main module, so with none of those
# matching the compiler falls back to `projectPath` (the main module's own
# directory) and each location degrades to a bare basename. Nothing errors
# when that happens: the hashes stay stable and the suite keeps passing while
# two same-named test files in different directories quietly become one.
#
# `reprobuild.nimble` at the repo root supplies the same anchor and either one
# alone is sufficient, so this line may look redundant. It is not: it is the
# anchor that survives the `.nimble` file being moved or renamed. Do not
# delete either without reading `tests/unit/test_package_root_anchor.py`,
# which measures the property both of them exist to hold.
switch("path", ".")

# The same anchor, absolute — and the one that actually holds when the project
# being compiled is NOT in this repo.
#
# `.` above resolves against the project, so during a profile compile it points
# at the profile's own directory and every root-level module in this repository
# silently stops resolving. That is not hypothetical: after
# `repro_core/convention_attribution.nim` gained `import lints/ambient_execution`
# — `lints/` being a root-level directory — `nim c` over this tree kept working
# while every COLD profile compile failed with
# `cannot open file: lints/ambient_execution`, taking `repro infra plan`,
# `repro infra apply` and the deploy agent with it. A warm profile cache hid it,
# so it surfaced as "converged for weeks, then stopped accepting new desired
# state".
#
# Keeping both lines is deliberate. `.` is documented above as the package-root
# anchor with a test measuring the property it holds
# (`tests/unit/test_package_root_anchor.py`), so it is not removed on the
# strength of this; and over-inclusion is safe for the reason
# `repro_profile_compile/sources.nim` documents — extra `--path` entries only
# supply modules that would otherwise not resolve, and cannot hijack one that
# already does.
switch("path", reproRepoRoot)

# Test-Edges-And-Parallel-Runner M1: ``repro.nim`` consumes the
# generated ``repro_tests.nim`` whose data entries each become a
# ``buildNimUnittest.build(...)`` call. The build-side typed-tool
# (``ct_test_nim_unittest`` + its ``ct_test_interface`` contract) now
# lives in-tree under ``libs/`` (added via the ``libName`` loop below):
# it depends only on ``repro_project_dsl`` and is the half ``repro.nim``
# imports, so hosting it in-tree removes the reprobuild↔adapter
# dependency cycle that the previous external import closed. Only the
# execution-time ``TestRunner`` adapter (``ct_test_runner_adapter`` - the
# in-process bridge in the ``reprobuild-ct-test-runner`` repo) stays
# external and is resolved from the sibling checkout below.
let ctTestRunnerRoot = block:
  let fromEnv = getEnv("REPRO_CT_TEST_RUNNER_SRC")
  if fromEnv.len > 0:
    fromEnv
  else:
    ".." / "reprobuild-ct-test-runner"
let ctTestRunnerAdapterSrc = ctTestRunnerRoot / "libs" /
  "ct_test_runner_adapter" / "src"
if repoDirExists(ctTestRunnerAdapterSrc):
  switch("path", repoPath(ctTestRunnerAdapterSrc))

# Incremental-Test-Runner: ``ct_incremental_adapter`` is hosted by CodeTracer
# as the std-only process seam for codetracer's canonical incremental engine.
# It reaches the engine by EXECUTING the ``ct`` binary as a subprocess (the
# ``ct test --incremental --watch-decide`` / ``--watch-record`` protocol), NOT
# by compiling the engine in-process.
#
# RESOLUTION ORDER, AND WHY IT IS THIS ORDER:
#
#   1. ``$CODETRACER_SRC`` — a USER override, and only that. Nothing in the
#      flake sets it and nothing in the flake may start setting it: the moment
#      a dev shell, a hook or an installed wrapper seeds it, "unset" stops
#      being a state a developer can be in, and every tier below becomes
#      unreachable.
#   2. ``../codetracer/src`` — the sibling working tree, when it really carries
#      the module. THE LIVE TREE, NOT A COPY OF IT: an edit to the seam in a
#      workspace checkout takes effect on the very next compile, with no shell
#      reload and no input re-materialisation. That is the reason this tier
#      sits above the pin rather than below it.
#   3. ``$CODETRACER_PINNED_SRC`` — the CodeTracer source the flake resolves
#      (``codetracerSrc``: pins/codetracer.json, or the ``codetracer-src``
#      override), seeded by the dev shell, the lint hook, the packaged build
#      and the installed wrappers. Same repository and same file as tier 2, at the
#      pinned revision instead of the working tree. This is what a checkout
#      that is NOT sitting beside CodeTracer compiles, and having it is what
#      stops a directory layout from silently deciding which of two files the
#      build gets.
#   4. the standalone copy shipped in ``reprobuild-ct-test-runner`` — a
#      genuinely different file. Read the note on it below before touching
#      either copy.
#
# The flake exports the pin under its own name for exactly this reason. Naming
# it ``CODETRACER_SRC`` would collapse tiers 1 and 3 into one and make the pin
# beat the sibling everywhere it is set, which is every environment the flake
# builds.
let ctIncrementalSrc = block:
  var found = ""
  for candidate in [getEnv("CODETRACER_SRC"),
                    ".." / "codetracer" / "src",
                    getEnv("CODETRACER_PINNED_SRC")]:
    if candidate.len > 0 and
        repoFileExists(candidate / "ct_incremental_adapter.nim"):
      found = candidate
      break
  found
if ctIncrementalSrc.len > 0:
  switch("path", repoPath(ctIncrementalSrc))
else:
  # Last resort: the standalone copy that ships in the pinned
  # ``reprobuild-ct-test-runner`` source input, for a build that has neither an
  # override, nor a sibling, nor the CodeTracer pin.
  #
  # THIS USED TO BE WHAT THE NIX PACKAGE BUILD COMPILED, AND IT NO LONGER IS.
  # The ``reprobuild`` derivation now seeds ``CODETRACER_PINNED_SRC``, so the
  # packaged build takes tier 3 — the canonical file — like every other build
  # in the flake. What is left down here is the case where even the pin is
  # absent: a checkout compiled outside the flake entirely, with only
  # ``REPRO_CT_TEST_RUNNER_SRC`` or a ``../reprobuild-ct-test-runner`` sibling
  # to go on. THAT MAY WELL BE NOBODY, and if it is, this copy is dead weight
  # and should be deleted rather than kept warm by a comment — but establishing
  # that is a separate change from the one that stopped the layout deciding.
  #
  # The two files are SEMANTICALLY EQUIVALENT, NOT IDENTICAL. They differ in
  # import order, doc comments and statement layout, and they live in separate
  # repositories with separate histories, so nothing mechanically holds them
  # together. A byte-compare would fail today on formatting alone, and a gate
  # that goes red for formatting is a gate that gets switched off; it also could
  # not run where the drift actually bites.
  #
  # So the invariant is a human one, stated here rather than pretended away:
  # CODETRACER OWNS THE SEAM, AND A BEHAVIOUR CHANGE TO IT MUST LAND IN BOTH
  # COPIES, with the ``reprobuild-ct-test-runner`` pin bumped, before anything
  # compiling this copy sees it. The Nim compiler still checks the half that
  # can be checked — a copy that loses an exported symbol fails this compile —
  # but it cannot tell you that the two disagree about what a symbol DOES.
  #
  # Pointing the package build at CodeTracer was previously rejected on a cost
  # that was never measured: "several gigabytes", from the observation that
  # overriding a source input to a local path copies the whole working tree
  # into the store. THAT FIGURE IS ABOUT THE OVERRIDE, NOT ABOUT THE PIN, and
  # the two are two orders of magnitude apart. Measured at the current pin:
  # the pinned CodeTracer source is 25 MB on disk / 47 MiB of store
  # closure, with no dependencies. The multi-gigabyte number is real but
  # belongs to the auto-override — a store copy of a working ``../codetracer``,
  # measured at 6.1 GiB — which only a workspace shell realises, and which such
  # a shell has already realised for ``ctTestTools`` regardless. Tens of
  # megabytes is what tier 3 costs the packaged build, and it buys the
  # canonical file.
  let ctIncrementalFallbackSrc = ctTestRunnerRoot / "libs" /
    "ct_incremental_adapter" / "src"
  if repoDirExists(ctIncrementalFallbackSrc):
    switch("path", repoPath(ctIncrementalFallbackSrc))

# The ``TestRunner`` cross-cutting contract lives in the standalone
# ``reprobuild-test-adapters`` package (Nim package ``repro_test_adapters``)
# so out-of-tree adapter libraries and the reprobuild engine share the types
# without a dependency cycle through the engine. Resolve it from
# ``REPRO_TEST_ADAPTERS_SRC`` (seeded by the flake input in the sandboxed
# package build) or a sibling checkout for local dev shells.
let reproTestAdaptersSrc = block:
  let fromEnv = getEnv("REPRO_TEST_ADAPTERS_SRC")
  if fromEnv.len > 0:
    fromEnv
  else:
    ".." / "reprobuild-test-adapters" / "src"
if repoDirExists(reproTestAdaptersSrc):
  switch("path", repoPath(reproTestAdaptersSrc))

# The test-certificate standard's store, note-framing and two-note merge rules
# live in the standalone ``test-certificates-tools`` package (Nim package
# ``test_certificates``, stdlib-only), which the engine links instead of
# keeping a second implementation of them. Same resolution as the TestRunner
# contract above: ``TEST_CERTIFICATES_TOOLS_SRC`` (seeded from the pinned
# ``test-certificates-tools-src`` flake input by the dev shell and the
# sandboxed package build), else the sibling checkout.
let testCertificatesToolsSrc = block:
  let fromEnv = getEnv("TEST_CERTIFICATES_TOOLS_SRC")
  if fromEnv.len > 0:
    fromEnv
  else:
    ".." / "test-certificates-tools" / "src"
if repoFileExists(testCertificatesToolsSrc / "test_certificates.nim"):
  switch("path", repoPath(testCertificatesToolsSrc))

for libName in [
  # Build-side test typed-tool, moved in-tree (see the ctTestRoot note
  # above): ``ct_test_interface`` is the leaf contract, ``ct_test_nim_unittest``
  # the ``buildNimUnittest`` typed-tool that ``repro.nim`` imports, and
  # ``ct_test_unittest_parallel`` is the test-binary protocol support the
  # shim's own tests and the fixture modules they compile at run time link.
  # Ordinary test sources speak the same protocol through ``std/unittest``,
  # which the codetracer-nim fork carries it in, and do not need this path.
  "ct_test_interface",
  "ct_test_nim_unittest",
  "ct_test_unittest_parallel",
  # ``ct_test_surface``: the reader for CodeTracer's PUBLISHED ``ct test``
  # catalog/provider surface (``ct-test test discover``). It is deliberately
  # not part of the three above: those are how a test BINARY speaks the
  # protocol, while this is how this repository asks the canonical CodeTracer
  # driver what cases the source tree contains. Only tests import it.
  "ct_test_surface",
  # RunQuota-Observation-Store M19: the ``HistoryReporter`` write path.
  # It is NOT part of the three above and must not be: those are linked
  # into test binaries and into ``repro.nim``'s DSL, while this one
  # links the RunQuota client. Only ``tools/test-runner`` imports it.
  "ct_test_history",
  # RunQuota-Observation-Store M20: the SECOND write path into the same
  # generic table, and the query that reads both runners' rows.
  #
  # ``repro_generic_test_recorder`` is deliberately not a mode of
  # ``ct_test_history``: that library declares ``ext_codetracer_test``
  # unconditionally and takes a ``CodetracerTestFacts``, so reusing it
  # would have made the second runner declare a framework it is not. Only
  # ``tools/tap-test-runner`` imports it.
  #
  # ``repro_test_stats`` is likewise NOT hosted inside
  # ``ct_test_history``: putting the framework-neutral query inside
  # CodeTracer's reporter would make every other runner's statistics
  # reachable only by linking CodeTracer's write path — the capture OS-8
  # forbids, by the back door. ``tools/test-runner`` and
  # ``tools/tap-test-runner`` both read through it.
  "repro_generic_test_recorder",
  "repro_test_stats",
  "repro_core",
  "repro_platform",
  # ``repro_diagnostics`` and ``repro_project_dsl_runtime_dll`` are NOT in this
  # list, and the omission is deliberate rather than an oversight — see the note
  # below the loop.
  "repro_cli_support",
  "repro_daemon_core",
  "blake3",
  "xxh3",
  "gxhash",
  "repro_hash",
  # Expected launch measurements and the measurement-manifest schema.
  # Shared by the image build that emits the document and the verifier
  # that consumes it, so it belongs to neither.
  "repro_attest",
  # The daemon over that library: the HTTP surface an attested instance
  # answers a challenge on, its bounds, and the service unit it renders
  # for itself. Kept apart from ``repro_attest`` because it reaches for
  # ``std/net`` and the library above it must stay usable by a verifier
  # that listens on nothing.
  "repro_attest_agent",
  # The other consumer of ``repro_attest``, and deliberately not built on
  # the one above it: the agent sits inside every attested trusted
  # computing base, and a verifier linked into it would be the code that
  # decides whether to trust, shipped inside the thing being trusted.
  "repro_attest_verify",
  "cbor",
  "repro_domain_types",
  "repro_depfile",
  "repro_project_dsl",
  "repro_dsl_stdlib",
  # The canonical recipe import surface (`import reprobuild`,
  # `reprobuild/dsl[/<module>]`, `reprobuild/home`, `reprobuild/system`):
  # thin re-export modules over the two libraries above and `repro_profile`.
  # Exposed through `--path` like every other library -- never through
  # `--import:`, which Nim applies to every module of a compilation.
  "reprobuild",
  "repro_home_intent",
  "repro_system_apply",
  "repro_profile",
  "repro_profile_intent",
  "repro_profile_compile",
  # Windows-Runner-Binary-Cache-Deploy M5: the signed desired-state
  # manifest pull agent (reprobuild-native analog of mcl-deploy-agent).
  "repro_deploy_agent",
  # ReproOS-Remix-Protocol-And-Registry M1: the Remix manifest codec,
  # identities, signatures and lineage.
  "repro_remix",
  "repro_remix_registry",
  # ReproOS-Agent-Harbor-Integration M0: the agent integration host,
  # capabilities, approvals and audit log.
  "repro_agent_protocol",
  # ReproOS-Agent-Harbor-Integration M3: ownership, checkout and the
  # Reprobuild backend of the agent host.
  "repro_agent_backend",
  "repro_home_generations",
  "repro_home_apply",
  "repro_home_rollback",
  # ReproOS-Generations-And-Foreign-Packages B3: system-scope
  # switch / rollback / list / gc / repair primitives. Lifts the
  # home-profile rollback contract into system scope.
  "repro_system_rollback",
  "repro_home_resources",
  # Composable-Resource-Types slice 2: the generic external-provider
  # resource lane (ResourceInstance + provider registry + reconciler).
  "repro_resources",
  "repro_homebrew_adapter",
  "repro_elevation",
  "repro_infra",
  # ReproOS add-on mode: fingerprint, preflight, bootstrap, uninstall and
  # the add-on layer over `repro infra apply` on a distribution-owned host.
  "repro_addon",
  "repro_interface_artifacts",
  "repro_dev_env_artifacts",
  "repro_dev_env_activation",
  "repro_dev_env_engine",
  "repro_tool_profiles",
  # Platform-And-Filesystem-Facts F1/F2: the declared OS and filesystem
  # fact tables (value + citation + observability marker each) and the
  # path -> table-row lookup. Deliberately listed BEFORE the store: the
  # store is a consumer, the facts library depends on nothing in this
  # repository, and it must stay importable without dragging the store
  # (or repro_platform's MSVC dev-env process launcher) in behind it.
  "repro_fs_facts",
  "repro_local_store",
  # M9.R.77.2 — R11 Layer-1 CAS-store facade over ``repro_local_store``
  # (spec: Store-And-Installation-Layout.md §R11 Two-Layer Split).
  # Downstream code that needs only content-addressed put / get /
  # verify / path / gc imports ``repro_cas_store`` so it does not gain
  # access to the Layer-2 prefix / receipt / root / recovery surface.
  "repro_cas_store",
  "repro_store_daemon",
  "repro_launch_plan",
  "repro_runquota",
  "repro_build_engine",
  "repro_provider_runtime",
  "repro_hcr_linkgraph",
  "repro_hcr_linker",
  "repro_hcr_agent",
  "repro_hcr_test",
  "repro_cmake_trycompile",
  "repro_standard_provider_protocol",
  "repro_standard_provider",
  "repro_workspace_vcs",
  "repro_test_support",
  "repro_workspace_manifests",
  "repro_peer_cache",
  # Distributed-Execution M7: the receiver half of remote goals. Snapshot
  # manifests + tree verification + materialization (M1 extends with
  # capture and the worktree pool), and the worker that executes ONLY
  # nodes of a hydrated graph descriptor inside a confined execution lease.
  "repro_workspace_snapshot",
  "repro_distributed_worker",
  # ReproOS-Generations-And-Foreign-Packages A2: binary-cache server
  # library + apps/repro-binary-cache HTTP daemon. Layer-3 substitute
  # plane per Binary-Caches.md; see THREE-LAYER-TAXONOMY.md.
  "repro_binary_cache_server",
  # ReproOS-Generations-And-Foreign-Packages A2.5: binary-cache
  # substitution client + cache-entry-key derivation. The M9.L.4
  # from-source publish action shells out to the client CLI using a
  # hex key derived via ``cache_key.deriveCacheEntryKeyHex``.
  "repro_binary_cache_client",
  # Spec-Implementation M2a: ``repro_solver`` ships the clingo Nim
  # bindings + the high-level Solver/Solution/Constraint placeholder
  # types. M2b-M2e extend it with the ASP encoder; downstream libs
  # import it via ``import repro_solver`` once the encoder is alive.
  "repro_solver",
  # Nimble package catalog NPC-M2: the static `.nimble` reader and the
  # translation of Nimble requirements into the solver's constraint language.
  # Depends on `repro_solver/version_constraints` only (no clingo), so the
  # catalog generator and develop mode can read a `.nimble` without loading
  # the solver.
  "repro_nimble_reader",
  # Nimble package catalog NPC-M3: reading a Nimble index by hash (root, then
  # only the shards a closure touches), the solver-facing candidates with
  # their per-version requirements, and the deterministic index writer. The
  # objects' codec is `repro_domain_types/nimble_index`.
  "repro_nimble_index",
  # Nimble package catalog NPC-M4: the index generator -- the source set
  # reader, the origin egress policy, the fetch (`netFetch`) and pure index
  # edges, origin events and `repro catalog verify`.
  "repro_nimble_generator",
  # Nimble package catalog NPC-M5: the source plane's client -- mirrors, the
  # lockfile-keyed closure index, the `nimble.fetch` (`netFetch`) edges, the
  # confined archive extractor and the local source store.
  "repro_nimble_fetch",
  # Registry crates in the store root: the `cargo.fetch` (`netFetch`) edges
  # derived from `Cargo.lock`, each verifying the `.crate` against the lock's
  # SHA-256 before extracting it into a read-only store prefix. Reuses the
  # Nimble source fetch's confined extractor, mirror client and egress policy.
  "repro_cargo_fetch",
  # Workspace-Manifest-Optional MO-1: the committed solved-graph lock
  # writer/reader (``SolvedGraphLock`` round-trip + the solution<->lock
  # conversions). ``repro_cli_support`` imports it via ``import
  # repro_lock`` for ``repro lock refresh/validate`` and the build-path
  # lock consumption. Separate from the manifest-repo SHA lock
  # (``repro_workspace_manifests/lock_writer.nim``).
  "repro_lock",
  # Named-Lock-Files NLF-M7: declared lock-file NAMES, their doc comments,
  # the designation stack and precedence chain, the `--lock <name>=<path>`
  # binding, and §4.1/§4.6 propagation down the closure. A `std`-only LEAF:
  # the project DSL's macros, the stdlib build context, the CLI and the
  # lock-generation path all depend on it, and a leaf is the only shape all
  # four can take. Deliberately holds no lock IDENTITY type — §6.2 forbids
  # the name from entering a key, and keeping the name library and the
  # identity library disjoint is how that is made structural.
  "repro_lock_files",
  # Named-Lock-Files NLF-M5: lock GENERATION as build-graph edges —
  # metadata-fetch edges upstream, the solve as a rule-generator edge
  # downstream, the lock as its rule-set artifact. A leaf ABOVE both the
  # engine and the solver: the engine must not import the solver (clingo
  # dynlib at module-init, see ``repro_lock/identity.nim``) and the solver
  # must not import the engine, so the path that needs both lives here.
  "repro_lock_gen",
  # Workspace-Manifest-Optional MO-8: self-describing, algorithm-tagged
  # content digests (``<alg>:<digest>`` multihash) + the BLAKE3 own-file
  # NAR-style tree hash. ``repro_lock`` (the committed-lock integrity) and
  # ``repro_cli_support`` (refresh/validate integrity computation) import it
  # via ``import repro_multihash``.
  "repro_multihash",
  # Workspace-Manifest-Optional MO-3: the abstract Lock/Manifest store
  # interface (``LockStore``) + its portable backends (committed-file,
  # git-notes, separate-branch, external-CLI). ``repro_cli_support``
  # imports it via ``import repro_lock_store`` and defines the
  # git-checkout backend (``GitCheckoutLockStore``) on top of the
  # existing byte-identical publish/read procs.
  "repro_lock_store",
  # M5 SELF-HOST: the pin-resolution leaf. Turns a project's committed
  # `reprobuild` LockedDep into the store prefix holding that version's
  # image. Depends on `repro_lock` and the store's PURE naming/hash pair
  # (`repro_local_store/prefix_paths` + `.../realization_hash`) and on
  # nothing else — that is what lets the resolving launcher link it without
  # opening SQLite. `repro_cli_support` imports it for `repro self`, and
  # `apps/repro-trampoline` is the launcher.
  "repro_selfhost",
  # Workspace bundles: create, publish and restore a workspace selection's
  # Nix closure, sources and native store (docs/workspace-bundles.md).
  # ``repro_cli_support`` imports it for `repro bundle`.
  "repro_bundle",
  # Cargo target-directory janitor: records each cargo invocation's live set
  # and deletes stale build units (docs/cargo-gc.md). ``repro_cli_support``
  # imports it for `repro cargo`.
  "repro_cargo_gc",
  # Thin cargo edge: the transparent rustc wrapper, its environment and
  # product discovery from cargo's JSON (docs/cargo-edge.md).
  "repro_cargo_edge",
  # Build-Layout-Analysis-And-Search (BLO-M3): the layout tools' output
  # envelope, git history, churn, closure overlap, rebuild replay and the
  # test-group search. ``repro_cli_support`` imports it for the
  # ``repro graph`` / ``repro stats`` layout views.
  "repro_layout_analysis",
  # Incremental-Test-Runner M0b-3: the former vendored ``repro_ct_incremental``
  # engine copy was DELETED. The ``repro watch --ct-incremental`` decision seam
  # now flows through the engine-free ``ct_incremental_adapter`` (resolved from
  # CodeTracer's ``src`` above) onto codetracer's canonical engine. No
  # reprobuild-side engine library remains.
]:
  switch("path", "libs" / libName / "src")

# TWO LIBRARIES IN ``libs/libraries.txt`` ARE ABSENT FROM THE LOOP ABOVE:
# ``repro_diagnostics`` and ``repro_project_dsl_runtime_dll``. A ``--path`` is
# not free — every entry is probed, and missed, by every module lookup that is
# ordered after it — and these two supply modules that nothing imports by name.
#
# The evidence, re-taken at 9a44bf28 by reading every ``import`` / ``export`` /
# ``include`` / ``from`` line in all 4,837 ``.nim`` and ``.nims`` files in this
# repository and under every directory this file puts on ``--path``:
#
#   * ``repro_diagnostics`` appears in NO import statement anywhere. Its only
#     occurrences outside its own directory are this file, ``libs/libraries.txt``,
#     its own README, and ``scripts/validate-interface-codec-back-compat.ps1``
#     — which builds its OWN ``--path`` list and passes
#     ``libs\repro_diagnostics\src`` on the command line, so it does not depend
#     on this entry either (command-line ``--path`` is processed after the
#     configuration and therefore lands in front of everything below).
#   * ``repro_project_dsl_runtime_dll`` is named only as a FILE PATH — by
#     ``scripts/build_apps.sh``, ``repro.nim``'s graph edge and the suite
#     inventory — never as a module. Its own two modules import each other as
#     SIBLINGS (``repro_project_dsl_runtime_dll.nim`` imports
#     ``repro_project_dsl_runtime_entry``, which sits next to it), and
#     ``findModule`` probes the importing module's own directory before it
#     consults the search path at all, so neither needs this entry.
#
# Both are still built and still linted: ``scripts/check_nim_sources.sh`` runs
# ``nim check libs/<lib>/src/<lib>.nim`` for every row of ``libs/libraries.txt``,
# and each compiles as its own main module, where the same sibling rule applies.
# Checked by running it rather than by reading it — with this file as it now
# stands, ``nim check --define:reproProviderMode libs/<lib>/src/<lib>.nim`` is
# rc 0 for BOTH libraries. That run has to be done by hand today, because the
# script is ``set -euo pipefail`` and aborts at row 5
# (``repro_cli_support``, whose ``import runquota_daemon/host_config`` does not
# resolve against either RunQuota source this host offers), so it never reaches
# row 14.
#
# This was the whole of the "drop the entries that resolve nothing" lever once
# it was re-measured. 34 of the 126 search-path entries resolve nothing for a
# cold ``nim c`` of ``apps/repro/repro.nim`` (counted from the trace as entries
# with zero resolving probes; the figure is attribution-sensitive because
# ``$lib`` and ``$lib/pure`` nest), which is the figure that makes the
# lever look large — but this file is read by EVERY compilation in the
# repository, and all but these two are needed by some other entrypoint, test or
# library. An entry is droppable only if it resolves nothing for ALL of them.
#
# If you add an ``import repro_diagnostics`` or an
# ``import repro_project_dsl_runtime_dll``, put the name back in the list above;
# the failure is a plain ``cannot open file``.

# The sibling probes: what this repository pins for a workspace sibling and
# where that sibling's checkout stands against it. Shared by the io-mon block
# below and `addSiblingFirstPackagePath`; the DECISION is
# `chooseSiblingSource`, which the engine's recipe compiles also ask.
proc siblingCheckout(sibling: string): string =
  ## The checkout a sibling package path lies in: ``../nim-shm-gset/src`` is
  ## in ``../nim-shm-gset``; a package rooted at its checkout
  ## (``../nim-confutils``) is its own.
  if sibling.extractFilename() == "src": sibling.parentDir() else: sibling

var flakeLockPinsRead = false
var flakeLockPins: seq[FlakeLockPin]
  ## `flake.lock`'s direct pins, read at most once per load of this file and
  ## only when a sibling's pin is asked for (`pinnedSiblingRevision`).

proc pinnedSiblingRevision(sibling: string): string =
  ## The revision this repository pins for `sibling`, keyed by the sibling
  ## directory's name: its `deps` entry in the committed `repro.lock`, else a
  ## direct input of `flake.lock` fetching that repository, else a
  ## `name=<sha>` / `name!=<sha>` line of `.github/sibling-repos`. The reading
  ## is `pinnedSiblingRevisionIn`, shared with the engine's recipe compiles so
  ## the two cannot disagree about the pin. "" when none pins it.
  let lockPath = repoPath("repro.lock")
  let pinsPath = repoPath(".github" / "sibling-repos")
  if not flakeLockPinsRead:
    flakeLockPinsRead = true
    let flakeLockPath = repoPath("flake.lock")
    if fileExists(flakeLockPath):
      flakeLockPins = flakeLockDirectPins(readFile(flakeLockPath))
  pinnedSiblingRevisionIn(
    if fileExists(lockPath): readFile(lockPath) else: "",
    flakeLockPins,
    if fileExists(pinsPath): readFile(pinsPath) else: "",
    siblingCheckout(sibling).extractFilename())

# `RepositorySelectingGitVariables` comes from the shared module: the
# engine's sibling probe clears the same variables.

proc siblingGit(sibling: string; args: string): tuple[output: string; exitCode: int] =
  ## `gorgeEx` runs relative to the script's directory, not the process's, so
  ## the sibling's checkout is named absolutely.
  ##
  ## A git hook exports the variables that select THIS repository
  ## (`GIT_DIR`, `GIT_INDEX_FILE`, ...), and `git -C` does not override
  ## them: under the pre-commit `just lint`, `rev-parse HEAD` answered
  ## reprobuild's own HEAD for every sibling, and `merge-base` looked for
  ## the sibling's pinned commit in reprobuild's object store, where a
  ## partial clone lazily fetched it from the shared pool for minutes per
  ## sibling (measured 2026-11-18). They are cleared for the probe and
  ## restored after it. `GIT_NO_LAZY_FETCH=1`: a probe never fetches; a pin
  ## the sibling does not have locally is a sibling that is not ahead of it.
  var saved: seq[(string, string)] = @[]
  for name in RepositorySelectingGitVariables:
    if existsEnv(name):
      saved.add((name, getEnv(name)))
      delEnv(name)
  let hadNoLazyFetch = existsEnv("GIT_NO_LAZY_FETCH")
  let noLazyFetch = getEnv("GIT_NO_LAZY_FETCH")
  putEnv("GIT_NO_LAZY_FETCH", "1")
  result = gorgeEx("git -C " & quoteShell(repoPath(siblingCheckout(sibling))) &
    " " & args)
  if hadNoLazyFetch: putEnv("GIT_NO_LAZY_FETCH", noLazyFetch)
  else: delEnv("GIT_NO_LAZY_FETCH")
  for (name, value) in saved:
    putEnv(name, value)

proc observeSibling(sibling: string; envPinPresent: bool;
    policy: SiblingPolicy; blind: var bool): SiblingObservation =
  ## What `chooseSiblingSource` needs to know about `sibling`, by the three
  ## git questions the engine's `observeSiblingCheckout` asks. Asked only
  ## when the answer can matter: never under `sibling`, and only when there
  ## is a pin to compare with.
  ##
  ## ``blind`` is set when this evaluation cannot run git at all: `nim
  ## check` and nimsuggest answer every `gorgeEx` with ("", 0), and a `git
  ## rev-parse HEAD` that succeeds with no output is that answer, never
  ## git's. The observation is then "cannot tell", which keeps the sibling;
  ## the caller says so (`noteUnjudgedSibling`) unless the siblings were
  ## judged for it (`SiblingJudgedEnvVar`).
  blind = false
  result = SiblingObservation(siblingPresent: true,
    envPinPresent: envPinPresent)
  if policy == spSibling:
    return
  result.pin = pinnedSiblingRevision(sibling)
  if result.pin.len == 0:
    return
  let head = siblingGit(sibling, "rev-parse HEAD")
  if head.exitCode == 0 and head.output.strip().len == 0:
    blind = true
    return
  let dirty = siblingGit(sibling, "status --porcelain --untracked-files=no")
  if head.exitCode == 0:
    result.headRev = head.output.strip()
  if dirty.exitCode == 0:
    result.dirtyKnown = true
    result.dirty = dirty.output.strip().len > 0
  if result.headRev.len >= 12:
    result.atOrAhead = siblingGit(sibling,
      "merge-base --is-ancestor --end-of-options " & result.pin &
      " HEAD").exitCode == 0
    if not result.atOrAhead:
      # Not `<pin>^{commit}`: `^` is cmd.exe's escape character.
      result.pinMissing = siblingGit(sibling,
        "cat-file -e --end-of-options " & result.pin).exitCode != 0

proc siblingHeadFromFiles(sibling: string): string =
  ## The sibling's HEAD read from its files, for an evaluation that cannot
  ## run git. Covers a `.git` directory, a `.git` file naming the real one
  ## (`gitdir:`, a linked worktree or a submodule), a detached HEAD, a loose
  ## ref, a ref in the common directory of a linked worktree, and
  ## `packed-refs` -- the layout gitrepository-layout(5) documents
  ## (https://git-scm.com/docs/gitrepository-layout). "" for anything else
  ## (a reftable repository among them).
  let checkout = repoPath(siblingCheckout(sibling))
  var gitDir = checkout / ".git"
  if fileExists(gitDir):
    let text = readFile(gitDir).strip()
    if not text.startsWith("gitdir:"):
      return ""
    gitDir = text["gitdir:".len .. ^1].strip()
    if not gitDir.isAbsolute:
      gitDir = checkout / gitDir
  if not fileExists(gitDir / "HEAD"):
    return ""
  let head = readFile(gitDir / "HEAD").strip()
  if not head.startsWith("ref:"):
    return head
  let refName = head["ref:".len .. ^1].strip()
  var commonDir = gitDir
  if fileExists(gitDir / "commondir"):
    let common = readFile(gitDir / "commondir").strip()
    commonDir = if common.isAbsolute: common else: gitDir / common
  for dir in [gitDir, commonDir]:
    if fileExists(dir / refName):
      return readFile(dir / refName).strip()
  if fileExists(commonDir / "packed-refs"):
    for line in readFile(commonDir / "packed-refs").splitLines():
      let fields = line.strip().split(' ')
      if fields.len == 2 and fields[1] == refName:
        return fields[0]
  ""

proc siblingsJudgedByCaller(): bool =
  ## The caller evaluated this file where git runs, printed its verdicts and
  ## handed the `pin` ones on in `$REPRO_SIBLING_PINNED`
  ## (`scripts/check_nim_sources.sh`): this evaluation repeats none of it.
  getEnv(SiblingJudgedEnvVar) == "1"

proc recordSiblingVerdict(kind: SiblingVerdictKind; envName, message: string) =
  ## Appends a verdict for the caller that asked for them
  ## (`$REPRO_SIBLING_VERDICTS_OUT`, `formatSiblingVerdict`).
  let path = getEnv(SiblingVerdictsOutEnvVar)
  if path.len == 0:
    return
  let previous = if fileExists(path): readFile(path) else: ""
  writeFile(path, previous & formatSiblingVerdict(kind, envName, message))

proc reportSiblingVerdict(kind: SiblingVerdictKind; envName, message: string) =
  ## Says a sibling was not compiled as it is, here, and hands the verdict
  ## to a caller that asked for it.
  if not siblingsJudgedByCaller():
    echo message
  recordSiblingVerdict(kind, envName, message)

proc noteUnjudgedSibling(sibling, envName: string; obs: SiblingObservation) =
  ## An evaluation that cannot run git compiles against `sibling` without
  ## judging it (`observeSibling`), and says so, unless the caller judged
  ## it or the sibling's HEAD, read from its files, is the pin itself.
  ## Without this, `nim check` compiled a stale sibling the `nim c` of the
  ## same shell would have replaced with the pin, and failed on `undeclared
  ## identifier` with nothing naming the sibling.
  if siblingsJudgedByCaller() or obs.pin.len == 0:
    return
  let head = siblingHeadFromFiles(sibling)
  if head.len >= 12 and (head.startsWith(obs.pin) or obs.pin.startsWith(head)):
    return
  echo "config.nims: compiling against the sibling " & sibling &
    (if head.len > 0: " (at " & shortRevision(head) & ")" else: "") &
    " without judging it against the revision " & shortRevision(obs.pin) &
    " this repository pins: this evaluation (`nim check`, nimsuggest) " &
    "cannot run git, so it cannot tell a stale sibling from one ahead of " &
    "the pin, and `nim c` may compile a different tree. " &
    "scripts/check_nim_sources.sh (`just lint`) judges the siblings before " &
    "its sweep; `nim dump` here prints the verdict; " & SiblingPolicyEnvVar &
    "=pin (with " & envName & " naming a tree of the pin) or =sibling " &
    "decides it"

proc judgeFallbackSibling(sibling, envName: string) =
  ## A `$<PKG>_SRC`-first package that falls back to its workspace sibling
  ## (io-mon, nim-stackable-hooks) keeps that order, but the sibling it
  ## lands on is judged against the pin as a sibling-first package's is
  ## (`chooseSiblingSource`; Unified-Locking-And-Hooks.md §13.5), and a
  ## stale one is said.
  let policy = parseSiblingPolicy(getEnv(SiblingPolicyEnvVar))
  var blind = false
  let obs = observeSibling(sibling, envPinPresent = false, policy, blind)
  let choice = chooseSiblingSource(policy, obs)
  if choice.kind == sskStaleSibling:
    reportSiblingVerdict(svkStale, envName,
      "config.nims: compiling against the sibling " & sibling & " (" &
        choice.why & "), because $" & envName & " names no pinned tree; " &
        "check the sibling out at the pin, or set " & envName & " to a " &
        "tree of it (the development shell exports it)")
  elif blind:
    noteUnjudgedSibling(sibling, envName, obs)

# Incremental-Test-Runner M7: reprobuild's build engine consumes the shared
# ``io-mon`` filesystem-monitoring library instead of its own former
# ``repro_monitor_depfile`` / ``repro_monitor_shim`` / ``repro_monitor_hooks``
# io-monitor stack (now deleted). io-mon is a byte-identical wire-format + ABI
# relocation of that stack onto ``nim-stackable-hooks``; the depfile API
# (``MonitorDepFile`` / ``readMonitorDepFile`` / ``MonitorRecord`` / the
# ``mr*`` / ``mo*`` / ``mc*`` enums / ``MonitorDepFileReaderError`` / the
# monitor driver + ``findShimLibrary``) is re-exported under the same
# names from ``import io_mon`` (and the shim/hooks runtime under
# ``io_mon/shim`` / ``io_mon/hooks``), so the consumers swapped their imports
# only — no logic changed. The package's Nim name is ``io_mon`` with srcDir
# ``src``; resolve the sibling checkout by path like every other workspace
# Nim sibling. Prefer ``$IO_MON_SRC``, then the sibling checkout.
#
# io-mon is NOT sibling-first (`addSiblingFirstPackagePath`): `$IO_MON_SRC`
# keeps winning, as it always has. But when the sibling is what this file
# falls to, it is judged against the pin the way a sibling-first package is
# (`chooseSiblingSource`; Unified-Locking-And-Hooks.md §13.5), and a stale one
# is said: a sibling far behind the pinned io-mon otherwise fails a compile
# tens of modules later on an `undeclared routine` that names neither
# checkout (measured 2026-11-21: an io-mon sibling 94 commits behind the pin
# supplied `io_mon/types` while the pinned tree supplied the module that
# re-exports from it, so one library came from two revisions). The engine's
# recipe compiles
# refuse in that state, or use the root a packaged engine was built with
# (`repro_interface_artifacts.pinCheckedSiblingRoot`).
let ioMonSrc = block:
  let fromEnv = getEnv("IO_MON_SRC")
  if fromEnv.len > 0 and repoFileExists(fromEnv / "io_mon.nim"):
    fromEnv
  elif fromEnv.len > 0 and repoFileExists(fromEnv / "src" / "io_mon.nim"):
    fromEnv / "src"
  else:
    ".." / "io-mon" / "src"
if repoFileExists(ioMonSrc / "io_mon.nim"):
  if ioMonSrc == ".." / "io-mon" / "src":
    judgeFallbackSibling(ioMonSrc, "IO_MON_SRC")
  switch("path", repoPath(ioMonSrc))

proc nixDevShellSourcePath(envName, marker: string): string =
  when defined(windows):
    ""
  else:
    if not repoFileExists("flake.nix"):
      return ""
    let systemResult =
      gorgeEx("nix eval --raw --impure --expr 'builtins.currentSystem' 2>/dev/null")
    if systemResult.exitCode != 0:
      return ""
    let system = systemResult.output.strip()
    if system.len == 0:
      return ""
    # `cd` first: `.#` names the flake in the working directory, and the
    # `flake.nix` probe above is anchored at the repo root (see `repoPath`).
    let valueResult = gorgeEx(
      "cd " & quoteShell(reproRepoRoot) & " && " &
      "nix eval --raw '.#devShells." & system & ".default." & envName &
      "' 2>/dev/null")
    if valueResult.exitCode != 0:
      return ""
    let candidate = valueResult.output.strip()
    if candidate.len > 0 and repoFileExists(candidate / marker):
      return candidate
    ""

proc reportUnresolvedPackagePath(envName: string;
                                 candidates: openArray[string];
                                 marker: string; envPath: string;
                                 useDevShellFallback, optional: bool) =
  ## Say, HERE, that a package got no ``--path``.
  ##
  ## Staying silent is not free. The ``--path`` is simply not added and the
  ## first symptom is ``Error: cannot open file: <some/module>`` tens of
  ## modules later, in a message that names neither this file, nor the
  ## environment variable that would have fixed it, nor the development
  ## shell that sets it. A reader of that message concludes the dependency
  ## is missing from the workspace, and the conclusion is wrong often
  ## enough to have cost real time. Name the package, the variable, every
  ## directory tried, the marker file wanted, and the remedy.
  ##
  ## WHY THIS WARNS AND DOES NOT STOP, which is not the obvious choice and
  ## was not the first one. A configuration file cannot know whether an
  ## unresolved package is needed by the particular compilation about to
  ## happen — Nim's ``--path`` is lazy, and a path nothing imports costs
  ## nothing. The first version of this proc ended in ``quit(1)``, and it
  ## broke a real and very common path: the engine's project-interface
  ## extraction runs ``nim c`` against a STORE COPY of this repository
  ## where none of the vendored ``libs/`` trees are present, supplies its
  ## own ``--path`` flags instead, and compiles perfectly well with a
  ## dozen packages unresolved here. Refusing there turned a working build
  ## into a failure. So: say it, name everything, and let the compilation
  ## proceed to fail on its own terms if the package really was wanted.
  ## The value being delivered is that the operator sees this message
  ## ABOVE the ``cannot open file`` one, not that the build stops.
  var report = "\n" & (if optional: "note" else: "warning") &
    ": config.nims added no --path for " & envName & "\n" &
    "  wanted a directory containing: " & marker & "\n" &
    "  $" & envName & ": " &
    (if envPath.len == 0: "unset"
     elif repoDirExists(envPath): "set to " & envPath & ", which has no " & marker
     else: "set to " & envPath & ", which does not exist") & "\n"
  if candidates.len == 0:
    report.add "  candidate directories: none are declared for this package\n"
  else:
    for candidate in candidates:
      report.add "  candidate directory: " & candidate & " -- " &
        (if repoDirExists(candidate): "exists, but has no " & marker
         else: "does not exist") & "\n"
  if useDevShellFallback:
    report.add "  development-shell fallback: consulted, no match\n"
  report.add "  fix: build from inside the development shell " &
    "(`direnv exec . <command>`, or `nix develop`), which exports " &
    envName & "; or set " & envName &
    " to a directory containing " & marker & "\n"
  report.add "  the build CONTINUES without it: this file cannot tell " &
    "whether the compilation about to run needs the package, and at least " &
    "one that does not (the engine's interface extraction) compiles " &
    "fine with it absent. If it IS needed, the next error will be " &
    "`cannot open file` -- and this message is the answer to it.\n"
  if optional:
    report.add "  this package is declared optional, so its absence is " &
      "expected in checkouts that do not carry the sibling\n"
  echo report

proc addPackagePath(envName: string; candidates: openArray[string];
                    marker: string; useDevShellFallback = false;
                    optional = false) =
  ## ``optional = true`` says a checkout is EXPECTED to be able to lack this
  ## package, so its report reads as a note rather than a warning. It is for
  ## packages whose absence the tree already tolerates -- today only
  ## ``GOSTI_SRC``, which ``config.nims`` itself guards with
  ## ``gostiAvailable`` further down, and which no Nix execution surface
  ## exports. The distinction is about how surprising the absence is, not
  ## about whether the build proceeds: see ``reportUnresolvedPackagePath``
  ## for why nothing here refuses.
  let envPath = getEnv(envName)
  # The switch takes the path its probe tested (`repoPath`): included from a
  # profile's wrapper config, a bare relative switch resolves against the
  # profile's directory (see the top of this file), not this repository.
  if envPath.len > 0 and repoFileExists(envPath / marker):
    switch("path", repoPath(envPath))
    return
  for candidate in candidates:
    if repoFileExists(candidate / marker):
      switch("path", repoPath(candidate))
      return
  if useDevShellFallback:
    let flakePath = nixDevShellSourcePath(envName, marker)
    if flakePath.len > 0:
      switch("path", flakePath)
      return
  reportUnresolvedPackagePath(envName, candidates, marker, envPath,
                              useDevShellFallback, optional)

# M2 dev-env artifacts use status-im/nim-ssz-serialization for their canonical
# payload. Prefer explicit checkouts, then workspace siblings, then local
# vendored copies if present.
addPackagePath("FASTSTREAMS_SRC", [
  "libs" / "nim-faststreams" / "src",
  ".." / "codetracer" / "libs" / "nim-faststreams",
  ".." / "nim-faststreams",
], "faststreams" / "inputs.nim")
addPackagePath("NIM_STEW_SRC", [
  "libs" / "nim-stew" / "src",
  ".." / "codetracer" / "libs" / "nim-stew",
  ".." / "nim-stew",
], "stew" / "objects.nim")
addPackagePath("NIM_SERIALIZATION_SRC", [
  "libs" / "nim-serialization" / "src",
  ".." / "codetracer" / "libs" / "nim-serialization",
  ".." / "nim-serialization",
], "serialization" / "case_objects.nim")
addPackagePath("NIM_JSON_SERIALIZATION_SRC", [
  "libs" / "nim-json-serialization" / "src",
  ".." / "codetracer" / "libs" / "nim-json-serialization",
  ".." / "nim-json-serialization",
], "json_serialization.nim")
addPackagePath("NIM_TOML_SERIALIZATION_SRC", [
  "libs" / "nim-toml-serialization" / "src",
  ".." / "codetracer" / "libs" / "nim-toml-serialization",
  ".." / "nim-toml-serialization",
], "toml_serialization.nim")
addPackagePath("SSZ_SERIALIZATION_SRC", [
  "libs" / "nim-ssz-serialization" / "src",
  ".." / "nim-ssz-serialization",
], "ssz_serialization.nim")
addPackagePath("NIMCRYPTO_SRC", [
  # Vendored source-only slice (cheatfate/nimcrypto @ 423ea4f / v0.7.3).
  # Listed first so reprobuild is self-contained: the recipe-compile no
  # longer depends on a consumer's sibling `nimcrypto` checkout. The
  # package entry module is `nimcrypto.nim` at the repo root with
  # submodules under `nimcrypto/`, so the dir itself is the --path root.
  # Marker is `nimcrypto/hash.nim`.
  "libs" / "nimcrypto",
  ".." / "codetracer" / "libs" / "nimcrypto",
  ".." / "nimcrypto",
], "nimcrypto" / "hash.nim")
# Peer-Cache-BearSSL M0: status-im/nim-bearssl. The package's entry module is
# `bearssl.nim` at the repo root with submodules under `bearssl/`, so the repo
# root itself is the path we want on --path.
#
# The MARKER is `bearssl/abi/consttypes.nim`, not that root file. `bearssl.nim`
# is present in every revision ever published, including ones predating the
# `bearssl/abi/` module tree `repro_deploy_agent` imports, so a probe testing
# only for it accepts a checkout that cannot satisfy the import and the build
# dies tens of modules later on `cannot open file: bearssl/abi/consttypes`.
# Probing for the module makes this check reject exactly what the compiler
# would reject. `repro.nim` (via `repro_dsl_stdlib/source_only_packages`),
# `scripts/source_paths.sh` and `scripts/release/stage_release_sources.sh`
# spell the same string for the same reason.
addPackagePath("BEARSSL_SRC", [
  ".." / "nim-bearssl",
  "libs" / "nim-bearssl",
], "bearssl/abi/consttypes.nim", useDevShellFallback = true)
addPackagePath("RESULTS_SRC", [
  "libs" / "results" / "src",
], "results.nim")
addPackagePath("STINT_SRC", [
  "libs" / "stint" / "src",
], "stint.nim")

# The monitor shim's hook chain is implemented on top of
# ``metacraft-labs/nim-stackable-hooks`` (the framework portion that
# the spec at MCR-OS-Interposition.status.org §M0 describes as the
# Nim port of agent-harbor's stackable-hooks Rust library). Since
# Incremental-Test-Runner M7, the shim itself lives in the ``io-mon``
# sibling (``io_mon/shim`` + ``io_mon/hooks``), but reprobuild's monitor
# TESTS still compile io-mon's hooks runtime, which imports ``stackable_hooks``
# — so the framework path is still resolved here. Prefer an explicit
# STACKABLE_HOOKS_SRC, then the sibling-repo checkout, which is judged
# against the pin when it is what this file falls to, as io-mon's is.
block:
  let stackableHooksSibling = ".." / "nim-stackable-hooks" / "src"
  let fromEnv = getEnv("STACKABLE_HOOKS_SRC")
  if not (fromEnv.len > 0 and
      repoFileExists(fromEnv / "stackable_hooks.nim")) and
      repoFileExists(stackableHooksSibling / "stackable_hooks.nim"):
    judgeFallbackSibling(stackableHooksSibling, "STACKABLE_HOOKS_SRC")
addPackagePath("STACKABLE_HOOKS_SRC", [
  ".." / "nim-stackable-hooks" / "src",
], "stackable_hooks.nim")

# io-mon LOSSLESS M1: the io-mon sibling's dependency capture sits on
# nim-shm-gset (``shm_gset/transport``), and so does reprobuild's action cache
# (``libs/repro_local_store/src/repro_local_store/action_index.nim``), for a
# different purpose and under a different key discipline. Because config.nims
# compiles whichever io-mon the block above selected — $IO_MON_SRC when it is set (the usual case
# in CI and the sandboxed package build, where the flake exports it), and the
# ``../io-mon`` sibling only as the fallback when it is not —
# nim-shm-gset MUST resolve to its co-developed sibling too — otherwise a newer
# io-mon is compiled against an older or missing nim-shm-gset, which is exactly
# the version skew that breaks the build. It keeps its own sibling-first
# policy, then the env pin ($SHM_GSET_SRC), then the devshell fallback.
proc addSiblingFirstPackagePath(sibling, envName, marker: string) =
  ## Sibling-first, but never silently against an explicit pin.
  ##
  ## A workspace checkout at `../<name>/src` is what a developer edits, so it
  ## wins -- EXCEPT when `$<envName>` names another tree and the sibling is
  ## BEHIND the revision this repository pins for it (`pinnedSiblingRevision`)
  ## (neither at that revision, nor ahead of it, nor carrying local changes).
  ## Such a sibling is stale, not a work in progress, and letting it win
  ## discards the pin without a trace: at b761df51f a cross build whose
  ## `SHM_GSET_SRC` named the pinned nim-shm-gset 6333cc9 compiled the engine
  ## against the sibling at fb981c7 instead, so the installed engine lacked the
  ## fix the pin carried and still died with SIGBUS on a full tmpfs. The shim,
  ## whose builder honours the variable, had it. The two images disagreed about
  ## which nim-shm-gset they were, and nothing said so.
  ##
  ## So: sibling at/ahead-of/dirty-against the pin -> sibling (the developer's
  ## intent); sibling behind the pin while an env pin is set -> the env pin,
  ## announced; no pin known or no git -> sibling, as before. An evaluation
  ## that cannot run git at all (`nim check`, nimsuggest) follows the
  ## verdicts its caller judged for it (`$REPRO_SIBLING_PINNED`,
  ## `$REPRO_SIBLING_JUDGED`), and otherwise says it could not judge
  ## (`noteUnjudgedSibling`).
  ## `REPRO_SIBLING_POLICY=sibling|pin` forces either choice.
  ##
  ## The DECISION is `chooseSiblingSource`, shared with the engine's recipe
  ## compiles (the pre-push gate's interface extraction among them), so a
  ## push is judged against the sources this file selects. This proc only
  ## observes, with `gorgeEx`, and switches.
  if repoFileExists(sibling / marker):
    let envPath = getEnv(envName)
    let envPinPresent = envPath.len > 0 and
      repoFileExists(envPath / marker) and
      normalizedPath(repoPath(envPath)) != normalizedPath(repoPath(sibling))
    let policy = siblingPolicyFor(envName, getEnv(SiblingPolicyEnvVar),
      getEnv(SiblingPinnedPackagesEnvVar))
    var blind = false
    let obs = observeSibling(sibling, envPinPresent, policy, blind)
    let choice = chooseSiblingSource(policy, obs)
    case choice.kind
    of sskEnvPin:
      reportSiblingVerdict(svkPin, envName,
        "config.nims: using $" & envName & "=" & envPath &
          " instead of the sibling " & sibling & " (" & choice.why &
          "); set REPRO_SIBLING_POLICY=sibling to force the sibling")
      switch("path", repoPath(envPath))
    of sskStaleSibling:
      # Compiled against all the same: this file never stops a compile (see
      # `reportUnresolvedPackagePath`). The engine's recipe compiles refuse in
      # this state; here it is said, so a compile error that follows has its
      # explanation above it.
      reportSiblingVerdict(svkStale, envName,
        "config.nims: compiling against the sibling " & sibling & " (" &
          choice.why & "), because $" & envName & " names no pinned tree; " &
          "check the sibling out at the pin, or set " & envName &
          " to a tree of it (the development shell exports it)")
      switch("path", repoPath(sibling))
    of sskSibling, sskAbsent:
      if blind:
        noteUnjudgedSibling(sibling, envName, obs)
      # Anchored as in `addPackagePath`: the probe above tested this path.
      switch("path", repoPath(sibling))
    return
  addPackagePath(envName, [], marker, useDevShellFallback = true)

addSiblingFirstPackagePath(".." / "nim-shm-gset" / "src", "SHM_GSET_SRC",
  "shm_gset.nim")
# clispec: the ``cli:`` description language and its typed CLI model, which
# ``repro_project_dsl`` builds every ``executable … cli:`` block on (and so
# every recipe and provider compile imports). Developed side by side with this
# repository, so the same sibling-first policy as nim-shm-gset applies:
# the ``../nim-cli-spec`` checkout, else the ``$CLI_SPEC_SRC`` pin.
addSiblingFirstPackagePath(".." / "nim-cli-spec" / "src", "CLI_SPEC_SRC",
  "clispec.nim")
# entrypoints: the declarative description of a program's entry points. A leaf
# library (standard library only), rooted at its ``src/``. Same sibling-first
# policy: the ``../nim-entrypoints`` checkout, else the ``$ENTRYPOINTS_SRC`` pin.
addSiblingFirstPackagePath(".." / "nim-entrypoints" / "src", "ENTRYPOINTS_SRC",
  "entrypoints.nim")
# exec_protocols: the Executable Protocol Note's writer, registry, reader and
# protocol ids (https://github.com/metacraft-labs/nim-exec-protocols). A leaf
# library (standard library only), rooted at its ``src/``. entrypoints and
# clispec import it, ``ct_test_nim_unittest`` reads a test binary's note with
# its reader (``runPerTest``), and two tests read notes with it too. Same
# sibling-first policy: the ``../nim-exec-protocols`` checkout, else the
# ``$EXEC_PROTOCOLS_SRC`` pin.
addSiblingFirstPackagePath(".." / "nim-exec-protocols" / "src",
  "EXEC_PROTOCOLS_SRC", "exec_protocols.nim")
# confutils (the metacraft-labs fork): ``confutils/clispec_config`` is how
# repro's own command line is instantiated from its clispec description
# (``repro_cli_support/cli_program``). The package is rooted at the checkout
# (no ``src/``). Two of its modules are imported: the clispec bridge, and
# ``confutils/layers/toml_source``, the TOML adapter the configuration
# writers validate a whole file through
# (``repro_dsl_stdlib/generated_config/described``), which needs
# ``toml_serialization``, vendored here (above). Same policy: the
# ``../nim-confutils`` checkout, else the ``$CONFUTILS_SRC`` pin.
addSiblingFirstPackagePath(".." / "nim-confutils", "CONFUTILS_SRC",
  "confutils.nim")

# SHM-GSET: TWO independent users of one data structure, and the distinction is
# easy to lose. io-mon's Linux dependency-capture channel is the grow-only
# shared-memory set ``shm_gset`` (nim-shm-gset — Candidate C of the Lossless
# Event Capture campaign; dedup-at-source over file-backed shards), reaching
# reprobuild only through ``import io_mon``. Reprobuild ALSO imports the same
# library directly, for its action-cache Tier-2 index — the same structure
# keyed on fingerprints rather than on observed paths
# (Action-Cache-Per-Edge-Store.md §6.1).
#
# ``addSiblingFirstPackagePath`` above is the ONE registration, and there used
# to be a second one here that pinned ``$SHM_GSET_SRC`` unconditionally. Nim
# searches ``--path`` entries most-recently-added first, so that second
# registration silently DEFEATED the sibling-first policy the first one
# states: a checkout with a live ``../nim-shm-gset`` still compiled against the
# devshell's pinned store copy, and an edit to the sibling had no effect on
# anything until the pin moved. That was invisible while reprobuild only
# reached the library transitively through io-mon; it is not invisible now that
# the action cache imports it directly. The sibling-first helper already falls
# back to ``$SHM_GSET_SRC`` and then to the devshell when no sibling checkout
# exists, so removing the duplicate loses no resolution and restores the
# policy.

# R2: gosti lives in the sibling ``D:/metacraft/gosti/`` repo
# (see ReproOS-MVP R0 status). The R2 boot integration test
# (tests/integration/t_r2_iso_boot.nim) imports ``gosti`` to drive
# the bootFromMedia/captureSerial/expectLine primitives against the
# Hyper-V Gen-2 UEFI backend. Prefer $GOSTI_SRC, then the
# sibling-repo checkout.
addPackagePath("GOSTI_SRC", [
  ".." / "gosti" / "src",
], "gosti.nim", optional = true)

# Define ``gostiAvailable`` only when the optional gosti sibling is
# actually present. The R2/R9 boot integration tests guard their
# ``import gosti`` on this symbol so they skip-compile when the sibling is
# absent, instead of hard-failing the whole test-build. A missing optional
# sibling must skip, not be fatal (Workspace-alignment RA-23;
# Interactive-UX-And-Progress.md Principle 2).
block:
  let gostiEnv = getEnv("GOSTI_SRC")
  if (gostiEnv.len > 0 and repoFileExists(gostiEnv / "gosti.nim")) or
     repoFileExists(".." / "gosti" / "src" / "gosti.nim"):
    switch("define", "gostiAvailable")

# Lib subdirectories to probe under a system prefix. The order matters:
# `lib` covers the default + Debian-multiarch case (Debian/Ubuntu install
# headers under `/usr/include/` but the dylib at `/usr/lib/x86_64-linux-gnu/`);
# `lib64` covers Fedora / openSUSE / RHEL (64-bit lib path); the multiarch
# triples cover Debian/Ubuntu when the prefix is `/usr` or `/usr/local`.
# Without this expansion, `BLAKE3_PREFIX=/usr` on Fedora misses
# `/usr/lib64/libblake3.so` and the build silently falls back to the
# vendored sources (when the system-libs path is intended).
const LibSubdirs = [
  "lib",
  "lib64",
  "lib/x86_64-linux-gnu",
  "lib/aarch64-linux-gnu",
]

proc archiveObjectHeader(archive: string): string =
  ## The first member of the ar(5) archive `archive` whose data opens with an
  ## object header (ELF, thin or universal Mach-O), or "" when none does.
  ## NimScript mirror of `archiveMatchesHostArch` in
  ## `repro_interface_artifacts`; keep the two in step. Members follow the
  ## common layout (https://man.freebsd.org/cgi/man.cgi?query=ar&sektion=5):
  ## a 60-byte header after the 8-byte magic, name in bytes 0..15, decimal
  ## size in 48..57, data padded to an even offset. The GNU `/` and `//`
  ## tables and the BSD `__.SYMDEF` are skipped because their data is no
  ## object header; a BSD `#1/N` name prefixes the data with N name bytes. A
  ## malformed header, or more than `MaxMembers`, yields "" (accepted).
  const MaxMembers = 4096
  proc isObjectHeader(at: int): bool =
    if at + 4 > archive.len:
      return false
    let m = archive[at .. at + 3]
    m == "\x7FELF" or m == "\xCF\xFA\xED\xFE" or m == "\xCE\xFA\xED\xFE" or
      m == "\xCA\xFE\xBA\xBE"
  var pos = 8
  for _ in 0 ..< MaxMembers:
    if pos + 60 > archive.len:
      return ""
    let name = archive[pos .. pos + 15]
    var memberSize: int
    try:
      memberSize = parseInt(archive[pos + 48 .. pos + 57].strip())
    except ValueError:
      return ""
    if memberSize < 0:
      return ""
    var dataPos = pos + 60
    var dataLen = memberSize
    if name.startsWith("#1/"):
      var nameLen: int
      try:
        nameLen = parseInt(name[3 .. ^1].strip())
      except ValueError:
        return ""
      dataPos += nameLen
      dataLen -= nameLen
    if dataLen >= 8 and isObjectHeader(dataPos):
      return archive[dataPos ..< min(archive.len, dataPos + 512)]
    pos = pos + 60 + memberSize + (memberSize and 1)
  ""

proc libMatchesTargetArch(libFile: string): bool =
  ## NimScript mirror of `soMatchesHostArch` in
  ## `libs/repro_interface_artifacts/src/repro_interface_artifacts.nim`:
  ## whether `libFile`'s object header names something the TARGET's loader
  ## can map. Keep the two in step; the library proc carries the full
  ## rationale and the header-layout references, and
  ## `libs/repro_interface_artifacts/tests/t_nix_lib_dir_selects_host_target_arch.nim`
  ## pins the behaviour.
  ##
  ## The `/nix/store` glob below is not an architecture selector: the CI
  ## runners' store holds i686, x86-64 and aarch64 builds under names that
  ## differ only in their hash, and its first sorted `*-openssl-*` was a
  ## 32-bit OpenSSL, baked as `-L` + `-Wl,-rpath` into 64-bit binaries
  ## (`libcrypto.so.3: wrong ELF class: ELFCLASS32`).
  ##
  ## In NimScript `hostCPU` and `defined(cpu64)` describe the compilation's
  ## target (`buildCPU` is the machine running the compiler), which is the
  ## architecture the `-L`/RPATH must match. There is no `File` API in the
  ## VM, so the header is taken from `readFile`; it runs only on fallback
  ## candidates, and stops at the first that matches.
  ##
  ## An ELF must match the target's class (`EI_CLASS`, byte 4), data encoding
  ## (`EI_DATA`, byte 5) and `e_machine` (bytes 18-19); a thin Mach-O its
  ## word size and `cputype`; a universal Mach-O must carry a slice for the
  ## target `cputype`. An ELF never matches a Darwin target, a Mach-O never
  ## a non-Darwin one. A static archive is judged by its first member that
  ## carries an object header (`archiveObjectHeader`): a cross-build leaves
  ## `sqlite-static-aarch64-unknown-linux-musl` in the store with only a
  ## `libsqlite3.a`, and an unclassified archive let the glob below hand an
  ## x86-64 link that directory (`ld: skipping incompatible … libsqlite3.a`,
  ## `cannot find -lsqlite3`; measured 2026-10-30). Anything else
  ## unclassified -- a linker script, a short file, an unknown target
  ## machine -- is accepted and left to the linker, as before this filter
  ## existed.
  if not repoFileExists(libFile):
    return true
  var hdr = readFile(repoPath(libFile))
  if hdr.len < 8:
    return true
  if hdr.startsWith("!<arch>\n"):
    hdr = archiveObjectHeader(hdr)
    if hdr.len < 8:
      return true
  proc b(at: int): uint32 = uint32(ord(hdr[at]))
  proc le32(at: int): uint32 =
    b(at) or (b(at + 1) shl 8) or (b(at + 2) shl 16) or (b(at + 3) shl 24)
  proc be32(at: int): uint32 =
    (b(at) shl 24) or (b(at + 1) shl 16) or (b(at + 2) shl 8) or b(at + 3)
  let targetIs64 = defined(cpu64)
  let targetMachine =
    if hostCPU == "amd64": 0x3E'u32         # EM_X86_64
    elif hostCPU == "arm64": 0xB7'u32       # EM_AARCH64
    elif hostCPU == "i386": 0x03'u32        # EM_386
    elif hostCPU == "arm": 0x28'u32         # EM_ARM (32-bit armhf/armel)
    else: 0'u32
  let targetCpuType =
    if hostCPU == "amd64": 0x01000007'u32   # CPU_TYPE_X86_64
    elif hostCPU == "arm64": 0x0100000C'u32 # CPU_TYPE_ARM64
    else: 0'u32
  let magic = hdr[0 .. 3]
  if magic == "\x7FELF":
    when defined(macosx):
      return false
    else:
      if hdr.len < 20:
        return true
      if b(4) != (if targetIs64: 2'u32 else: 1'u32):
        return false
      let targetLittleEndian = cpuEndian == littleEndian
      if b(5) != (if targetLittleEndian: 1'u32 else: 2'u32):
        return false
      if targetMachine == 0'u32:
        return true
      let eMachine =
        if targetLittleEndian: b(18) or (b(19) shl 8)
        else: (b(18) shl 8) or b(19)
      return eMachine == targetMachine
  let thin64 = magic == "\xCF\xFA\xED\xFE"
  let thin32 = magic == "\xCE\xFA\xED\xFE"
  let fat = magic == "\xCA\xFE\xBA\xBE"
  if not (thin64 or thin32 or fat):
    return true
  when not defined(macosx):
    return false
  else:
    if thin32:
      return not targetIs64
    if thin64:
      return targetCpuType == 0'u32 or le32(4) == targetCpuType
    # FAT_MAGIC doubles as the Java class-file magic; see the library proc.
    let slices = int(be32(4))
    if slices <= 0 or slices > 32 or 8 + slices * 20 > hdr.len or
       targetCpuType == 0'u32:
      return true
    for i in 0 ..< slices:
      if be32(8 + i * 20) == targetCpuType:
        return true
    false

proc dirHoldsLibrary(libDir: string; dylibNames: openArray[string];
                     targetArchOnly: bool): bool =
  ## Whether `libDir` holds one of `dylibNames` -- and, when
  ## `targetArchOnly`, none of them built for another architecture.
  ##
  ## The directory is judged as a whole because the names are alternatives
  ## for ONE `-l`: a static archive (`libsqlite3.a`) cannot be classified
  ## from its header and is accepted on its own, so judging name by name let
  ## the archive vouch for a directory whose `libsqlite3.so` was foreign --
  ## and the linker, which prefers the shared object, then took that. A
  ## cross-compile to armhf on an x86-64 Nix host linked the store's x86-64
  ## SQLite that way.
  result = false
  for dylibName in dylibNames:
    let path = libDir / dylibName
    if repoFileExists(path):
      if targetArchOnly and not libMatchesTargetArch(path):
        return false
      result = true

proc firstExistingPrefixLibDir(prefix: string;
                               dylibNames: openArray[string];
                               targetArchOnly = false): string =
  ## Return the absolute libdir under `prefix` that holds one of
  ## `dylibNames`, or "" if none match. Probes `prefix/lib`,
  ## `prefix/lib64`, and the two common Debian-multiarch triples.
  for libSub in LibSubdirs:
    let candidate = prefix / libSub
    if dirHoldsLibrary(candidate, dylibNames, targetArchOnly):
      return candidate
  ""

proc firstExistingPrefix(candidates: openArray[string]; header: string;
                         dylibNames: openArray[string]): string =
  for prefix in candidates:
    if prefix.len == 0:
      continue
    if not repoFileExists(prefix / header):
      continue
    if firstExistingPrefixLibDir(prefix, dylibNames).len > 0:
      return prefix
  ""

let crossSysroot = getEnv("REPRO_CROSS_SYSROOT")
  ## Set by `scripts/cross/build_linux_cross.sh`: the target's libraries come
  ## from this sysroot through the linker's default search, and from nowhere
  ## else. No store prefix and no host directory may be offered then. An
  ## architecture filter cannot tell a musl archive from a glibc one: an
  ## armhf glibc cross link was handed
  ## `sqlite-static-armv7l-unknown-linux-musleabihf` (left in the store by a
  ## static add-on build) and failed on its musl `__*_time64` symbols
  ## (measured 2026-10-31).

proc nixStorePrefixes(namePattern: string): seq[string] =
  ## The `/nix/store` directories matching the glob `namePattern`
  ## (`*-sqlite-*`, ...), sorted bytewise; none under a cross build's
  ## sysroot (`crossSysroot`).
  ##
  ## Expanded by the shell's own glob and `printf` builtin, with no external
  ## tool. This used to be `find ... | sort`, but the provider-compile and
  ## interface-extraction edges run this file with `PATH` set to the Nim and
  ## C compilers' directories only (`providerCompileLaunchEnv`): neither tool
  ## was found, every store lookup came back empty, and the SQLite search
  ## fell through to the host's `/usr/lib` -- which then ended up in the
  ## provider's RPATH ahead of the Nix glibc (reprobuild-pm issue
  ## 2026-10-14-project-provider-rpath-puts-usr-lib-ahead-of-the-nix-glibc).
  ## Listing the store in NimScript instead (`listDirs`) exceeds the VM's
  ## iteration limit on a store of ~100k entries.
  ##
  ## The pattern is this file's own literal, never user input; a pattern
  ## that matches nothing leaves the glob unexpanded, which `-d` rejects.
  ## A symlink is skipped, as `find -type d` did and as `nixLibDirIn`'s
  ## `walkDir` does. The shell's glob order follows the locale, so the
  ## result is sorted here, as `nixLibDirIn` in `repro_interface_artifacts`
  ## sorts its own.
  if crossSysroot.len > 0 or not dirExists("/nix/store"):
    return @[]
  let listing = gorgeEx("for d in /nix/store/" & namePattern &
    "; do [ -d \"$d\" ] && [ ! -L \"$d\" ] && printf '%s\\n' \"$d\"; " &
    "done; true")
  if listing.exitCode != 0:
    return @[]
  for line in listing.output.splitLines:
    let path = line.strip()
    if path.len > 0:
      result.add(path)
  result.sort()

proc nixPrefix(namePattern, header: string; dylibNames: openArray[string]): string =
  for prefix in nixStorePrefixes(namePattern):
    # Same architecture filter as `nixLibDir` (and as the library's
    # `nixPrefix`): the store holds every architecture under one name.
    if repoFileExists(prefix / header) and
       firstExistingPrefixLibDir(prefix, dylibNames,
                                 targetArchOnly = true).len > 0:
      return prefix
  ""

proc firstExistingLibDir(candidates: openArray[string];
                         dylibNames: openArray[string];
                         targetArchOnly = false): string =
  ## `targetArchOnly` is for candidates nobody chose for this build -- a
  ## conventional prefix, a store glob -- where a directory's existence says
  ## nothing about its architecture. An explicitly named prefix is taken as
  ## given.
  for candidate in candidates:
    let path = candidate.strip()
    if path.len == 0:
      continue
    # Probe the candidate directly (it may already be a libdir like
    # `/usr/lib64` from the sqlite candidate list) and then walk the
    # standard lib subdirectories so a candidate like `/usr` resolves
    # whether the host is `/usr/lib`, `/usr/lib64`, or a Debian-multiarch
    # triple.
    if dirHoldsLibrary(path, dylibNames, targetArchOnly):
      return path
    let resolved = firstExistingPrefixLibDir(path, dylibNames, targetArchOnly)
    if resolved.len > 0:
      return resolved
  ""

proc nixLibDir(namePattern: string; dylibNames: openArray[string]): string =
  ## The first sorted `/nix/store` prefix matching `namePattern` whose libdir
  ## holds one of `dylibNames` built for the compilation's target. Mirrored
  ## by `nixLibDirIn` in `repro_interface_artifacts`; the architecture filter
  ## is what keeps "first sorted" from meaning "arbitrary architecture".
  for prefix in nixStorePrefixes(namePattern):
    let libDir = firstExistingLibDir([prefix], dylibNames, targetArchOnly = true)
    if libDir.len > 0:
      return libDir
  ""

let useSystemHashLibs =
  not defined(reproVendoredHash) and not defined(reproZigTarget) and
  getEnv("REPROBUILD_USE_SYSTEM_HASH_LIBS").toLowerAscii() in
    ["1", "true", "yes", "on"]

if not useSystemHashLibs:
  switch("define", "reproVendoredHash")

# The default local build uses the tracked vendored blake3 / xxhash sources.
# `blake3.nim` and `xxh3.nim` compile the portable
# .c implementations directly when `reproVendoredHash` is defined; system-hash
# mode, including on Windows, leaves that define unset and relies on the
# configured system prefixes instead.
if not useSystemHashLibs:
  switch("passC", "-DREPRO_VENDORED_HASH")
  # `reproRepoRoot`, not `thisDir()`: these name vendored C headers inside THIS
  # repository, and under a profile compile `thisDir()` is the profile's
  # directory (see the note at the top). The `fileExists` guards below meant the
  # miss was silent — the `-I` flags were simply not added, and the failure
  # surfaced later as a C compile error about a missing `blake3.h`.
  let vendoredBlake3Inc = reproRepoRoot / "libs" / "blake3" / "src" /
    "blake3" / "vendor"
  let vendoredXxhashInc = reproRepoRoot / "libs" / "xxh3" / "src" /
    "xxh3" / "vendor"
  #
  # Quoted: Nim splices `passC` text into the C compiler command line verbatim,
  # so an unquoted root containing a space -- an installed release unpacked
  # under `C:\Users\<First Last>\...`, whose `share\repro\source` carries this
  # file -- came apart into a stray `vendor` linker input and every profile
  # compile failed in gcc (measured 2026-10-13, Gradual-Nix-To-Reprobuild-
  # Migration GM1w).
  if repoFileExists(vendoredBlake3Inc / "blake3.h"):
    switch("passC", "-I" & quoteShell(vendoredBlake3Inc))
  if repoFileExists(vendoredXxhashInc / "xxhash.h"):
    switch("passC", "-I" & quoteShell(vendoredXxhashInc))
else:
  let blake3Prefix = block:
    let direct = firstExistingPrefix(
      [getEnv("DEP_LIBBLAKE3_PREFIX"), getEnv("BLAKE3_PREFIX"),
       "/opt/homebrew/opt/blake3", "/usr/local/opt/blake3"],
      "include/blake3.h",
      ["libblake3.dylib", "libblake3.so", "libblake3.a"])
    if direct.len > 0: direct
    else: nixPrefix("*-libblake3-*", "include/blake3.h",
                    ["libblake3.dylib", "libblake3.so", "libblake3.a"])

  if blake3Prefix.len > 0:
    switch("passC", "-I" & blake3Prefix / "include")
    # Resolve the actual libdir (lib / lib64 / multiarch) so the `-L`
    # flag points at the directory that holds the resolved dylib.
    let blake3LibDir = firstExistingPrefixLibDir(blake3Prefix,
      ["libblake3.dylib", "libblake3.so", "libblake3.a"])
    if blake3LibDir.len > 0:
      switch("passL", "-L" & blake3LibDir)
    else:
      switch("passL", "-L" & blake3Prefix / "lib")
    switch("passL", "-lblake3")

  let xxhashPrefix = block:
    let direct = firstExistingPrefix(
      [getEnv("DEP_XXHASH_PREFIX"), getEnv("XXHASH_PREFIX"),
       "/opt/homebrew/opt/xxhash", "/usr/local/opt/xxhash"],
      "include/xxhash.h",
      ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])
    if direct.len > 0: direct
    else: nixPrefix("*-xxHash-*", "include/xxhash.h",
                    ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])

  if xxhashPrefix.len > 0:
    switch("passC", "-I" & xxhashPrefix / "include")
    let xxhashLibDir = firstExistingPrefixLibDir(xxhashPrefix,
      ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])
    if xxhashLibDir.len > 0:
      switch("passL", "-L" & xxhashLibDir)
    else:
      switch("passL", "-L" & xxhashPrefix / "lib")
    switch("passL", "-lxxhash")

proc isHostSystemLibDir(dir: string): bool =
  ## A directory of the HOST distribution (`/usr/lib`, `/lib64`, a Debian
  ## multiarch triple, ...), as opposed to a Nix store path or a prefix the
  ## caller named. Baking one into RPATH is what makes a binary linked by
  ## Nix's toolchain load the host's libc under Nix's loader: RPATH beats the
  ## loader's own defaults, so every library that directory also carries is
  ## found there first.
  let d = dir.strip()
  d == "/usr" or d.startsWith("/usr/") or d == "/lib" or
    d.startsWith("/lib/") or d == "/lib64" or d.startsWith("/lib64/")

proc nixLdflagsLibDir(dylibNames: openArray[string]): string =
  ## The first `-L<dir>` in `NIX_LDFLAGS` (the active Nix dev shell's own
  ## link inputs) that carries one of `dylibNames`.
  for tok in getEnv("NIX_LDFLAGS").splitWhitespace():
    if tok.startsWith("-L") and tok.len > 2:
      let dir = tok[2 .. ^1]
      for n in dylibNames:
        if repoFileExists(dir / n):
          return dir
  ""

when not defined(windows) and not defined(macosx):
  # SQLite link search path. Order: an explicit SQLITE_LIBDIR, then the
  # prefix the engine realized for the `sqlite` dependency
  # (`DEP_SQLITE_PREFIX`: the environment arm natively, the sibling's target
  # mirror under `--target`; Package-Model.md §"Environment-provided library
  # prefixes"), then the ambient SQLITE_PREFIX (a plain `nim c`, the Nix
  # package build);
  # then, when a Nix toolchain is in play, the dev shell's own sqlite
  # (NIX_LDFLAGS) or a Nix store sqlite built for the target architecture
  # (`nixLibDir` filters the glob); only on a host with no Nix at all the
  # distribution's directories. A host directory is used for `-L` but is
  # never baked into RPATH (see `isHostSystemLibDir`) -- by this file. Nix's
  # ld-wrapper adds its own `-rpath` for every `-L` directory holding a
  # library the link uses, and skips only directories outside `$NIX_STORE`;
  # with `NIX_STORE` unset that test matches nothing. The isolated
  # provider-compile launch therefore declares `NIX_STORE`
  # (`providerCompileLaunchEnv`), and the store lookups above must not depend
  # on the shell `PATH` (`nixStorePrefixes`), or a Nix host falls through to
  # `/usr/lib` here.
  let sqliteNames = ["libsqlite3.so", "libsqlite3.a"]
  let nixInPlay = getEnv("NIX_CC").len > 0 or
    getEnv("IN_NIX_SHELL").len > 0 or repoDirExists("/nix/store")
  let sqliteLibDir = block:
    let explicit = firstExistingLibDir(
      [getEnv("SQLITE_LIBDIR"), getEnv("DEP_SQLITE_PREFIX"),
       getEnv("SQLITE_PREFIX")], sqliteNames)
    if explicit.len > 0:
      explicit
    elif nixInPlay and nixLdflagsLibDir(sqliteNames).len > 0:
      nixLdflagsLibDir(sqliteNames)
    elif nixInPlay and nixLibDir("*-sqlite-*", sqliteNames).len > 0:
      nixLibDir("*-sqlite-*", sqliteNames)
    elif crossSysroot.len > 0:
      ""   # the linker finds the sysroot's own (see `crossSysroot`)
    else:
      firstExistingLibDir(
        [
          "/usr",
          "/usr/local",
          "/usr/lib",
          "/usr/lib64",
          "/usr/lib/x86_64-linux-gnu",
        ],
        sqliteNames)

  # A compile for another machine (NimScript's `hostCPU`/`hostOS` name the
  # target, `buildCPU`/`buildOS` the machine running the compiler) searches
  # the prefix but does not remember it: under `--target` it is the sibling
  # recipe's install mirror, a builder path, and the image takes the target
  # system's `libsqlite3.so.0` by soname, as the images of
  # `scripts/cross/build_linux_cross.sh` do.
  let crossCompiling = hostCPU != buildCPU or hostOS != buildOS
  if sqliteLibDir.len > 0:
    switch("passL", "-L" & sqliteLibDir)
    if not isHostSystemLibDir(sqliteLibDir) and not crossCompiling:
      switch("passL", "-Wl,-rpath," & sqliteLibDir)

# OpenSSL link search path for `-d:ssl` edges (POSIX).
#
# The build graph's `-d:ssl` handling appends `-lssl -lcrypto` on every
# platform, but only emits the matching `-L` on Windows
# (`repro_dsl_stdlib/.../openssl_layout.windowsOpensslLinkSearchDir` returns ""
# on non-Windows). macOS/Linux were expected to inherit the search path from
# the dev-shell's ambient `NIX_LDFLAGS` (`pkgs.openssl` in flake.nix buildInputs).
# But the reprobuild ENGINE composes each build action's environment
# deliberately and does NOT carry ambient `NIX_LDFLAGS`, so a graph-built
# `-d:ssl` binary (e.g. `reprobuild.apps.repro`, `apps/repro/repro.nim` compiled
# with `defines=@[..., "ssl"]`) linked `clang ... -lssl -lcrypto` with no `-L`
# and failed the darwin release leg with `ld: library 'ssl' not found`.
#
# Supply the `-L` here the same way blake3/xxhash/sqlite do above: this
# config.nims `passL` reaches the engine's link edge (the failing link already
# carried the blake3/xxhash `-L` flags from those blocks, proving the channel).
# We add only the search path — the graph still owns `-lssl -lcrypto` per edge —
# so this is a no-op for non-ssl edges. Windows keeps its own graph-level path.
#
# Resolution order: the prefix the engine realized for the `openssl`
# dependency (`DEP_OPENSSL_PREFIX`: under `--target` the catalog's build for
# the target; Package-Model.md §"Environment-provided library prefixes");
# then an explicit OPENSSL_LIBDIR / OPENSSL_PREFIX (the flake dev
# shell sets the former to its own `pkgs.openssl`); then the dev shell's own
# `-L` link inputs (`nixLdflagsLibDir`); then the Homebrew prefixes; and only
# then the `/nix/store` glob. The last two are filtered by target
# architecture (`libMatchesTargetArch`): `/usr/local` on Apple Silicon is
# commonly an x86-64 Homebrew, and on a mixed-architecture store the glob's
# first match was a 32-bit OpenSSL. `externalHashFlags` in
# `repro_interface_artifacts` replays this exact order for the helpers
# Reprobuild compiles for itself; keep the two in step.
when not defined(windows):
  let opensslNames = ["libssl.dylib", "libssl.3.dylib", "libssl.so", "libssl.so.3"]
  let depOpensslPrefix = getEnv("DEP_OPENSSL_PREFIX")
  # A compile for another machine that the engine handed no OpenSSL needs
  # none (it is not a `-d:ssl` edge), and every ambient OpenSSL below is the
  # build host's: its `-L` and rpath would only plant a build-host path in
  # the image (the armv7 DSL runtime carried the dev shell's openssl rpath,
  # measured 2026-11-03).
  let ambientOpensslOnly = depOpensslPrefix.len == 0 and
    defined(reproZigTarget)
  let opensslFound = block:
    var dir = ""
    if depOpensslPrefix.len > 0:
      # Realized by the engine: the catalog's OpenSSL built for the target,
      # a STATIC library (`no-shared`), so `libssl.a` counts. When the engine
      # named a prefix and it holds no libssl, the build stops here: falling
      # back to the ambient host OpenSSL below would link the build host's
      # library into a target image.
      dir = firstExistingLibDir([depOpensslPrefix],
        @opensslNames & @["libssl.a"])
      if dir.len == 0:
        quit("config.nims: DEP_OPENSSL_PREFIX=" & depOpensslPrefix &
          " holds no libssl (looked for lib/ and lib64/ libssl.so, .dylib, .a)")
    else:
      dir = firstExistingLibDir(
        [getEnv("OPENSSL_LIBDIR"), getEnv("OPENSSL_PREFIX")], opensslNames)
    if dir.len == 0:
      dir = nixLdflagsLibDir(opensslNames)
    # A Nix package build (a builder's `NIX_BUILD_TOP`, not a dev shell, which
    # sets IN_NIX_SHELL) takes its OpenSSL from its closure alone. Darwin
    # builds are not sandboxed, so the two host fallbacks below would find
    # Homebrew's or the first store glob match and bake it into the output's
    # rpath. `scripts/build_apps.sh` refuses the same fallbacks.
    let nixPackageBuild = getEnv("NIX_BUILD_TOP").len > 0 and
      getEnv("IN_NIX_SHELL").len == 0
    # Only a `-d:ssl` link needs the OpenSSL this block finds, so only a
    # `-d:ssl` compile refuses to guess one. Any other compile run by a process
    # with a builder's environment -- the packaged `repro` compiling a home
    # profile in a `runCommand` (`reprobuildFacts`, `readIntent`'s IFD mode) --
    # is not a package build, adds no `-L`, and needs none.
    if dir.len == 0 and nixPackageBuild and defined(ssl) and
        not (ambientOpensslOnly):
      quit("config.nims: a Nix package build of a `-d:ssl` target found no OpenSSL in " &
        "OPENSSL_LIBDIR, OPENSSL_PREFIX or NIX_LDFLAGS; refusing the Homebrew " &
        "and /nix/store glob fallbacks (they would put a host path in the " &
        "package's rpath). Set OPENSSL_LIBDIR in the derivation's env.")
    if dir.len == 0 and not nixPackageBuild:
      dir = firstExistingLibDir(
        [
          "/opt/homebrew/opt/openssl@3",
          "/opt/homebrew/opt/openssl",
          "/usr/local/opt/openssl@3",
          "/usr/local/opt/openssl",
        ],
        opensslNames, targetArchOnly = true)
    if dir.len == 0 and not nixPackageBuild:
      dir = nixLibDir("*-openssl-*", opensslNames)
    dir
  let opensslLibDir = if ambientOpensslOnly: "" else: opensslFound

  if opensslLibDir.len > 0:
    switch("passL", "-L" & opensslLibDir)
    # No rpath into a build tree for an engine-realized (static, target)
    # OpenSSL: it would be a builder path inside an installed image.
    if depOpensslPrefix.len == 0:
      switch("passL", "-Wl,-rpath," & opensslLibDir)

# macOS: reserve Mach-O header room so the release packaging step can rewrite
# install names and add an LC_RPATH (@loader_path/../lib) with install_name_tool
# without failing "larger updated load commands do not fit (... use
# -headerpad_max_install_names)". build_apps.sh reserves this for the engine it
# links directly; the graph-built `.#release` app binaries are linked by the
# engine and need the same reservation to be relocatable into a portable
# tarball. No-op off macOS and harmless for non-packaged builds.
when defined(macosx):
  switch("passL", "-Wl,-headerpad_max_install_names")

# ---------------------------------------------------------------------------
# THE STANDARD LIBRARY IS SEARCHED FIRST. This block must stay LAST in the
# file: it reorders what everything above it added, and an entry added after it
# would jump back in front.
#
# The problem it fixes. Nim's installed ``nim.cfg`` puts ``$lib/pure``,
# ``$lib/core``, … on the search path before this file is read, and
# ``nimblecmd.addPath`` PREPENDS, so every ``--path`` above lands in FRONT of
# the standard library. Measured on the cold ``nim c`` of
# ``apps/repro/repro.nim`` at 9a44bf28, ``$lib/pure`` sat at search index 111 of
# 128 and ``$lib`` at 125: an ``import std/os`` walked past 111 project
# directories, missing every one of them, before it could hit. The stdlib is
# also the most-imported group in the tree, so it pays that walk the most times.
#
# The fix, in configuration only. ``--excludePath`` removes an entry from
# ``conf.searchPaths`` (``compiler/commands.nim``, ``keepItIf(it != path)``);
# re-adding it immediately afterwards puts it back at the front. Walking the
# stdlib entries BACKWARDS and doing that to each one moves the whole block
# ahead of every project path while preserving its internal order exactly.
# Nothing is duplicated: each path is removed before it is re-added.
#
# WHY THIS CANNOT CHANGE WHAT AN IMPORT RESOLVES TO. Reordering a search path is
# only safe if no module name is reachable from two entries. Checked at
# 9a44bf28 against the real filesystem, over every ``import`` / ``export`` /
# ``include`` / ``from`` spec in all 4,837 ``.nim`` files in this repository and
# under every directory on the path, probing both the ``std/x`` and the bare
# ``x`` spelling: exactly 10 specs are reachable from more than one entry, and
# all 10 are ``results`` and ``stew/*``, where this repository's vendored
# ``libs/results/src`` and ``libs/nim-stew/src`` shadow the two copies the Nim
# fork ships in ``$nim/dist``. ZERO specs are ambiguous between the standard
# library and anything else, so the block below moves the one group that can be
# moved without deciding anything.
#
# That is also why the loop is keyed on ``querySetting(libPath)`` and NOT on
# "everything under the Nim installation": ``$nim/dist/nim-stew`` and
# ``$nim/dist/nim-results`` are exactly the 10 ambiguous entries, and hoisting
# them would silently swap the vendored copies for the fork's.
#
# Those two entries came from the fork's global ``config/nim.cfg``, which put
# them on the path of every compile. The fork pinned by ``nim-fork-src`` since
# the advance recorded in ``flake.nix`` no longer does (its ``dist/`` trees are
# on the path only of the fork's own programs), so with that compiler neither
# entry is on this repository's search path and the 10 specs above resolve to
# the vendored copies alone. The ``libPath`` key stays right either way: it is
# what keeps a compiler that still lists them from swapping the copies.
#
# Re-derive the ambiguity set before extending this block — the safety property
# is a fact about the current tree, not an invariant anything enforces.
#
# ONE EXPECTED, ONE-TIME ARTIFACT-HASH CHANGE, AND IT IS NOT FROM THE REORDER.
# Adding ``std/compilesettings`` to the import at the top of this file registers
# that module in the compiler's module graph EARLIER than the program itself
# would (it is already in the program's 831-module closure either way, so
# nothing is added to the binary). That shifts the module id of the three
# modules that happened to sit after it — ``wrappers/openssl``, ``pure/net``,
# ``pure/asyncnet`` — by one slot, which renumbers the generated ``Dl_<n>_``
# dynlib function-pointer identifiers in their C. Measured at 9a44bf28 by
# compiling this file's PREVIOUS contents plus only the import line: 3 of the
# 563 generated ``.c`` files differ from the old build and NONE differs from the
# new one, so the path reordering and the two dropped entries contribute exactly
# zero codegen change. The build is otherwise deterministic — two cold builds of
# the unmodified file produced byte-identical binaries.
#
# How far the hash change reaches, measured rather than argued. Four cold LINK
# builds at 9a44bf28 (old twice, new, and old-plus-only-the-import):
#
#   * old #1 == old #2, byte for byte, from two different nimcaches — so the
#     comparison below means something;
#   * old-plus-only-the-import == new, byte for byte. The reordering and the
#     two dropped entries change not one byte of the executable;
#   * old vs new differ in 359,041 bytes, and EVERY ONE of them is in
#     ``.symtab`` or ``.strtab``. ``.text``, ``.rodata``, ``.data``,
#     ``.data.rel.ro`` and the relocations are identical, both binaries are the
#     same size, the 53 ``Dl_<n>_`` symbols sit at identical addresses, and
#     ``objcopy --strip-all`` of the two produces the SAME file.
#
# So the loaded program is bit-identical; what rotates is the name of a symbol
# in the debug table.
block stdlibFirst:
  let libRoot = querySetting(SingleValueSetting.libPath)
  if libRoot.len > 0:
    var stdlibEntries: seq[string] = @[]
    for entry in querySettingSeq(MultipleValueSetting.searchPaths):
      if (entry == libRoot or entry.startsWith(libRoot & "/") or
          entry.startsWith(libRoot & $DirSep)) and entry notin stdlibEntries:
        stdlibEntries.add entry
    # ``searchPaths`` is in probe order and each re-add prepends, so walking it
    # backwards lands the block in front with its relative order unchanged.
    #
    # ``$lib`` itself is a special case, and the honest description of what
    # happens to it is not "deduped". ``nim.cfg`` does not install it at all —
    # its 14 ``path=`` lines are all ``$lib/<subdir>`` — the COMPILER adds the
    # bare ``$lib``, and it does so more than once and partly AFTER this file
    # has been evaluated. Measured at 9a44bf28 with ``nim dump``: before this
    # block the path holds 128 entries with three copies of ``$lib``; after it,
    # 125 entries with TWO. The ``notin`` plus ``excludePath`` collapse the two
    # copies that exist at config time into the one hoisted to the front; the
    # third is appended later and cannot be reached from here. So one duplicate
    # remains, at the very back, where it costs one extra probe only for a
    # lookup that misses everything. Do not read this loop as a deduplicator.
    for i in countdown(stdlibEntries.high, 0):
      switch("excludePath", stdlibEntries[i])
      switch("path", stdlibEntries[i])

## Worktree-local nimcache: every Nim compile inside this checkout keeps its
## intermediate files (its nimcache) INSIDE this checkout.
##
## WHY.  Nim's default nimcache is `$XDG_CACHE_HOME/nim/<project>_d` (`_r` for
## -d:release; `%USERPROFILE%\nimcache\<project>_d` on Windows).  It is keyed by
## the project NAME only, and the generated file names inside it do not depend
## on the checkout path either.  So two worktrees or clones of this repository
## that build the same project at the same time write, compile and link each
## other's intermediate files.  Measured on 2026-09-26 in a sibling repository:
## ten concurrent builds of two worktrees that differed in a few places gave
## four correct binaries, two that exited 0 with the OTHER worktree's code
## linked in (one of them a mix of both), two compile failures on
## half-rewritten generated C and two link failures.
##
## WHAT.  `<checkout>/.nimcache/<directory of the main module, relative to the
## checkout>/<module name><suffix>`, where the suffix is Nim's own: `_check`
## for `nim check`, `_r` for -d:release or -d:danger, `_d` otherwise.  The
## directory is part of the key, so same-named modules in different directories
## no longer share a cache either.  Only the intermediates move; build outputs
## stay where they were.  An explicit `--nimcache:` on the command line still
## wins, because Nim applies the command line again after the config files.
## `nim js` and project-less invocations are left alone.
##
## HOW IT IS PICKED UP.  Nim runs the `config.nims` of every PARENT directory of
## the compiled module, outermost first, then the one in the module's own
## directory.  So this file applies to every compile under this checkout,
## `just`, the test graph, CI and a bare `nim c` alike, whatever the working directory.
## `--skipParentCfg` switches it off for modules below the checkout root, so a
## recipe that passes that flag must name its own checkout-local `--nimcache:`.
## The app build (`scripts/build_apps.sh`) and the test graph name their own
## `--nimcache:` under `build/`, which still wins; the one script that passes
## `--skipParentCfg` (`scripts/check_toolchain_dlopen.sh`) does too.
## `tests/unit/t_nimcache_is_worktree_local.nim` checks the layout, and fails if the
## config is bypassed; its `--skipParentCfg` negative control proves the probe
## can see a shared cache at all.
##
## WINDOWS.  Nim turns the `/` below into `\` on a Windows host.  The layout adds
## `\.nimcache\<module dir>\<module>_d\` in front of Nim's own object file names,
## so keep the checkout root short (about 80 characters) to stay inside MAX_PATH.
block worktreeLocalNimcache:
  var project = projectName()
  if project.len > 4 and project[^4 .. ^1] == ".nim":
    project = project[0 ..< ^4]
  # No project (`nim dump` with no file): nothing to place.  The JS backend
  # has its own convention (a cache next to its output).  `nim e` never
  # generates C, so it never creates the directory.
  if project.len == 0 or getCommand() == "js":
    break worktreeLocalNimcache

  # Plain "/" joins, NOT std/os `/`: NimScript's `/` follows the TARGET OS,
  # so a `--os:windows` cross-compile on a POSIX host would get backslashes.
  let root = thisDir()
  let projDir = projectDir()
  var rel = ""
  if projDir.len >= root.len and projDir[0 ..< root.len] == root:
    rel = projDir[root.len .. ^1]
  else:
    # Cannot happen for a project Nim found this file for (this file is read
    # because it sits in a parent of the project directory).  Stay inside
    # the checkout and stay unique anyway.
    rel = "_outside/"
    for c in projDir:
      rel.add(if c in {'/', '\\', ':'}: '_' else: c)
  while rel.len > 0 and rel[0] in {'/', '\\'}:
    rel = rel[1 .. ^1]

  let suffix =
    if getCommand() == "check": "_check"
    elif defined(release) or defined(danger): "_r"
    else: "_d"
  var cacheDir = root & "/.nimcache"
  if rel.len > 0:
    cacheDir.add("/" & rel)
  switch("nimcache", cacheDir & "/" & project & suffix)

# The adopt gate's structural check (tests/e2e/addon/adopt_gate_source.nim)
# parses the gate's whole source with macros.parseStmt at compile time, once
# for the gate and once for each of its negative controls. With the A13
# round-9 trigger case the source outgrew the Nim VM's default loop budget
# (10 000 000 iterations). The check refuses any configuration file of the
# gate's own, so the budget is raised here, for that compile only.
if projectName() == "t_e2e_addon_adopt_hand_configured_service":
  switch("maxLoopIterationsVM", "100000000")
