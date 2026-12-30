## generate_test_edges.nim — discover Nim test files and emit
## ``repro_tests.nim`` as a normal Nim module exporting a
## ``reprobuildTestSpecs*`` const table. ``repro.nim`` imports the
## module and iterates the table inside its ``build:`` block, calling
## ``buildNimUnittest.build(...)`` for each entry — the Project-DSL-
## Composition M6 migration shape (Approach A: data + iteration).
##
## Run from the repo root::
##
##   nim r scripts/generate_test_edges.nim
##
## IT TAKES NO ARGUMENTS, and refuses any it is given (exit 2) rather than
## discarding them and printing a success line — see ``argumentRefusal``. In
## particular the ``--write-*`` / ``--check-*`` suite-artifact flags belong to
## ``scripts/reprobuild_suite_inventory.py``, not here.
##
## The output (``repro_tests.nim``) is checked into git so the diff is
## review-visible.
##
## Idempotency: a second invocation against the same source tree
## produces byte-identical output. The discovered file list is sorted
## alphabetically by full relative path so any addition/removal
## generates a clean diff.
##
## Per-file metadata
## -----------------
## A small number of tests need ``--define:reproProviderMode`` at
## compile time. The ``ct_test_nim_unittest`` adapter's ``cli:`` block
## accepts a ``defines: seq[string]`` parameter (Test-Edges M2), so the
## generator emits the define directly in each ``TestSpec`` entry's
## ``defines`` field — no path-based shell carry-forward needed.
##
## ``requiresReproBinary`` (helper reachability)
## --------------------------------------------
## Whether a test's EXECUTE edge declares ``build/bin/repro`` as a typed
## input is decided by ``scripts/repro_binary_reachability.nim``, which
## follows the test's transitive in-repo import closure. It replaced a
## substring scan of the test file alone; that scan could not see a test
## that reaches the CLI through a shared helper, so ~70 execute edges did
## not declare the binary they run and could not be invalidated by a
## rebuild of it. Read that module's header before changing anything
## here — it also lists the failure modes the analysis still has.
##
## Migration history (M6)
## ----------------------
## Before M6 this generator emitted a ``build:`` block directly, which
## was ``include``-d into ``repro.nim`` inside its ``package reprobuild:``
## body. The package macro's ``collectBuildStatements`` did not see
## through ``include`` nodes, so ``repro build test`` saw no edges.
## Project-DSL-Composition M5 added the active-build-context handle and
## confirmed that ``for`` loops survive inside ``build:``; this generator
## now emits a data table and iteration happens at the call site.

import std/[algorithm, os, strutils, sets, tables]
import repro_binary_reachability
import ct_test_nim_unittest/grouping
import "../repro_test_groups"

const
  GeneratedFile = "repro_tests.nim"
  ShapeParityFile = "scripts/reprobuild-test-shape-parity.tsv"
    ## The second generated artifact: this generator's verdict on a synthetic
    ## corpus of path SHAPES, checked in so the Python gate can compare it
    ## against its own rule without running a Nim compiler. See
    ## ``renderShapeParity``.
  BinaryRoot = "build/test-bin"

  # Bootstrap-And-Self-Build B4: the three macOS-arm64 HCR tests
  # previously had their special compile flags emitted by
  # ``scripts/run_tests.sh``'s ``compile_hcr_workaround`` direct
  # ``nim c`` re-compile loop. The flags now live in the typed-tool's
  # ``extraPassC`` / ``extraPassL`` slots (see ct-test's
  # ``buildNimUnittest.build`` extension); the generator stamps the
  # per-test entries with both lists. The ``targetOs`` field guards
  # the flags so a non-Apple-Silicon host doesn't activate the macOS-
  # specific linker hint (on Linux/gcc the flags are typically ignored
  # with a warning, so the fallback path is "emit unconditionally" —
  # the runtime guard sits in ``repro.nim``'s test-spec loop).
  # UPDATED 2026-09-18 (HLX-M8 residue). The two `t_e2e_repro_watch_hcr_*`
  # stems were REMOVED from this list. They were here because their bodies were
  # guarded `when defined(macosx) and defined(arm64)`, and the list stamps
  # `targetOs: soMacosArm64` — which, on top of the flags, said the tests only
  # run there. Both now run on Linux x86_64 as well: their macOS-only guard
  # rested on the patch extraction being Mach-O, which stopped being true when
  # it became conditional on the negotiated support profile. Neither ever
  # needed the two flags either — they drive a FAKE agent over the protocol and
  # compile no patchable code of their own; the flags are the macOS agent-build
  # flags, and `t_hcr_agent_process_target`, which does build an agent, is the
  # one stem that still needs them.
  HcrTestStems = [
    "t_hcr_agent_process_target",
  ]

  HcrExtraPassC = "-fpatchable-function-entry=16,0"
  HcrExtraPassL = "-Wl,-segprot,__HCR,rwx,rwx"

  BundleRoot = "tests/bundles"
    ## Where generated shared-binary sources live. Deliberately not under a
    ## directory the walkers accept, and deliberately named ``bundle_*`` rather
    ## than ``t_*`` / ``test_*``, so a bundle can never be discovered as a test
    ## in its own right and compiled a second time.

type
  PureUnitBundle = object
    ## Suite-Modernization M4: one shared protocol-aware binary carrying the
    ## cases of several pure-unit test sources.
    ##
    ## Consolidation is worth doing because each test binary today re-compiles
    ## the whole shared library closure into its own private nimcache: one
    ## solver test emits 26-35 C files, and 24 of them emit that closure 24
    ## times. Bundled, the closure is compiled once — measured at 1,199 -> 127
    ## CPU seconds for this group, 24 binaries -> 1.
    ##
    ## Membership is an EXPLICIT list, not a directory glob, and that is the
    ## point. Sharing a process is not safe by default: the M4 measurement
    ## (benchmarks/reports/reprobuild-suite-m4-consolidation.md) found cases
    ## that pass alone and fail merged in two of the three groups it measured.
    ## A glob would enrol a new test into a shared process the moment someone
    ## added it, with nothing having checked that it tolerates neighbours. An
    ## explicit list means a new test keeps its own binary until a human moves
    ## it here, and it keeps each batch small enough to bisect.
    name: string          # binary stem, also the generated source's stem
    members: seq[string]  # repo-relative .nim paths folded into the binary

const
  MaxBundleMembers = 24
    ## THE SIZE LIMIT, and what it is and is not.
    ##
    ## 24 is the largest membership this campaign has built and executed clean
    ## end to end: the `libs/repro_solver` bundle, 24 members, 82/82 cases
    ## passing individually under ``--run`` and exit 0 run whole. It is a
    ## ceiling on what may be ATTEMPTED, not a certificate that 24 is safe. The
    ## from-source recipe family failed at 24 and passed at 16 on the same
    ## measurement, so no single number is safe for every group; every bundle
    ## has to show per-case pass plus whole-binary exit 0 on its own evidence
    ## before it lands, and the batch that lands it records those numbers.
    ##
    ## The limit exists because the milestone asks for one, and because the
    ## measured cost curve has an optimum rather than a monotone slope: past
    ## it, one process's module-init cost is paid once per case and the build
    ## saving is repaid with interest.

  MaxBundleOwners = 1
    ## A bundle carries exactly one owning directory. The inventory groups
    ## consolidation candidates by (owner, dependency shape, defines, target
    ## OS); a bundle spanning two owners is a bundle spanning two groups, and
    ## the failure it eventually produces is no longer bisectable to a group.

const PureUnitBundles: seq[PureUnitBundle] = @[
  # The only group cleared so far. It is clean on every axis measured:
  # module-init cost unchanged from standalone (0.006 s), 82/82 cases pass
  # individually under ``--run``, the binary exits 0 when run whole, and its
  # ``--list-json`` catalog is exactly the union of the 24 members' catalogs.
  # None of its members spawns a subprocess, touches the network, or mutates
  # the process environment or working directory.
  #
  # The other 41 consolidation groups are NOT cleared by this one.
  PureUnitBundle(
    name: "bundle_repro_solver_pure_unit",
    members: @[
      "libs/repro_solver/tests/t_clingo_smoke.nim",
      "libs/repro_solver/tests/t_cross_package_propagates.nim",
      "libs/repro_solver/tests/t_explainer_chosen_basic.nim",
      "libs/repro_solver/tests/t_explainer_chosen_cross_package.nim",
      "libs/repro_solver/tests/t_explainer_chosen_with_constraints.nim",
      "libs/repro_solver/tests/t_explainer_chosen_with_override.nim",
      "libs/repro_solver/tests/t_explainer_unsat_basic.nim",
      "libs/repro_solver/tests/t_explainer_unsat_version_range.nim",
      "libs/repro_solver/tests/t_semver_range_parsing.nim",
      "libs/repro_solver/tests/t_semver_satisfies.nim",
      "libs/repro_solver/tests/t_solve_unified_end_to_end.nim",
      "libs/repro_solver/tests/t_solve_unified_unsatisfiable.nim",
      "libs/repro_solver/tests/t_solve_variants_end_to_end.nim",
      "libs/repro_solver/tests/t_solve_variants_unsatisfiable.nim",
      "libs/repro_solver/tests/t_variant_encoder_bool_universe.nim",
      "libs/repro_solver/tests/t_variant_encoder_conflicts.nim",
      "libs/repro_solver/tests/t_variant_encoder_enum_universe.nim",
      "libs/repro_solver/tests/t_variant_encoder_priorities.nim",
      "libs/repro_solver/tests/t_variant_encoder_propagates.nim",
      "libs/repro_solver/tests/t_variant_encoder_requires.nim",
      "libs/repro_solver/tests/t_version_encoder_conditional_deps.nim",
      "libs/repro_solver/tests/t_version_encoder_constraints.nim",
      "libs/repro_solver/tests/t_version_encoder_transitive.nim",
      "libs/repro_solver/tests/t_version_encoder_universe.nim",
    ]),

  # Suite-Modernization M4, batch 1 (two groups, 21 members, 21 -> 2
  # binaries). Each is one whole `pureUnitConsolidationCandidates` group —
  # same owner, same dependency shape, same defines, same target OS — and each
  # was measured standalone and bundled before it was written here. The
  # numbers are in
  # `benchmarks/reports/reprobuild-suite-m4-consolidation-batch1.json`, and the
  # mutation runs that show the verification gates can fail — and fail
  # SEPARATELY, so no one of them is carrying the other two — are in that
  # file's `mutations` block, including the two that make THIS file's
  # `checkBundleLimits` refuse.
  #
  # TWO groups the batch deliberately does NOT contain, because both say
  # something a later batch needs to know:
  #
  #   * `libs/repro_lock_gen` (11 members, same owner, same dependency shape,
  #     and classified `pure unit` at the time) was the obvious next batch. Its
  #     shared fixture starts a REAL loopback TCP listener on a background
  #     thread. The purity predicate could not see that: it read the test's own
  #     import clause, and the reach was one hop away through
  #     `./nlf_m6_fixture`. Closing the predicate over repository-local path
  #     imports refuses that group and 20 other entries — see the note above
  #     `PURE_UNIT_FORBIDDEN_MODULES` in `scripts/reprobuild_suite_inventory.py`.
  #   * `libs/repro_cli_support` (5 members) was measured and then dropped:
  #     `test_m2_env_ps1_migration_clean.nim` fails 4 of its 8 cases STANDALONE
  #     on this tree, before any consolidation (`moUnknown` pins at line 211).
  #     A group carrying a red case cannot be evidence that consolidation
  #     preserved outcomes, whichever way it then behaves.
  #     RESOLVED: that file was retired rather than repaired — its red was an
  #     ambient-state artefact, not a defect (it drove the migrator against
  #     whatever `windows/toolchain-versions.env` the host resolved, so the
  #     same commit passed 8/8 with `METACRAFT_WORKSPACE_ROOT` set and failed
  #     4/8 without it). The account is in the M2 milestone of
  #     `reprobuild-specs/Realize-Closure-And-Catalog-Expansion.milestones.org`.
  #     The `libs/repro_cli_support` group is now free of the red case and can
  #     be reconsidered on its own merits by a later batch.

  PureUnitBundle(
    name: "bundle_repro_lock_files_pure_unit",
    members: @[
      "libs/repro_lock_files/tests/t_default_is_restrictive.nim",
      "libs/repro_lock_files/tests/t_inherited_default_is_traceable.nim",
      "libs/repro_lock_files/tests/t_multi_version_allowed_builds.nim",
      "libs/repro_lock_files/tests/t_opaque_consumption_never_refused.nim",
      "libs/repro_lock_files/tests/t_split_is_reported.nim",
      "libs/repro_lock_files/tests/t_two_versions_one_link_forbidden_errors.nim",
      "libs/repro_lock_files/tests/t_two_versions_separate_binaries_allowed.nim",
      "libs/repro_lock_files/tests/t_unification_attempted_before_splitting.nim",
    ]),

  PureUnitBundle(
    name: "bundle_repro_peer_cache_pure_unit",
    members: @[
      "libs/repro_peer_cache/tests/t_peer_cache_advertise_v2_codec_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_bearssl_ecdsa_smoke.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_cert_validity_window_enforced.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_codec_frame_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_codec_version_mismatch_rejected.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_cuckoo_filter_delete_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_cuckoo_filter_false_positive_rate.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_ecdsa_sign_verify_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_ecdsa_trust_anchor_file_format.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_event_stream_jsonl_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_self_signed_cert_round_trip.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_tier2_central_fallthrough.nim",
      "libs/repro_peer_cache/tests/t_peer_cache_tier2_eviction_policy.nim",
    ]),

  # Suite-Modernization M4, batch 2 (four groups, 22 members, 22 -> 4
  # binaries). Same discipline as batch 1: each bundle is one whole
  # `pureUnitConsolidationCandidates` group, re-derived from the tree at this
  # batch's base rather than carried forward, and every member was compiled and
  # executed STANDALONE before it was written here, so "the cases still pass"
  # is a comparison and not an assertion. The numbers, per member and per
  # bundle, are in
  # `benchmarks/reports/reprobuild-suite-m4-consolidation-batch2.json`.
  #
  # The first three are the groups batch 1's report named as next. The fourth
  # is the largest group still under `MaxBundleMembers`.
  #
  # Dependency shapes, recorded because the ledger asserts them against
  # `maxDependencyRoots` and an EMPTY list asserts nothing (batch 1's ledger
  # records `[]` for ONE of its two bundles —
  # `bundle_repro_lock_files_pure_unit`, whose eight members reach
  # `repro_lock_files` only through `./nlf_m8_fixture` and whose shape the
  # scan therefore reads as empty — which makes that assertion vacuous for
  # that bundle; `bundle_repro_peer_cache_pure_unit` correctly records
  # `['repro_peer_cache']`):
  # `['repro_lock_files']`, `['repro_core']`,
  # `['repro_core', 'repro_project_dsl']`, `['repro_dsl_stdlib']` — 1, 1, 2, 1
  # roots against a limit of 4.
  #
  # THREE groups this batch deliberately does NOT contain:
  #
  #   * `libs/repro_dsl_stdlib`'s OTHER group — 22 members, dependency shape
  #     `['repro_dsl_stdlib', 'repro_project_dsl']`, 322 static cases, and
  #     therefore the largest prize under the 24-member limit. It is the
  #     PACKAGE-DECLARATION family: `t_nde*`, `t_packaging_*`, `t_prefix_layout`
  #     and friends run `repro_project_dsl`'s `package` macro at module init.
  #     That is the same family whose from-source recipe cousins failed merged
  #     at 24 and passed at 16 (see the "Recipe group: the crossover" section
  #     of `benchmarks/reports/reprobuild-suite-m4-consolidation.md`), and the
  #     accumulating per-module solve underneath it is an unresolved product
  #     question, not a bundle-size one. The 13-member group below is the
  #     complement of exactly that: not one of its 13 members declares a
  #     top-level `package` block, and neither does the single helper one of
  #     them reaches by path import (`./packaging_test_support`, which imports
  #     `repro_project_dsl` but declares only procs).
  #     CORRECTED AT REVIEW: an earlier revision of this comment went on to
  #     say "nothing in that bundle runs the `package` macro at module init;
  #     every member of the 22-member group does". Both halves are false once
  #     the scan follows LIBRARY imports and not only path imports:
  #     `repro_dsl_stdlib/packages/*` modules declare top-level `package`
  #     blocks and arrive directly and through `catalog_registry` (now
  #     `package_registry`), so 5 of
  #     the 13 taken reach one and 21 of the 22 rejected do. The groups
  #     differ in density (5/13 vs 21/22), not in kind. What licenses taking
  #     the 13 is the measurement — every member run standalone first, the
  #     bundle exit 0 whole and 110/110 individually — not the taxonomy; the
  #     22 are deferred because nobody has measured them merged.
  #   * `libs/repro_cas_store` (5 members, 100 cases). Its recorded dependency
  #     shape is `['repro_cas_store', 'repro_core']`, and that shape does not
  #     mention the library through which its members actually share
  #     process-global state. `t_link_capability_probe.nim` calls
  #     `resetGlobalLinkCapabilityCache()` and asserts `globalProbeCount()`
  #     transitions on the global cache defined in
  #     `libs/repro_local_store/src/repro_local_store/link_capability.nim`,
  #     while its three group-mates drive that same global through
  #     `casMaterialize` -> `linkCapabilities`
  #     (`libs/repro_cas_store/src/repro_cas_store.nim:619`). The probe test
  #     resets before it asserts, so a failure is not certain — but the
  #     general point is worth the exclusion: `local_dependency_shape` records
  #     DIRECT imports, so "same dependency shape" is not a statement about
  #     shared process-global state, and this group needs its own evidence
  #     before it earns a process.
  #   * `libs/repro_system_apply` (3 members, 30 cases) was measured standalone
  #     for this batch and is CLEAN — 30/30 cases pass individually, exit 0
  #     whole. It is left out only to keep the batch at four groups; the
  #     per-member figures are in this batch's ledger under
  #     `groupsMeasuredAndDeferred`, so a later batch can consolidate it
  #     without re-measuring the "before" side.

  PureUnitBundle(
    name: "bundle_repro_lock_files_cli_pure_unit",
    members: @[
      "libs/repro_lock_files/tests/t_cli_binding_forms.nim",
      "libs/repro_lock_files/tests/t_declared_but_unbound_falls_back.nim",
      "libs/repro_lock_files/tests/t_doc_comment_attachment_rules.nim",
    ]),

  PureUnitBundle(
    name: "bundle_repro_core_pure_unit",
    members: @[
      "libs/repro_core/tests/t_convention_attribution.nim",
      "libs/repro_core/tests/t_edge_determinism_vocabulary.nim",
      "libs/repro_core/tests/t_smoke_repro_core.nim",
    ]),

  PureUnitBundle(
    name: "bundle_repro_core_dep_scanners_pure_unit",
    members: @[
      "libs/repro_core/tests/t_cpp_dep_scanner.nim",
      "libs/repro_core/tests/t_rust_dep_scanner.nim",
      "libs/repro_core/tests/t_show_conventions_manual_deps.nim",
    ]),

  PureUnitBundle(
    name: "bundle_repro_dsl_stdlib_catalogs_pure_unit",
    members: @[
      "libs/repro_dsl_stdlib/tests/t_c1_catalog_round_trip.nim",
      "libs/repro_dsl_stdlib/tests/t_c1_dsl_realize_hash.nim",
      "libs/repro_dsl_stdlib/tests/t_c2_apt_index.nim",
      "libs/repro_dsl_stdlib/tests/t_c2_recursive_identity.nim",
      "libs/repro_dsl_stdlib/tests/t_catalog_claude_code_not_in_stdlib.nim",
      "libs/repro_dsl_stdlib/tests/t_catalog_launcher_toolchain.nim",
      "libs/repro_dsl_stdlib/tests/t_d2_dnf_index.nim",
      "libs/repro_dsl_stdlib/tests/t_d2_pacman_index.nim",
      "libs/repro_dsl_stdlib/tests/t_m67_bulk_catalog.nim",
      "libs/repro_dsl_stdlib/tests/t_m8_bulk_catalog.nim",
      "libs/repro_dsl_stdlib/tests/t_packaging_wrapper_vars_match_flake.nim",
      "libs/repro_dsl_stdlib/tests/t_smoke_catalog_audit_m29.nim",
      "libs/repro_dsl_stdlib/tests/t_smoke_configurables.nim",
      "libs/repro_dsl_stdlib/tests/t_versioned_provisioning_schema.nim",
    ]),
]

type
  TargetOs = enum
    ## Bootstrap-And-Self-Build B4: per-test target-OS guard. ``soAny``
    ## (the default) means the test compiles on every supported host;
    ## ``soMacosArm64`` means the test carries platform-conditional
    ## flags (today: the HCR codesign workaround) that the build edge's
    ## runtime body activates only when the cross-target is
    ## aarch64-darwin. The runtime guard sits in ``repro.nim``; the
    ## generator only stamps the field.
    soAny, soMacosArm64

  TestEdge = object
    source: string        # repo-relative path to the .nim file
    binary: string        # repo-relative output path
    identName: string     # Nim identifier for the let-binding
    needsProviderMode: bool
    needsSsl: bool        # M6: carries --define:ssl (HTTPS transport gate)
    needsMissingJsonEvidenceTest: bool
    needsSoftwareRootTestTrust: bool
      ## Carries ``--define:reproAttestSoftwareRootTestTrust``. See
      ## ``needsSoftwareRootTestTrustDefine`` below.
    requiresReproBinary: bool
      ## Bootstrap-And-Self-Build B3: ``true`` when running the test
      ## ends up executing ``./build/bin/repro``. When set, ``repro.nim``
      ## declares the engine-built ``build/bin/repro`` artifact as a
      ## typed input on the test's EXECUTE edge so (a) the engine builds
      ## ``repro`` before the test runs and (b) a change to the binary
      ## invalidates the test's execute-edge cache entry instead of
      ## letting the engine serve the test as up to date against a
      ## stale CLI.
      ##
      ## Detection follows the test's transitive in-repo import closure
      ## (``scripts/repro_binary_reachability.nim``) rather than reading
      ## the test file alone, because roughly thirty tests reach the CLI
      ## only through ``repro_test_support.prepareMonitorTools`` and the
      ## ``tests/e2e`` helper modules and spell no path of their own.
    requiresMonitorShim: bool
      ## ``true`` when running the test needs the graph-built monitor shim
      ## (``build/lib/librepro_monitor_shim.<ext>``) on disk. When set,
      ## ``repro.nim`` declares the shim as a typed input on the test's
      ## EXECUTE edge and orders it after
      ## ``reprobuild.test_fixtures.monitor_shim``, so a narrow selection
      ## of the test builds the shim first and a rebuilt shim re-runs it.
      ## Decided by the same import-closure analysis as
      ## ``requiresReproBinary`` (``rtMonitorShim``); see
      ## ``scripts/repro_binary_reachability.nim``.
    extraPassC: seq[string]
      ## Bootstrap-And-Self-Build B4: per-test ``--passC:`` flags. The
      ## generator emits one entry per ``--passC:<value>`` flag the
      ## build edge should pass to ``nim c`` (and on through to the
      ## C backend). Today this covers the macOS-arm64 HCR codesign
      ## workaround on three specific tests; the field is empty for
      ## everything else.
    extraPassL: seq[string]
      ## Bootstrap-And-Self-Build B4: per-test ``--passL:`` flags;
      ## same shape and semantics as ``extraPassC`` but for the
      ## linker side.
    targetOs: TargetOs
    selfInterposes: bool
      ## Bootstrap-And-Self-Build B4: per-test target-OS guard for the
      ## ``extraPassC`` / ``extraPassL`` activation. See ``TargetOs``.
    group: string
      ## Test-Binary-Grouping M2: the group binary stem this source's cases
      ## are compiled into, or "" when it keeps its own binary. Decided by
      ## ``ct_test_nim_unittest/grouping.planGroups``; see ``assignGroups``.
    singleReason: string
      ## Why the source keeps its own binary; "" when it is grouped.

proc needsMissingJsonEvidenceTestDefine(path: string): bool =
  ## Put the private report-reader seam on the compile edge so it is active
  ## before any import, and consolidation sees this as a flagged test.
  path == "tests/unit/t_missing_json_evidence.nim"

proc needsSslDefine(path: string): bool =
  ## Windows-Runner-Binary-Cache-Deploy M6/M7: the HTTPS gates exercise the
  ## real TLS transport (server-side ``when defined(ssl)`` accept loop +
  ## client-side https), so their build edges must carry ``--define:ssl``.
  ## Matched by path so the generated diff is explicit. The OpenSSL ``-L``
  ## is supplied by the dev-shell ``NIX_LDFLAGS`` during the engine test
  ## build (a plain ``-d:ssl`` compile links in the reprobuild dev shell
  ## without an explicit ``--passL``).
  ##
  ##   * M6: the server HTTPS + publish-authz gate.
  ##   * M7 (prereq a+b): the end-to-end consumer gate — it drives the
  ##     ssl-enabled http_pool substitute path (M4 over TLS) AND the
  ##     deploy-agent's ssl ``defaultHttpGet`` (M5 over TLS), so it too must
  ##     compile with ``-d:ssl`` (the same mechanism the packaged ``repro``
  ##     binary now uses via ``apps/entrypoints.txt``).
  ##   * The binary-cache client's post-connect deadlines: it bounds a TLS
  ##     handshake against a peer that accepts and never answers, which
  ##     only an ssl-enabled http_pool performs.
  ##   * The Nimble index generator's tests: the generator follows an
  ##     origin's redirects itself, over TLS, before git fetches, and its
  ##     tests serve their origins over real HTTPS.
  ##   * The Nimble source fetch's tests: mirrors and forge archives are read
  ##     over real HTTPS, by the fetch's own TLS client.
  ##   * The registry crate fetch's tests: mirrors and the origin are read
  ##     over real HTTPS through the same client.
  ##   * The CLI's Nimble catalog tests (`test_npc_*`): their fixtures serve
  ##     origins and mirrors over the same HTTPS listener, and the server side
  ##     of it compiles only with `ssl` defined.
  ##   * Cargo's plan shared across checkouts, and the proc-macro cross-target
  ##     case: each realizes the store-root Rust toolchain through the
  ##     registry crate fetch's test support (`store_root_rust`), which
  ##     imports the same HTTPS fixtures.
  ##   * The switch that skips the certificate check: its peer is an HTTPS
  ##     server on loopback, read through ``http_pool`` in-process.
  ##   * The https clients' host-name check: its peers are HTTPS servers on
  ##     loopback with certificates for right and wrong names.
  ##   * The redirected digest file of a pinned Nim: its peers are HTTPS
  ##     listeners, since a redirect is followed to `https` only.
  path.endsWith("/t_repro_binary_cache_https_publish_authz.nim") or
    path.endsWith("/test_rqe_cg5_plan_edge_shared_across_checkouts.nim") or
    path.endsWith("/t_rqe_cg5_proc_macro_cross_target.nim") or
    path.endsWith("/t_repro_https_cache_end_to_end.nim") or
    path.endsWith("/t_cache_reads_are_bounded.nim") or
    path.endsWith("/t_a_redirected_digest_comes_only_from_named_hosts.nim") or
    path.endsWith("/t_the_insecure_switch_counts_for_the_binary_cache_only.nim") or
    path.endsWith("/t_https_clients_check_the_server_host_name.nim") or
    path.contains("libs/repro_nimble_generator/tests/") or
    path.contains("libs/repro_nimble_fetch/tests/") or
    path.contains("libs/repro_cargo_fetch/tests/") or
    path.contains("libs/repro_cli_support/tests/test_npc_")

proc needsSoftwareRootTestTrustDefine(path: string): bool =
  ## Five attestation gates are compiled with
  ## ``--define:reproAttestSoftwareRootTestTrust``, which is what brings
  ## the chain evaluator and report driver that recognise a
  ## software-root test hierarchy's critical marker into existence.
  ##
  ## Matched by path, so the generated diff is explicit and so the set of
  ## binaries carrying that define is one list somebody has to edit on
  ## purpose. The first two have a companion gate that is deliberately
  ## NOT in this list: those assert that the symbols do not compile,
  ## which only means anything in a build that did not ask for them. The
  ## three inference gates have no such companion, and that is said here
  ## rather than left to be inferred from the list's shape.
  ##
  ## The rule fails closed, by two different mechanisms, and the
  ## difference matters to whoever edits this list next:
  ##
  ##   * The first two CALL a symbol that a build without the define does
  ##     not have, so dropping them from this list is a compile error
  ##     about a missing identifier.
  ##   * The three inference gates call ``evaluateInferenceStatement``,
  ##     which exists in every build and merely *loses an arm* without
  ##     the define — so dropping one of them from this list would have
  ##     produced a RUN-TIME failure that reads like a defect in the code
  ##     under test. Each therefore carries its own
  ##     ``static: doAssert defined(reproAttestSoftwareRootTestTrust)``,
  ##     which turns that back into a compile error naming the define.
  ##
  ## Either way a rename cannot quietly drop a binary out of the list and
  ## leave it green.
  path.endsWith("/t_e2e_software_root_attestation_roundtrip.nim") or
    path.endsWith("/t_e2e_local_attestation_emulator_all_protocol_paths.nim") or
    path.endsWith("/t_e2e_authenticated_inference_local_and_cloud.nim") or
    path.endsWith("/t_authenticated_inference_binding_mutations.nim") or
    path.endsWith("/t_inference_commitment_is_hiding_and_binding.nim")

proc isProviderModePath(path: string): bool =
  ## Mirrors ``scripts/run_tests.sh`` lines ~128-167. ``path`` is a
  ## repo-relative path with forward slashes.
  let p = path
  if p.startsWith("libs/repro_standard_provider/tests/") or
     "/libs/repro_standard_provider/tests/" in p:
    return true
  # Named-Targets M1 + Typed-Outputs M1 engine-test gates: any
  # t_engine_implicit_*, t_engine_multiple_outputs_*,
  # t_engine_target_export_*, t_engine_typed_output_*, or
  # t_engine_method_call_on_typed_field_* file under
  # libs/repro_build_engine/tests/ needs the define.
  for prefix in [
    "libs/repro_build_engine/tests/t_engine_implicit_",
    "libs/repro_build_engine/tests/t_engine_multiple_outputs_",
    "libs/repro_build_engine/tests/t_engine_target_export_",
    "libs/repro_build_engine/tests/t_engine_typed_output_",
    "libs/repro_build_engine/tests/t_engine_method_call_on_typed_field_",
  ]:
    if p.startsWith(prefix):
      return true
  # These tests also drive ``buildPackageFragment`` directly and must execute
  # their provider-mode bodies rather than registering a skipped fallback.
  for exact in [
    "tests/e2e/local-build-engine/t_repro_build_ambiguous_target_diagnostic.nim",
    "tests/e2e/local-build-engine/t_repro_build_qualified_target_resolves.nim",
    "tests/e2e/local-build-engine/t_repro_build_unselected_omits_consumers_of_excluded_members.nim",
    "tests/integration/t_hcr_native_library_prerequisite.nim",
    "tests/unit/t_configure_build_tree_cleanup.nim",
    "tests/unit/t_constructor_fetch_tool_refs.nim",
    # Declares `go_package`'s edges through ``buildPackageFragment`` with a
    # provider project root, which is what makes the constructor's cache
    # paths absolute; both exist only under this define.
    "tests/integration/" &
      "t_edge_reading_a_shared_tool_cache_is_never_published_cross_host.nim",
    # Runs the Rust convention's emitter (``rustConvention().emitFragment``),
    # whose fallback path reaches ``buildPackageFragment``.
    "tests/integration/t_rust_mode_a_depfile_is_read_not_cached.nim",
    # Run the Rust convention's emitter over a crates.io workspace, whose
    # Mode A path (cargo's plan) and Mode B fallback both reach
    # ``buildPackageFragment``.
    "tests/integration/t_rqe_cg5_no_mixed_rlibs.nim",
    "tests/integration/t_rqe_cg5_plan_completes_to_cargos_argv.nim",
    "tests/integration/t_rqe_cg5_plan_edges_lower_isolated.nim",
    "tests/integration/t_rqe_cg5_registry_lift_graph_production.nim",
    "tests/integration/t_rqe_cg5_registry_lift_is_gated.nim",
    # Build a crates.io workspace with `repro build` through the same
    # support module, which imports the Rust convention.
    "tests/integration/test_rqe_cg5_fetch_edges_run_in_repro_build.nim",
    "tests/integration/test_rqe_cg5_refused_plan_builds_through_mode_b.nim",
    "tests/integration/test_rqe_cg5_plan_edge_builds_behind_the_cargo_shim.nim",
    # Builds its workspace for a foreign `--target` through the Rust
    # convention's plan mode (`rust_plan_mode`) and Mode B, which reach
    # ``buildPackageFragment``.
    "tests/integration/t_rqe_cg5_proc_macro_cross_target.nim",
    # Lower the plan edge from the Rust convention's real fragment
    # (`rqe_cg5_plan_edge_support.planEdges`).
    "tests/integration/" &
      "test_rqe_cg5_record_run_reads_no_host_tls_or_git_config.nim",
    "tests/integration/test_rqe_cg5_plan_edge_shared_across_checkouts.nim",
    "tests/unit/t_from_source_cabal_recognition.nim",
    "tests/unit/t_from_source_cargo_recognition.nim",
    "tests/unit/t_from_source_go_recognition.nim",
    "tests/unit/t_from_source_npm_recognition.nim",
    "tests/unit/t_install_mirror_optional_version.nim",
    "tests/unit/t_m9r83_install_mirror_action_shapes.nim",
    "tests/unit/t_library_stage_alias.nim",
    "tests/unit/t_vendor_manifest_evaluation_inputs.nim",
    # Measures the macro's module-init startup pass over a ``build:``
    # body, which the macro emits only under this define.
    "tests/unit/t_provider_startup_body_containment.nim",
    # Shared-Development-Services L1: drives ``buildPackageFragment`` and
    # ``buildPackageDevEnv`` directly, and asserts on ``servicePlaceholder``
    # -- all three exist only under this define.
    "libs/repro_project_dsl/tests/" &
      "t_service_lowers_typed_edges_into_the_graph_fragment.nim",
    # Drives ``buildPackageFragment`` and ``cliCompletionFilesOf``, which
    # exist only under this define, to read the completion edges' outputs.
    "libs/repro_project_dsl/tests/t_completion_edge_outputs.nim",
    # Shared-Development-Services L2: drives ``buildPackageDevEnv`` over a
    # fixture whose ``devEnv:`` body declares parameterised activities, and
    # asserts on ``servicePlaceholder`` -- the dev-env ``activity`` surface
    # itself (``proc activity(name: string)`` included) exists only under
    # this define.
    "libs/repro_project_dsl/tests/" &
      "t_activity_params_reach_the_services_they_declare.nim",
    # Shared-Development-Services L5: drives ``buildPackageDevEnv`` over a
    # fixture whose ``devEnv:`` activity reads configurables an
    # ``environment`` binds, and asserts on the argv of the service the
    # provider lowered -- ``buildPackageDevEnv`` and the generated
    # ``devEnv<Pkg>Package`` exist only under this define.
    "libs/repro_project_dsl/tests/" &
      "t_l5_environment_reaches_the_service_argv.nim",
    # Shared-Development-Services L8: both drive ``buildPackageDevEnv``
    # over a fixture whose ``devEnv:`` activity declares contribution
    # points, and read the services the provider lowered --
    # ``buildPackageDevEnv``, ``ProviderGraphRequest`` and the generated
    # ``devEnv<Pkg>Package`` exist only under this define.
    "libs/repro_project_dsl/tests/" &
      "t_l8_contribution_operation_is_a_second_axis.nim",
    "libs/repro_project_dsl/tests/" &
      "t_l8_typed_service_facts_reach_the_dev_env_artifact.nim",
    "libs/repro_project_dsl/tests/" &
      "t_l9_supervision_facts_reach_the_dev_env_artifact.nim",
    # Shared-Development-Services D-SS11: drives ``buildPackageDevEnv``
    # over a fixture whose consumer packages resolve a shared service
    # through ``<package>.<service>.shared(...)``, and reads the
    # resolutions the provider lowered -- ``buildPackageDevEnv``,
    # ``ProviderGraphRequest`` and the generated ``devEnv<Pkg>Package``
    # exist only under this define.
    "libs/repro_project_dsl/tests/" &
      "t_dss11_resolutions_reach_the_dev_env_artifact.nim",
    # Shared-Development-Services, reprobuild issue #498: drives
    # ``buildPackageDevEnv`` over a fixture whose two activities
    # contribute across each other, and reads the argv the provider
    # lowered -- ``buildPackageDevEnv``, ``ProviderGraphRequest`` and
    # the generated ``devEnv<Pkg>Package`` exist only under this
    # define.
    "libs/repro_project_dsl/tests/" &
      "t_dss498_cross_activity_contribution_is_order_independent.nim",
    # Shared-Development-Services F1: drives ``buildPackageDevEnv`` and
    # reads ``DevEnvResult.actions``, the channel that only exists on
    # the provider's own return.
    "libs/repro_project_dsl/tests/" &
      "t_dssf1_dev_env_actions_reach_the_caller.nim",
    # Shared-Development-Services J-2: drives ``buildPackageDevEnv``
    # over a two-owner / two-resolver fixture and reads the resolutions
    # the provider lowered.
    "libs/repro_project_dsl/tests/" &
      "t_dssj2_two_resolvers_do_not_collide.nim",
  ]:
    if p == exact:
      return true
  return false

proc toForward(path: string): string =
  result = path.replace('\\', '/')

proc identFromBasename(stem: string): string =
  ## Map a test-file stem (e.g. ``t_engine_action_create_dyndep``) to a
  ## valid Nim identifier suitable for a ``let _<stem> = ...`` binding.
  ## We prefix with an underscore so the binding doesn't collide with
  ## any user-facing symbol and the unused-warning is muted.
  result = "_"
  for ch in stem:
    if ch.isAlphaNumeric() or ch == '_':
      result.add(ch)
    else:
      result.add('_')

const
  DeclaredSourceRoots* = ["tests", "libs", "tools", "recipes", "apps"]
    ## The roots walked for Nim test sources.
    ##
    ## MUST equal ``DECLARED_SOURCE_ROOTS`` in
    ## ``scripts/reprobuild_suite_inventory.py``. Not "should": the parity
    ## artifact below is generated from this list and checked against that
    ## one, so a root added to only one of the two is a gate failure that
    ## names both files, not a silent blind spot.

  DeclaredSourceSkipPrefixes* = ["tests/fixtures/"]
    ## Spec exhibits and staged trees. Their per-fixture ``tests/t_*.nim``
    ## files mimic real test binaries and cannot compile against the live
    ## engine, so neither this generator nor the gate may enrol them. MUST
    ## equal ``DECLARED_SOURCE_SKIP_PREFIXES`` in the inventory script; the
    ## alternative is ~741 permanent false positives on one side or ~741
    ## permanent build failures on the other.

proc isTestShapedSource*(rel: string): bool =
  ## THE shape rule: is ``rel`` (a repo-relative, forward-slashed path) a
  ## reprobuild Nim test source?
  ##
  ## ONE RULE, TWO IMPLEMENTATIONS, AND WHY THAT IS NOW SAFE
  ##
  ## This used to be five per-root predicates, each with its own shape
  ## requirement — ``tests/`` accepted only the ``t_`` stem, ``libs/``,
  ## ``tools/`` and ``apps/`` required the ``tests`` directory at exactly
  ## ``<root>/<name>/tests/``, ``recipes/`` accepted anything at depth 3. The
  ## gate that audits this walk (``--check-declared-sources``) asks the
  ## broader question instead: a ``t_``/``test_``-stemmed ``.nim`` file in a
  ## directory named ``tests`` at ANY depth, or anywhere under ``recipes/``.
  ##
  ## The two agreed on the tree as it stood, and on nothing else. Every path
  ## the gate accepted and this walk refused would have been reported as an
  ## orphan that regenerating cannot enrol — a gate demanding a fix the
  ## contributor cannot perform, which is the single failure mode the rest of
  ## this machinery exists to avoid. ``tests/unit/test_foo.nim`` is such a
  ## path, and so is ``libs/<name>/<sub>/tests/t_foo.nim``; neither existed,
  ## and nothing stopped one being added.
  ##
  ## So the shape restrictions are gone and this is the gate's rule. The gate
  ## does NOT thereby become a copy of a predicate it audits in the sense its
  ## own block comment warns about: that warning is about reproducing a
  ## NARROWER rule and inheriting its blind spot, and there is no narrower
  ## rule left to reproduce. What the gate still measures independently is
  ## everything that is not shape — whether ``repro_tests.nim`` was
  ## regenerated at all, whether a candidate was dropped further down this
  ## file (``discoverTests`` drops a binary-stem collision with only a stderr
  ## line), and whether bundle membership is bookkept correctly.
  ##
  ## Drift between the two implementations is caught by measurement, not by
  ## hope: ``renderShapeParity`` below classifies a synthetic corpus of path
  ## shapes with THIS proc, the result is checked in, and
  ## ``--check-shape-parity`` re-derives the same corpus and re-classifies it
  ## with the Python rule. Any path the two answer differently fails that
  ## gate and names both files.
  if not rel.endsWith(".nim"):
    return false
  let stem = rel.splitFile().name
  if not (stem.startsWith("t_") or stem.startsWith("test_")):
    return false
  let segments = rel.split('/')
  if segments.len < 2:
    return false
  if segments[0] == "recipes":
    # The recipes' own convention puts ``test_<pkg>_source.nim`` beside the
    # recipe with no ``tests/`` directory at all. ``recipes/sandbox-tools/
    # test_sandbox_tools.nim`` sat there for months with 12 passing cases
    # that nothing executed, because the old rule demanded
    # ``recipes/packages/source/<pkg>/`` and said nothing when a file missed
    # that shape.
    return segments.len >= 3
  # A directory named ``tests`` anywhere above the file. This is what keeps
  # an ordinary library module that happens to start with ``test_`` out —
  # ``libs/ct_test_interface/src/ct_test_interface/
  # test_execution_extension.nim`` is a module, not a test, and lives under
  # ``src/``.
  "tests" in segments[0 ..< segments.high]

proc walkAcceptsSource*(rel: string): bool =
  ## Would the walk below enrol ``rel``? Root membership and the shared skip
  ## prefixes, then the shape rule. This is the function the parity artifact
  ## records, because it is the whole of what "the generator would pick this
  ## up" means.
  let segments = rel.split('/')
  if segments.len < 2:
    return false
  var rooted = false
  for root in DeclaredSourceRoots:
    if segments[0] == root:
      rooted = true
      break
  if not rooted:
    return false
  for prefix in DeclaredSourceSkipPrefixes:
    if rel.startsWith(prefix):
      return false
  isTestShapedSource(rel)

proc walkRoot(repoRoot, dir: string;
              accept: proc (rel: string): bool): seq[string] =
  result = @[]
  let abs = repoRoot / dir
  if not dirExists(abs):
    return
  for path in walkDirRec(abs, relative = true):
    let rel = (dir / path).toForward()
    if accept(rel):
      result.add(rel)

proc legacySingleFileScan(repoRoot, rel: string): bool =
  ## The pre-existing per-file substring scan, kept ONLY as a superset
  ## guard on top of the reachability analysis.
  ##
  ## It is not the primary signal any more, and it is demonstrably
  ## imprecise in both directions. It misses every test that reaches the
  ## CLI through a helper (that is the hole this file's caller now
  ## closes), and it over-fires on tests that merely NAME the path in a
  ## comment, or that name a DIFFERENT binary whose path happens to have
  ## ``build/bin/repro`` as a prefix (``build/bin/repro_test_runner``).
  ##
  ## It is retained because the two error directions are not symmetric.
  ## Over-declaring a typed input costs a slightly larger action-cache
  ## key on one edge. UNDER-declaring means the execute edge is not
  ## invalidated when ``build/bin/repro`` is rebuilt, so the engine
  ## serves the test from the action cache as up to date while the
  ## binary it exercises changed underneath it. Dropping this scan would
  ## require proving, one by one, that each test it alone classifies
  ## does not use the CLI; ORing it in costs 5 over-declared edges out of
  ## 1374 and cannot introduce a stale serve.
  let abs = repoRoot / rel
  try:
    let content = readFile(abs)
    return ("build/bin/repro" in content) or
           ("build\\bin\\repro" in content) or
           ("reproBin" in content and (
             "execCmdEx" in content or
             "runShell" in content or
             "runWithRunquotaOnPath" in content))
  except IOError, OSError:
    return false

const SelfInterposingTestStems = [
  "t_stackable_hooks_extracted_process_tree",
  "t_m9r40_1_probe_clean_env",
  "test_monitor_finish_is_pooled"
]
  ## Tests that perform ``LD_PRELOAD`` interposition THEMSELVES, and so cannot
  ## be observed by the engine's io-monitor: two interposers on the same libc
  ## entry points re-enter each other and livelock. Their execute edges get a
  ## GENERATED DEPFILE (``fs.unmonitorableActionDepfile`` feeding
  ## ``makeDepfilePolicy``) as their dependency evidence instead of monitoring.
  ## See the long note at the execute-edge call site in ``repro.nim`` for the
  ## obligation this carries and for the intended end state.
  ##
  ## Deliberately an explicit list rather than sniffed from source text: a
  ## heuristic matching any file mentioning "LD_PRELOAD" would silently opt
  ## tests OUT of dependency tracking as a side effect of a comment. Four
  ## other test files mention it without injecting a shim and must keep
  ## normal monitoring. Adding a stem here should be justified in review.

proc isSelfInterposingTestStem(stem: string): bool =
  for candidate in SelfInterposingTestStems:
    if candidate == stem:
      return true
  false

proc detectReproBinaryUsage(reach: Reachability; repoRoot, rel: string): bool =
  ## Bootstrap-And-Self-Build B3: ``true`` when running this test ends up
  ## executing the engine-built ``build/bin/repro``.
  ##
  ## The answer comes from ``scripts/repro_binary_reachability.nim``,
  ## which follows the test's transitive in-repo import closure and the
  ## symbol references inside it, so a test that reaches the CLI only
  ## through a shared helper (``prepareMonitorTools``, the ``tests/e2e``
  ## helper modules) is classified correctly. See that module's header
  ## for the algorithm and for the failure modes it still has.
  reach.needsReproBinary(rel) or legacySingleFileScan(repoRoot, rel)

proc isHcrTestStem(stem: string): bool =
  for known in HcrTestStems:
    if stem == known:
      return true
  false

proc bundleSourcePath(bundle: PureUnitBundle): string =
  BundleRoot & "/" & bundle.name & ".nim"

proc renderBundleSource(bundle: PureUnitBundle): string =
  ## Emit the shared binary's source: one quoted relative ``import`` per
  ## member and nothing else.
  ##
  ## ``import`` rather than ``include`` is load-bearing. Included files share
  ## one module scope, so the first two members that both declare a top-level
  ## ``ExpectedUrl`` would collide and the bundle would not compile. Importing
  ## keeps each member in its own module scope; ``suite`` / ``test`` register
  ## into ``unittest``'s process-wide tables during the importer's module
  ## initialization, which is what makes one binary carry every member's cases.
  ##
  ## The paths are quoted because Nim's dotted import syntax cannot express a
  ## directory containing ``-`` (``recipes/packages/source/adwaita-icon-theme``
  ## parses as subtraction).
  result = "# AUTO-GENERATED by scripts/generate_test_edges.nim — " &
    "do not edit by hand.\n"
  result.add("# Regenerate with: nim r scripts/generate_test_edges.nim\n")
  result.add("#\n")
  result.add("# Suite-Modernization M4 shared pure-unit binary. Each import\n")
  result.add("# below contributes its module's ``suite``/``test`` cases to\n")
  result.add("# this one binary; every case stays individually addressable\n")
  result.add("# through ``--run \"suite::test\"`` because the protocol's case\n")
  result.add("# names are unique suite-wide and never depended on the binary\n")
  result.add("# boundary. Membership is declared in the generator's\n")
  result.add("# ``PureUnitBundles`` table; see the rationale there before\n")
  result.add("# adding a member.\n")
  result.add("\n")
  let upDir = block:
    var ups = ""
    for _ in BundleRoot.split('/'):
      ups.add("../")
    ups
  for member in bundle.members:
    result.add("import \"" & upDir & member[0 ..< member.len - 4] & "\"\n")

proc ownerOf(member: string): string =
  ## The consolidation-group owner of a member path: ``libs/<lib>`` for a
  ## library-local test, the containing directory otherwise. Same rule the
  ## inventory's ``TestSpec.owner`` uses, restated here because the generator
  ## must not import Python to check its own table.
  let parts = member.split('/')
  if parts.len >= 2 and parts[0] == "libs":
    parts[0] & "/" & parts[1]
  else:
    member.parentDir()

proc checkBundleLimits(repoRoot: string) =
  ## Refuse to emit a bundle that breaks a stated limit.
  ##
  ## This runs BEFORE anything is written, and it quits rather than warns. A
  ## warning on a generator whose output is checked in is a warning nobody
  ## reads: the diff lands, the bundle compiles, and the limit is discovered
  ## by the failure it was supposed to prevent.
  var seenMembers = initHashSet[string]()
  var failures: seq[string] = @[]
  for bundle in PureUnitBundles:
    if bundle.members.len < 2:
      failures.add(bundle.name & ": " & $bundle.members.len &
        " member(s); a bundle of one removes no binary and buys nothing")
    if bundle.members.len > MaxBundleMembers:
      failures.add(bundle.name & ": " & $bundle.members.len &
        " members exceeds MaxBundleMembers=" & $MaxBundleMembers)
    var owners = initHashSet[string]()
    for member in bundle.members:
      owners.incl(ownerOf(member))
      if member in seenMembers:
        failures.add(bundle.name & ": '" & member &
          "' is a member of more than one bundle; its cases would be " &
          "compiled and counted twice")
      seenMembers.incl(member)
      if not fileExists(repoRoot / member):
        failures.add(bundle.name & ": member '" & member & "' does not exist")
      if member.startsWith(BundleRoot):
        failures.add(bundle.name & ": member '" & member &
          "' is itself a bundle")
    if owners.len > MaxBundleOwners:
      var names: seq[string] = @[]
      for owner in owners:
        names.add(owner)
      names.sort()
      failures.add(bundle.name & ": spans " & $owners.len & " owners (" &
        names.join(", ") & "); MaxBundleOwners=" & $MaxBundleOwners)
  if failures.len > 0:
    stderr.writeLine("generate_test_edges: pure-unit bundle limits violated:")
    for failure in failures:
      stderr.writeLine("  " & failure)
    quit(1)

proc writeBundleSources(repoRoot: string): int =
  ## Materialise every bundle source. Returns the number of files written
  ## (0 when all are already up to date), so the run stays idempotent and a
  ## no-op regeneration produces no diff.
  result = 0
  if PureUnitBundles.len == 0:
    return
  checkBundleLimits(repoRoot)
  createDir(repoRoot / BundleRoot)
  for bundle in PureUnitBundles:
    let path = repoRoot / bundleSourcePath(bundle)
    let content = renderBundleSource(bundle)
    let existing = if fileExists(path): readFile(path) else: ""
    if existing != content:
      writeFile(path, content)
      inc result

proc bundledMembers(): HashSet[string] =
  ## Every source folded into some bundle. These must NOT also be emitted as
  ## their own TestSpec: doing so would compile each member twice and count
  ## its cases twice, which is exactly the double-count the inventory's
  ## catalog authority exists to prevent.
  result = initHashSet[string]()
  for bundle in PureUnitBundles:
    for member in bundle.members:
      result.incl(member)

proc discoverTests(repoRoot: string): seq[TestEdge] =
  result = @[]
  var seenBinaries = initHashSet[string]()
  let bundled = bundledMembers()

  var candidates: seq[string] = @[]
  # One predicate, every root. The roots come from the same list the parity
  # artifact is generated from, so adding a root here cannot silently fail to
  # reach the gate's side.
  for root in DeclaredSourceRoots:
    candidates.add(walkRoot(repoRoot, root, walkAcceptsSource))
  for bundle in PureUnitBundles:
    candidates.add(bundleSourcePath(bundle))

  # Deterministic sort by source path so the generated file diffs
  # cleanly across runs.
  candidates.sort()

  # One whole-closure reachability pass, seeded with the discovered test
  # files. Everything they import (transitively, inside this repo) is
  # parsed once and shared by every classification below.
  let reach = analyze(repoRoot, candidates)
  let shimReach = analyze(repoRoot, candidates, rtMonitorShim)

  for rel in candidates:
    if rel in bundled:
      # Folded into a shared binary; the bundle's own spec carries its cases.
      continue
    let stem = rel.splitFile().name
    let binary = BinaryRoot & "/" & stem
    if binary in seenBinaries:
      # Basename collision — surface to stderr so the operator can
      # disambiguate (the binary file would silently overwrite at
      # runtime). The generator deliberately does NOT mangle the name
      # to preserve the current ``scripts/run_tests.sh`` convention; an
      # explicit failure mode is preferable to a silent overwrite.
      stderr.writeLine("generate_test_edges: collision on '" & stem &
        "' (already seen for binary '" & binary & "'; current source: " &
        rel & ")")
      continue
    seenBinaries.incl(binary)
    var extraPassC: seq[string] = @[]
    var extraPassL: seq[string] = @[]
    var targetOs = soAny
    let selfInterposes = isSelfInterposingTestStem(stem)
    if isHcrTestStem(stem):
      extraPassC = @[HcrExtraPassC]
      extraPassL = @[HcrExtraPassL]
      targetOs = soMacosArm64
    result.add(TestEdge(
      source: rel,
      binary: binary,
      identName: identFromBasename(stem),
      needsProviderMode: isProviderModePath(rel),
      needsSsl: needsSslDefine(rel),
      needsSoftwareRootTestTrust: needsSoftwareRootTestTrustDefine(rel),
      needsMissingJsonEvidenceTest: needsMissingJsonEvidenceTestDefine(rel),
      requiresReproBinary: detectReproBinaryUsage(reach, repoRoot, rel),
      requiresMonitorShim: shimReach.needsMonitorShim(rel),
      extraPassC: extraPassC,
      extraPassL: extraPassL,
      targetOs: targetOs,
      selfInterposes: selfInterposes))

proc definesFor(edge: TestEdge): seq[string] =
  ## The ``-d:`` list a source compiles with, in the order the table records.
  if edge.needsProviderMode: result.add("reproProviderMode")
  if edge.needsSsl: result.add("ssl")
  if edge.needsMissingJsonEvidenceTest:
    result.add("reproMissingJsonEvidenceTest")
  if edge.needsSoftwareRootTestTrust:
    result.add("reproAttestSoftwareRootTestTrust")
  if edge.source in ["tests/unit/t_source_fetch_tool_metadata.nim",
                     "tests/unit/t_install_mirror_tool_metadata.nim"]:
    result.add("reproInterfaceMode")
  # The record-store trust seam: lets an unprivileged test own the pinned
  # trust and signers files a product build requires to be root's.
  if edge.source ==
      "libs/repro_lock_store/tests/t_store_trust_verifies_commits_on_read.nim":
    result.add("reproStoreTrustTestSeam")
  # RunQuota's client-library test knobs (`RUNQUOTA_TEST_DAEMON_MINOR`), which
  # a shipped binary never reads: this case makes the client meet a daemon
  # older than sub-leases the way RunQuota's own tests do.
  if edge.source ==
      "tests/integration/t_repro_runquota_refuses_a_daemon_without_sub_leases.nim":
    result.add("runquotaTestKnobs")

# ---------------------------------------------------------------------------
# Test-Binary-Grouping M2: which sources share a binary.
#
# The PLAN (membership, chunking, naming) is ``planGroups`` in
# ``ct_test_nim_unittest/grouping``, a pure function. What lives here is the
# part that needs the tree: each source's compile-option key, and the reasons a
# source must keep its own binary that only reading files can establish. The
# result is stamped into ``repro_tests.nim`` (``group`` / ``singleReason``) so
# the recipe, the suite inventory and the binary pruner all read one answer.
# ---------------------------------------------------------------------------

const
  RecipeSpecialCasedSources = [
    # ``repro.nim`` gives these an execute edge that a group's could not
    # carry: the M4 bundle verifier consumes the bundle binaries; the per-case
    # fixture gate and the Agent Harbor fixture-failure gate EXECUTE their
    # subjects' own binaries by path; the opt-in layer source has a second,
    # named ``.live`` execute edge.
    # ``repro.nim`` asserts at graph-construction time that each of these is
    # single, so this list cannot drift from it silently.
    ("tests/integration/t_m4_pure_unit_consolidation.nim",
     "its execute edge consumes every pure-unit bundle binary"),
    ("tests/integration/" &
       "t_when_each_case_runs_alone_no_fixture_outlives_its_process.nim",
     "it executes its subjects' own binaries by path"),
    ("tests/integration/t_agent_harbor_fixture_failure_fails_the_case.nim",
     "it executes its subjects' own binaries by path"),
    ("tests/integration/t_pcr_composite_matches_tpm.nim",
     "it has a second, opt-in-layer execute edge"),
    # Added on fix/bootstrap-guard-ignores-build-output (164fa306cf), whose
    # recipe puts this source's own compile edge in the `test` collection;
    # listed here ahead of that branch so a merge of the two needs no
    # judgement.
    ("tests/integration/t_hcr_native_library_prerequisite.nim",
     "its own compile edge is a member of the test collection"),
  ]

  PerCaseFixtureGateSubjectsMirror = [
    "libs/repro_cas_store/tests/t_cas_ingest_link.nim",
    "libs/repro_cas_store/tests/t_cas_link_mutation_safety.nim",
    "libs/repro_cas_store/tests/t_cas_materialize_link.nim",
    "libs/repro_cas_store/tests/t_cas_store_occupancy_cost.nim",
    "libs/repro_cas_store/tests/t_link_capability_facts.nim",
    "libs/repro_cas_store/tests/t_link_capability_probe.nim",
    "libs/repro_cli_support/tests/t_l5_environment_is_in_the_graph_cache_key.nim",
    "libs/repro_fs_facts/tests/t_fs_facts_conformance.nim",
    "libs/repro_resources/tests/t_l4_service_instance_identity_and_state.nim",
    "libs/repro_resources/tests/t_l5_environment_is_in_the_instance_key.nim",
    "tests/integration/t_auto_runquota_shared_per_user_daemon.nim",
    "tests/integration/t_cloud_adapter_launches_nothing_in_ci.nim",
    "tests/integration/t_inline_launch_refuses_unhostable_monitor_hosting.nim",
    "tests/integration/t_leaked_instance_is_reaped.nim",
    "tests/integration/t_measurement_manifest_cross_check.nim",
    "tests/integration/t_monitor_fault_fails_the_action_not_the_daemon.nim",
    "tests/integration/t_snp_evidence_reaches_the_verdict.nim",
    "tests/integration/t_snp_expectation_reaches_the_manifest.nim",
    "tests/integration/t_tarball_provisioning_cold_store_extractors.nim",
    "tests/integration/t_tdx_expectation_reaches_the_verifier.nim",
    "tests/integration/t_teardown_runs_on_failure_path.nim",
    "tests/integration/t_verify_e2e_mock.nim",
  ]
    ## ``PerCaseFixtureGateSubjects`` in ``repro.nim``. Mirrored rather than
    ## imported because the recipe cannot be imported by a script; the
    ## recipe's assertion is what keeps the two equal.

  AgentHarborFixtureFailureGateSubjectsMirror = [
    "tests/e2e/agent-harbor/t_e2e_agent_harbor_change_to_generation_and_remix.nim",
    "tests/e2e/agent-harbor/t_e2e_agent_harbor_combines_and_augments_remixes.nim",
    "tests/e2e/agent-harbor/t_e2e_agent_harbor_modifies_installed_source_package.nim",
    "tests/e2e/agent-harbor/t_e2e_agent_harbor_preview_accept_reject.nim",
  ]
    ## ``AgentHarborFixtureFailureGateSubjects`` in ``repro.nim``, mirrored
    ## for the same reason.

  SlowStartupSources = [
    # M1 measured 68 ms and 56 ms of module initialisation (recipe modules
    # whose ``package`` declarations register with the DSL at start-up);
    # every case of a group holding them paid ~120 ms. Spec, "Per-case
    # start-up overhead".
    "tests/unit/t_m9r5a_recipe_sweep_smoke.nim",
    "tests/unit/t_m9r5b_recipe_options_sweep.nim",
    # M2 measurement (module initialisation, median of 3 to 7 runs of an
    # unknown --run name, 923 grouped sources, 2026-10-26): every source over
    # the ~20 ms the spec sets. A group binary pays its members' module
    # initialisation on every case it runs; ``test_from_source_cmake_convention``
    # alone made each of its group's ~390 cases start 0.4 s slower.
    "libs/repro_standard_provider/tests/test_from_source_cmake_convention.nim", # 211 ms
    "libs/repro_agent_backend/tests/t_agent_ownership_and_checkout.nim", # 119 ms
    "libs/repro_tool_profiles/tests/t_tool_archive_missing_decompressor_is_named.nim", # 71 ms
    "libs/repro_standard_provider/tests/test_from_source_meson_convention.nim", # 29 ms
    "libs/repro_local_store/tests/t_prefix_owning_path.nim", # 23 ms
  ]

  ReferenceScanRoots = ["tests", "libs", "tools", "scripts", "apps", "recipes",
    ".github"]
  ReferenceScanRootFiles = ["repro.nim", "repro_recipe_support.nim",
    "Justfile", "config.nims"]
    ## ``repro_recipe_support.nim`` is the part of the recipe ``repro.nim``
    ## includes for the engine's compiles; it is the recipe's text as much
    ## as ``repro.nim`` is, so it is scanned, and excluded, alike.
  RecipeFiles = ["repro.nim", "repro_recipe_support.nim"]
  ReferenceScanExts = [".nim", ".nims", ".py", ".sh", ".ps1", ".yml",
    ".yaml", ".toml", ".txt"]

proc directoryConfigReason(repoRoot, source: string): string =
  ## Nim reads ``nim.cfg`` and ``config.nims`` from every parent directory of
  ## the main module. A group module lives under ``build/test-groups``, so a
  ## configuration file in a test directory (or between it and the root)
  ## would stop applying to that directory's sources when they are grouped.
  var dir = source.parentDir
  while dir.len > 0 and dir != ".":
    for name in ["nim.cfg", "config.nims"]:
      if fileExists(repoRoot / dir / name):
        return "directory config " & dir & "/" & name & " applies only " &
          "when the main module is under " & dir
    dir = dir.parentDir

proc scanReferencedStems(repoRoot: string; stems: HashSet[string]):
    Table[string, string] =
  ## stem -> the first file (sorted) that names ``test-bin/<stem>`` or the
  ## execute-edge id ``test_execute.<stem>``. Something runs or selects that
  ## binary by name, so it must keep existing under that name.
  result = initTable[string, string]()
  var files: seq[string]
  for root in ReferenceScanRoots:
    let abs = repoRoot / root
    if not dirExists(abs): continue
    for path in walkDirRec(abs, relative = true):
      let rel = (root / path).toForward()
      if rel.startsWith("tests/fixtures/") and "/.repro/" in rel: continue
      if "/build/" in rel or "/.nimcache/" in rel: continue
      if rel.splitFile.ext in ReferenceScanExts:
        files.add rel
  for f in ReferenceScanRootFiles:
    if fileExists(repoRoot / f): files.add f
  files.sort()
  for rel in files:
    var text = ""
    try: text = readFile(repoRoot / rel)
    except IOError, OSError: continue
    for marker in ["test-bin/", "test_execute."]:
      var at = text.find(marker)
      while at >= 0:
        var e = at + marker.len
        while e < text.len and (text[e].isAlphaNumeric or text[e] == '_'):
          inc e
        let stem = text[at + marker.len ..< e]
        if stem in stems and stem notin result:
          result[stem] = rel
        at = text.find(marker, e)
    # A test stem as a whole string literal in OTHER Nim / shell code:
    # ``const TargetTest = "t_x"`` followed by
    # ``".#reprobuild.test_execute." & TargetTest``, a stem list a runner
    # classifies against, a selector built at run time. Python is left out:
    # the inventory's tests name stems as DATA about sources, never as
    # binaries to run, and would keep ~50 sources single for nothing.
    let ext = rel.splitFile.ext
    # The recipe (``repro.nim`` and the file it includes) is excluded: every
    # test it names is either handled per source above (and asserted there)
    # or only gains typed inputs, which a group's execute edge takes the
    # union of.
    if rel notin RecipeFiles and
        (ext in [".nim", ".nims", ".sh", ".yml", ".yaml"] or rel == "Justfile"):
      let own = rel.splitFile.name
      var at = text.find('"')
      while at >= 0:
        let close = text.find('"', at + 1)
        if close < 0: break
        let literal = text[at + 1 ..< close]
        if literal != own and literal in stems and literal notin result:
          result[literal] = rel
        at = text.find('"', close + 1)

proc assignGroups(repoRoot: string; edges: var seq[TestEdge]) =
  ## Fill ``group`` / ``singleReason`` on every edge. See the block comment
  ## above; the rule list is the eligibility section of the M2 plan.
  var stems = initHashSet[string]()
  for e in edges: stems.incl e.source.splitFile.name
  let referenced = scanReferencedStems(repoRoot, stems)
  var specialReason = initTable[string, string]()
  for (src, why) in RecipeSpecialCasedSources: specialReason[src] = why
  for src in PerCaseFixtureGateSubjectsMirror:
    specialReason[src] = "the per-case fixture gate executes its binary by path"
  for src in AgentHarborFixtureFailureGateSubjectsMirror:
    specialReason[src] = "the Agent Harbor fixture-failure gate executes " &
      "its binary by path"
  # Test-Binary-Grouping M5: the groups the recipe names
  # (``repro_test_groups.nim``). A name that holds no test source is an
  # error: it is a recipe naming something that does not exist.
  var namedOf = initTable[string, string]()
  var known = initHashSet[string]()
  for e in edges: known.incl e.source
  for g in reprobuildNamedTestGroups:
    for m in g.members:
      if m notin known:
        stderr.writeLine("generate_test_edges: repro_test_groups.nim names " &
          m & " into group " & g.name & ", but it is not a test source")
        quit(1)
      if m in namedOf and namedOf[m] != g.name:
        stderr.writeLine("generate_test_edges: repro_test_groups.nim names " &
          m & " into both " & namedOf[m] & " and " & g.name)
        quit(1)
      namedOf[m] = g.name
  var candidates: seq[GroupCandidate]
  for e in edges:
    let stem = e.source.splitFile.name
    let abs = repoRoot / e.source
    let text = try: readFile(abs) except IOError, OSError: ""
    var reason = ""
    if e.source.startsWith(BundleRoot & "/"):
      reason = "pure-unit bundle (Suite-Modernization M4) is already shared"
    elif e.selfInterposes:
      reason = "selfInterposes: its execute edge takes a generated depfile"
    elif e.source in specialReason:
      reason = "special-cased by repro.nim: " & specialReason[e.source]
    elif e.source in SlowStartupSources:
      reason = "slow module initialisation would be paid by every case of " &
        "its group"
    elif "nix_daemon" in e.source:
      reason = "repro.nim skips it on Windows"
    else:
      for cfg in [abs & ".cfg", abs.changeFileExt("nims")]:
        if fileExists(cfg):
          reason = "per-file config " & relativePath(cfg, repoRoot).toForward
          break
    if reason.len == 0:
      reason = directoryConfigReason(repoRoot, e.source)
    if reason.len == 0:
      let marker = selfSpawnMarker(text)
      if marker.len > 0: reason = "self-spawn marker " & marker
    if reason.len == 0:
      let effect = moduleLevelSideEffect(text)
      if effect.len > 0: reason = "module-level " & effect
    if reason.len == 0:
      let work = moduleLevelWork(text)
      if work.len > 0:
        let shown = if work.len > 60: work[0 ..< 60] & "..." else: work
        reason = "module-level statement runs at every start-up: " & shown
    if reason.len == 0:
      let work = suiteScopeWork(text)
      if work.len > 0:
        let shown = if work.len > 60: work[0 ..< 60] & "..." else: work
        reason = "suite-scope statement runs at every start-up: " & shown
    if reason.len == 0:
      let pragma = globalLinkPragma(text)
      if pragma.len > 0: reason = "program-wide pragma {." & pragma
    if reason.len == 0 and stem in referenced:
      reason = "its binary is named by " & referenced[stem]
    candidates.add GroupCandidate(
      source: e.source,
      optionKey: compileOptionKey(e.source, definesFor(e), e.extraPassC,
        e.extraPassL, $e.targetOs),
      # Used only if the source is alone on ``optionKey``: under
      # ``DirectoryPrefixGroupRoots`` it then groups on the root directory.
      prefixKey: prefixOptionKey(e.source, definesFor(e), e.extraPassC,
        e.extraPassL, $e.targetOs),
      singleReason: reason,
      compiledC: compilePragmaTargets(text, e.source),
      caseNames: staticCaseNames(text),
      namedGroup: namedOf.getOrDefault(e.source))
  let plan = try:
      planGroups(candidates, DefaultMaxGroupMembers, PrefixGroupMaxMembers)
    except ValueError as err:
      stderr.writeLine("generate_test_edges: repro_test_groups.nim: " &
        err.msg)
      quit(1)
  for row in plan:
    if row.singleReason.startsWith(NamedRefusalPrefix):
      stderr.writeLine("generate_test_edges: note: " & row.source & " " &
        row.singleReason)
  var bySource = initTable[string, GroupAssignment]()
  for row in plan: bySource[row.source] = row
  for e in edges.mitems:
    let row = bySource[e.source]
    e.group = row.group
    e.singleReason = row.singleReason
    if e.group in stems:
      stderr.writeLine("generate_test_edges: group stem '" & e.group &
        "' collides with a test source stem")
      quit(1)

proc acceptPythonTest(rel: string): bool =
  ## Bootstrap-And-Self-Build B4: discover Python tests participating in
  ## the ``test`` collection. The pre-B4 ``scripts/run_tests.sh`` Python
  ## loop walked ``tests/`` with ``find -name 'test_*.py'``; this
  ## generator preserves the same discovery rule.
  if not rel.endsWith(".py"):
    return false
  # Fixture trees are excluded for the same reason
  # ``DeclaredSourceSkipPrefixes`` excludes them on the Nim side: they are
  # spec exhibits and test scaffolding, not reprobuild's own tests.
  #
  # The Python arm needs the rule MORE than the Nim arm does, and did
  # not have it. A fixture that is itself a reprobuild project leaves a
  # generated ``.repro/`` and ``build/`` tree beside its recipe, and
  # those trees contain whatever the fixture PROVISIONED — which for
  # any fixture that pulls a toolchain includes a full Python
  # distribution, and therefore several hundred upstream
  # ``test_*.py`` files from CPython's own ``unittest`` suite. Without
  # this guard they are enumerated as reprobuild tests, the suite
  # inventory's case counts move by hundreds, and the numbers stop
  # meaning anything. (Surfaced by
  # ``tests/fixtures/packaging/two-binary-dist``, whose ``uses:
  # "gcc"`` provisions a mingw distribution with Python inside it.)
  if rel.startsWith("tests/fixtures/"):
    return false
  # Generated trees anywhere else under ``tests/`` are excluded for the
  # same reason, by path segment rather than by prefix, so a fixture
  # added in a different location cannot reintroduce the problem.
  for segment in rel.split('/'):
    if segment == ".repro" or segment == "build":
      return false
  let stem = rel.splitFile().name
  stem.startsWith("test_")

proc discoverPythonTests(repoRoot: string): seq[string] =
  ## Bootstrap-And-Self-Build B4: returns repo-relative paths to every
  ## ``test_*.py`` file under ``tests/``. Sorted alphabetically for
  ## deterministic output.
  result = @[]
  let absRoot = repoRoot / "tests"
  if not dirExists(absRoot):
    return
  for path in walkDirRec(absRoot, relative = true):
    let rel = ("tests" / path).toForward()
    if acceptPythonTest(rel):
      result.add(rel)
  result.sort()

proc seqLiteral(values: seq[string]): string =
  if values.len == 0:
    return "@[]"
  result = "@["
  for i, v in values:
    if i > 0:
      result.add(", ")
    result.add('"' & v & '"')
  result.add("]")

proc nimLiteral(s: string): string =
  ## A Nim string literal for ``s``: only ``\`` and ``"`` (and control
  ## characters) are escaped, so UTF-8 in a case name stays readable in the
  ## checked-in table and round-trips through the Python parser.
  result = "\""
  for ch in s:
    case ch
    of '\\': result.add "\\\\"
    of '"': result.add "\\\""
    of '\0' .. '\x1F': result.add "\\x" & toHex(ord(ch), 2)
    else: result.add ch
  result.add "\""

proc render(edges: seq[TestEdge]; pythonTests: seq[string]): string =
  result = ""
  result.add("# AUTO-GENERATED by scripts/generate_test_edges.nim — " &
    "do not edit by hand.\n")
  result.add("# Regenerate with: nim r scripts/generate_test_edges.nim\n")
  result.add("#\n")
  result.add("# This module is a plain Nim module exporting a single const,\n")
  result.add("# ``reprobuildTestSpecs*``: a ``seq[TestSpec]`` table of every\n")
  result.add("# discovered Nim ``unittest`` test binary in the repository.\n")
  result.add("#\n")
  result.add("# ``repro.nim`` ``import``s this module and iterates the table\n")
  result.add("# inside its ``package reprobuild: build:`` block, calling\n")
  result.add("# ``buildNimUnittest.build(...)`` once per spec. The returned\n")
  result.add("# build-edge actions are then aggregated into the ``test``\n")
  result.add("# target so ``repro build test`` schedules every test-binary\n")
  result.add("# compilation in one engine pass.\n")
  result.add("#\n")
  result.add("# Tests that need ``--define:reproProviderMode`` at compile\n")
  result.add("# time carry the define in their ``TestSpec.defines`` field.\n")
  result.add("# The adapter wires each entry as ``--define:<name>`` on the\n")
  result.add("# underlying ``nim c`` invocation, so the build is fully routed\n")
  result.add("# through the typed-output edge graph (no path-based shell\n")
  result.add("# carry-forward needed).\n")
  result.add("#\n")
  result.add("# Project-DSL-Composition M6 migration: the previous shape\n")
  result.add("# emitted a ``build:`` block ``include``-d from ``repro.nim``,\n")
  result.add("# which the package macro silently dropped. The data-table\n")
  result.add("# shape lifts the registration into the caller, so the macro\n")
  result.add("# sees every typed-tool call.\n")
  result.add("#\n")
  result.add("# Bootstrap-And-Self-Build B4: the three macOS-arm64 HCR\n")
  result.add("# tests carry ``extraPassC`` / ``extraPassL`` + ``targetOs:\n")
  result.add("# soMacosArm64`` so the build edge emits the codesign\n")
  result.add("# workaround flags conditional on the cross-target. Python\n")
  result.add("# ``test_*.py`` files are enumerated as ``pythonTestPaths*``\n")
  result.add("# and consumed by ``repro.nim``'s ``pythonUnittest.run(...)``\n")
  result.add("# loop, so Python tests participate in the ``test``\n")
  result.add("# collection alongside the Nim tests.\n")
  result.add("\n")
  result.add("type\n")
  result.add("  TargetOs* = enum\n")
  result.add("    ## Bootstrap-And-Self-Build B4: per-test target-OS\n")
  result.add("    ## guard. ``soAny`` (default) — the test compiles on\n")
  result.add("    ## every supported host. ``soMacosArm64`` — the test\n")
  result.add("    ## carries platform-conditional flags (today: the HCR\n")
  result.add("    ## codesign workaround) that the build edge's runtime\n")
  result.add("    ## body activates only when the cross-target is\n")
  result.add("    ## aarch64-darwin.\n")
  result.add("    soAny, soMacosArm64\n")
  result.add("\n")
  result.add("  TestSpec* = object\n")
  result.add("    ## One row of the test-suite table. ``source`` is the\n")
  result.add("    ## repo-relative path to the ``.nim`` test file;\n")
  result.add("    ## ``binary`` is the repo-relative output binary path;\n")
  result.add("    ## ``defines`` is the per-test ``-d:`` flag list passed\n")
  result.add("    ## through to ``buildNimUnittest.build``.\n")
  result.add("    ## ``requiresReproBinary`` (B3): running the test ends\n")
  result.add("    ## up executing ``./build/bin/repro``, so the engine-\n")
  result.add("    ## built ``repro`` artifact is declared as a typed input\n")
  result.add("    ## on the EXECUTE edge (build edge stays purely a Nim\n")
  result.add("    ## compile). The flag is computed by following the\n")
  result.add("    ## test's transitive import closure, so a test that\n")
  result.add("    ## reaches the CLI only through a shared helper carries\n")
  result.add("    ## it too; see ``scripts/repro_binary_reachability.nim``.\n")
  result.add("    ## ``requiresMonitorShim``: running the test needs the\n")
  result.add("    ## graph-built ``build/lib/librepro_monitor_shim.<ext>``,\n")
  result.add("    ## so the EXECUTE edge declares it as a typed input and\n")
  result.add("    ## orders after ``reprobuild.test_fixtures.monitor_shim``.\n")
  result.add("    ## Computed by the same import-closure analysis.\n")
  result.add("    ## ``extraPassC`` / ``extraPassL`` (B4): per-test\n")
  result.add("    ## ``--passC:`` / ``--passL:`` flag lists, activated by\n")
  result.add("    ## the ``targetOs`` guard.\n")
  result.add("    ## ``targetOs`` (B4): see ``TargetOs``.\n")
  result.add("    source*: string\n")
  result.add("    binary*: string\n")
  result.add("    defines*: seq[string]\n")
  result.add("    requiresReproBinary*: bool\n")
  result.add("    requiresMonitorShim*: bool\n")
  result.add("    extraPassC*: seq[string]\n")
  result.add("    extraPassL*: seq[string]\n")
  result.add("    targetOs*: TargetOs\n")
  result.add("    selfInterposes*: bool\n")
  result.add("      ## HAZARDOUS opt-out: this test performs LD_PRELOAD\n")
  result.add("      ## interposition itself and cannot be observed by the\n")
  result.add("      ## engine's own interposer. Its execute edge takes its\n")
  result.add("      ## dependency evidence from a GENERATED DEPFILE instead\n")
  result.add("      ## of from the monitor, and is denied the monitor shim\n")
  result.add("      ## env seed. See the note at the execute-edge call site\n")
  result.add("      ## in ``repro.nim``.\n")
  result.add("    group*: string\n")
  result.add("      ## Test-Binary-Grouping M2: the stem of the group binary\n")
  result.add("      ## (``build/test-bin/<group>``) this source's cases are\n")
  result.add("      ## compiled into, or \"\" when the source keeps its own\n")
  result.add("      ## binary at ``binary``. ``binary`` stays the source's\n")
  result.add("      ## own path either way: it is where the single-file\n")
  result.add("      ## fallback compile puts it when the group fails to\n")
  result.add("      ## compile. Decided by ``ct_test_nim_unittest/grouping``.\n")
  result.add("    singleReason*: string\n")
  result.add("      ## Why the source keeps its own binary; \"\" when grouped.\n")
  result.add("\n")
  result.add("const reprobuildTestSpecs*: seq[TestSpec] = @[\n")
  for i, edge in edges:
    let sep = if i == edges.high: "" else: ","
    result.add("  TestSpec(\n")
    result.add("    source: \"" & edge.source & "\",\n")
    result.add("    binary: \"" & edge.binary & "\",\n")
    let definesLit = seqLiteral(definesFor(edge))
    let reqLit = if edge.requiresReproBinary: "true" else: "false"
    let targetOsLit = case edge.targetOs
      of soAny: "soAny"
      of soMacosArm64: "soMacosArm64"
    result.add("    defines: " & definesLit & ",\n")
    result.add("    requiresReproBinary: " & reqLit & ",\n")
    result.add("    requiresMonitorShim: " &
      (if edge.requiresMonitorShim: "true" else: "false") & ",\n")
    result.add("    extraPassC: " & seqLiteral(edge.extraPassC) & ",\n")
    result.add("    extraPassL: " & seqLiteral(edge.extraPassL) & ",\n")
    result.add("    targetOs: " & targetOsLit & ",\n")
    result.add("    selfInterposes: " & (if edge.selfInterposes: "true"
                                         else: "false") & ",\n")
    result.add("    group: " & nimLiteral(edge.group) & ",\n")
    result.add("    singleReason: " & nimLiteral(edge.singleReason) & ")" & sep &
      "\n")
  result.add("]\n")
  result.add("\n")
  result.add("## Bootstrap-And-Self-Build B4: Python tests discovered\n")
  result.add("## under ``tests/`` whose stem starts with ``test_``. The\n")
  result.add("## ``repro.nim`` ``build:`` block iterates this list and\n")
  result.add("## emits one ``pythonUnittest.run(...)`` execute edge per\n")
  result.add("## entry. Those edges are appended to the same\n")
  result.add("## ``reprobuildTestExecuteActions`` accumulator as the Nim\n")
  result.add("## test execute edges, so the ``test`` collection covers\n")
  result.add("## both languages in one engine pass.\n")
  result.add("const pythonTestPaths*: seq[string] = @[\n")
  for i, path in pythonTests:
    let sep = if i == pythonTests.high: "" else: ","
    result.add("  \"" & path & "\"" & sep & "\n")
  result.add("]\n")

const
  # The synthetic corpus. Its whole job is to exercise the axes on which the
  # two implementations of the shape rule could disagree, on paths that do
  # NOT have to exist in the tree -- which is the point, because the two rules
  # already agree on every path that does exist, and would have gone on
  # agreeing right up until somebody added a file of a shape neither had seen.
  #
  # ``scripts/reprobuild_suite_inventory.py`` builds this same product from
  # the same four lists, in this same order, and refuses to compare anything
  # if the two corpora are not identical -- see ``--check-shape-parity``.
  # Changing a list here without changing it there is therefore a loud failure
  # naming both files, not a silently smaller comparison.
  CorpusRoots = [
    # every walked root, plus one directory that is NOT a root, so "the root
    # list itself drifted" is a shape the corpus can see.
    "tests", "libs", "tools", "recipes", "apps", "docs"]
  CorpusMiddles = [
    "",                 # directly under the root
    "pkg",              # <root>/<name>/<file> -- no tests dir at all
    "pkg/tests",        # the classic <root>/<name>/tests/ shape
    "pkg/src",          # library source, not a test dir
    "pkg/src/tests",    # a tests dir BELOW src -- the depth divergence
    "tests",            # a tests dir directly under the root
    "fixtures",         # the skip prefix, under `tests/`
    "fixtures/x/tests", # a tests dir *inside* the skipped tree
    "pkg/a/b/tests"]    # a deeply nested tests dir
  CorpusStems = [
    "t_x",       # accepted stem
    "test_x",    # accepted stem -- the one `tests/` used to refuse
    "x_test",    # the stem spelled backwards: must NOT be accepted
    "bundle_x",  # generated bundle sources: must NOT be accepted
    "helper"]    # an ordinary module
  CorpusExts = [".nim", ".txt"]

proc shapeParityCorpus(): seq[string] =
  ## Every path shape the parity artifact records, in a fixed order.
  result = @[]
  for root in CorpusRoots:
    for middle in CorpusMiddles:
      for stem in CorpusStems:
        for ext in CorpusExts:
          let dir = if middle.len == 0: root else: root & "/" & middle
          result.add(dir & "/" & stem & ext)

proc renderShapeParity(): string =
  ## The checked-in record of what THIS file's shape rule says about the
  ## corpus, so that a gate written in another language can measure the
  ## agreement instead of assuming it.
  ##
  ## WHY AN ARTIFACT AND NOT A CALL. The gate is Python and this is Nim.
  ## Having the gate shell out to ``nim r`` would put a Nim compile --
  ## minutes -- inside a pre-push hook, and a gate that costs a compile is a
  ## gate people learn to bypass. Having this file reimplement the gate's rule
  ## in order to self-check would compare a copy against a copy. So the
  ## verdicts travel as data, regenerated by the same command that regenerates
  ## ``repro_tests.nim`` and therefore covered by the same "regenerating is a
  ## byte-identical no-op" check.
  ##
  ## NO COUNT IS FROZEN HERE. The corpus size is whatever the four lists above
  ## multiply out to; the header states it as a fact about this run, and the
  ## gate re-derives it rather than comparing against a number.
  let corpus = shapeParityCorpus()
  result = ""
  result.add("# GENERATED by `nim r scripts/generate_test_edges.nim`. Do not edit.\n")
  result.add("#\n")
  result.add("# One row per synthetic path shape: the path, and whether THIS\n")
  result.add("# repository's edge generator would enrol it as a Nim test source.\n")
  result.add("# `scripts/reprobuild_suite_inventory.py --check-shape-parity` rebuilds\n")
  result.add("# the same corpus from the same lists and classifies every row with the\n")
  result.add("# gate's own rule (`_is_test_shaped_source`, plus the root and\n")
  result.add("# skip-prefix filtering its walk applies). A row the two answer\n")
  result.add("# differently is a defect in one of them and fails that gate by name.\n")
  result.add("#\n")
  result.add("# The paths are SHAPES, not files: none of them need exist. That is what\n")
  result.add("# makes this a statement about the rules rather than about today's tree.\n")
  result.add("#\n")
  result.add("# rows in this run: " & $corpus.len & " -- a fact about this run, not a\n")
  result.add("# baseline. The gate re-derives the corpus and compares the SET, never\n")
  result.add("# a number written here.\n")
  result.add("#\n")
  result.add("#path\tgenerator\n")
  for path in corpus:
    result.add(path & "\t" &
      (if walkAcceptsSource(path): "ACCEPT" else: "REJECT") & "\n")

const SuiteInventoryScript = "scripts/reprobuild_suite_inventory.py"
  ## The tool the ``--write-*`` / ``--check-*`` suite-artifact flags belong
  ## to. Named in the refusal below because the recognised argument set HERE
  ## is empty, so "unrecognised argument" on its own tells the caller nothing
  ## they can act on.

proc argumentRefusal*(args: openArray[string]): string =
  ## "" when there is nothing to refuse; otherwise the full stderr text.
  ##
  ## THIS SCRIPT TAKES NO ARGUMENTS. It regenerates two checked-in artifacts
  ## from the source tree and has nothing to configure. Until this existed,
  ## every argument was accepted, discarded, and followed by the generator's
  ## two "is up to date" lines and exit 0 — so a command that did nothing was
  ## indistinguishable, in a log or a milestone drawer, from one that did the
  ## work. An agent recorded having regenerated the suite artifacts with
  ## ``nim r scripts/generate_test_edges.nim --write-static-case-counts``,
  ## which regenerates neither; the claim was false and was caught only
  ## because a reviewer re-derived it. See ``reprobuild-pm/issues/
  ## 2026-10-09-generate-test-edges-accepts-any-flag-and-reports-success.md``.
  ##
  ## ``--write-static-case-counts`` and ``--write-inventory-sources`` are the
  ## arguments most likely to arrive here, and they are REAL flags of a
  ## DIFFERENT tool, so the message says where they live rather than only
  ## that they are not understood here.
  ##
  ## A ``string`` rather than a ``quit`` so the whole message is testable
  ## without spawning a process:
  ## ``tests/integration/
  ## t_suite_artifact_generator_refuses_arguments_it_cannot_honour.nim``
  ## calls it directly. ``main`` consults it before any work and exits 2.
  if args.len == 0:
    return ""
  var named: seq[string] = @[]
  for arg in args:
    named.add("'" & arg & "'")
  result = "generate_test_edges: refusing to run: unrecognised argument " &
    named.join(", ") & "\n"
  result.add("generate_test_edges: this script takes no arguments. It " &
    "regenerates " & GeneratedFile & " and " & ShapeParityFile &
    " from the source tree; there is nothing to select or configure.\n")
  result.add("generate_test_edges: the --write-* / --check-* suite-artifact " &
    "flags belong to " & SuiteInventoryScript & ", not to this script. For " &
    "example:\n")
  result.add("  python3 " & SuiteInventoryScript &
    " --write-static-case-counts --write-inventory-sources\n")

proc main(args: openArray[string]) =
  # The refusal comes FIRST, before `writeBundleSources` and `discoverTests`,
  # so a refused run writes no file. A generator that rewrote its checked-in
  # artifacts and then complained would already have done the thing it was
  # refusing to do.
  let refusal = argumentRefusal(args)
  if refusal.len > 0:
    stderr.write(refusal)
    quit(2)  # usage error
  let repoRoot = getCurrentDir()
  # Bundle sources must exist before discovery: each one is enrolled as an
  # ordinary TestSpec by path, and ``detectReproBinaryUsage`` reads it.
  let bundlesWritten = writeBundleSources(repoRoot)
  if bundlesWritten > 0:
    stderr.writeLine("generate_test_edges: wrote " & $bundlesWritten &
      " bundle source(s) under " & BundleRoot)
  var edges = discoverTests(repoRoot)
  assignGroups(repoRoot, edges)
  let pythonTests = discoverPythonTests(repoRoot)

  proc writeIfChanged(rel, content, what: string) =
    ## Both generated artifacts, same rule: rewrite only on a real change, so
    ## that "regenerating is a byte-identical no-op" stays a meaningful check
    ## for each of them separately.
    let path = repoRoot / rel
    let existing = if fileExists(path): readFile(path) else: ""
    if existing == content:
      stderr.writeLine("generate_test_edges: " & rel & " is up to date (" &
        what & ")")
      return
    writeFile(path, content)
    stderr.writeLine("generate_test_edges: wrote " & rel & " (" & what & ")")

  writeIfChanged(GeneratedFile, render(edges, pythonTests),
    $edges.len & " Nim tests, " & $pythonTests.len & " Python tests")
  # Written unconditionally rather than behind the edge table's up-to-date
  # early return. The two artifacts go stale for different reasons: the edge
  # table moves when the TREE changes, the parity artifact moves when the
  # RULE changes, and a rule change that enrols no new file would have left
  # the second one stale for ever under a shared early return.
  writeIfChanged(ShapeParityFile, renderShapeParity(),
    $shapeParityCorpus().len & " path shapes")

when isMainModule:
  # `commandLineParams()` is called HERE and never at module scope. This
  # module is imported by
  # `tests/integration/t_test_edge_migration_covers_all_test_files.nim`, and
  # that test binary receives its own arguments; reading argv at module scope
  # would make the generator's refusal fire on the importer's flags.
  main(commandLineParams())
