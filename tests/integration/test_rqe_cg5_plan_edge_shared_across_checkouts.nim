## Two checkouts of one crates.io workspace share the plan: the second
## checkout's plan edge is served from the portable plane and does not run
## the record run.
##
## THE CONTRACT (Build-Engine item (c): "an unchanged workspace reuses the
## plan, and a portable record shares it across checkouts"). The plan is the
## one output of a relocatable, content-checked, monitored edge whose
## environment is closed (its private `TMPDIR`, `CARGO_HOME` and `HOME` are
## set by its process inside its scratch directory), so its key names the
## workspace only relative to its root, and the plan names the workspace
## only as `${project}`.
##
## WHAT THIS CASE DECLARES, AND WHY. Every read a monitored edge makes must
## lie under a logical root for its record to be portable. The case runs
## the edges `repro build` would run, lowered from the real fragment by the
## real CLI lowering, through the engine, with the roots `repro build`
## declares for a project whose store root holds both the toolchain and the
## crate prefixes: the project and the store root. The toolchain is the
## store-root Rust release RQE-CG4a realizes and relocates (`rustc`, `cargo`
## and the `gcc` driver rustc links with), on `PATH` with nothing from the
## Nix store; the crates are fetched into the same store root. The record
## wrapper the plan edge runs is named by the root the engine adds for
## reprobuild's installed images, and the loader and C library it is linked
## with, in the Nix store, by their store path and its NAR hash, through the
## host bindings every build's configuration carries (`wireHostBindings`).
## The units the plan becomes are shared by the
## created-action lookup (`t_created_actions_portable_lookup`) under the
## keys `planUnitEdges` gives them
## (`test_rqe_cg5_plan_unit_key_equals_created_key`).
##
## Falsifying mutations, each makes the second checkout run the plan:
##
## * the record run taking its `TMPDIR` from the plan edge's declared
##   environment (as the inline form's closed environment did) puts the
##   checkout's path in the edge's key;
## * the record run checking that `/nix/store` exists before it declares its
##   `nix` root, or resolving that root's links, probes the store directory
##   itself, which no record can name;
## * a configuration without the host's Nix store resolver leaves the
##   wrapper's loader outside every root.
##
## MOCK POLICY: NO MOCKS. The real emitter, CLI lowering, engine, monitor,
## record wrapper, cargo and rustc; real `.crate` files in a real store root;
## two real checkouts.

import std/[os, strutils, tempfiles, unittest]

import repro_build_engine
import repro_cli_support
import repro_cargo_fetch
import repro_local_store
import repro_tool_profiles
import repro_provider_runtime
import repro_project_dsl
import repro_test_support
import repro_test_support/reasoned_skip

import repro_standard_provider/conventions/rust_plan_mode

import ./rqe_cg5_mode_a_support
import ./rqe_cg5_plan_edge_support
import ./rqe_cg5_plan_fixture
from ../../libs/repro_cargo_fetch/tests/store_root_rust import
  StoreRootRust, Realized, storeRootRust, foreignPreload

proc build(env: ModeAEnv; ws, shared, store: string): BuildRunResult =
  ## The fetch and plan edges of ``ws`` with `repro build`'s roots for a
  ## project whose store root is ``store``, which holds the toolchain and
  ## the crate prefixes alike. The record wrapper is named by the
  ## installed-images root the engine adds itself.
  runPlanEdges(env, ws, shared, @[
    LogicalRoot(label: "project", path: ws, kind: lrkTracked),
    LogicalRoot(label: "store", path: store, kind: lrkTracked)])

proc runShared() =
  let tc = storeRootRust()
  let work = createTempDir("rqe-cg5-shared-", "")
  # The crate prefixes are fetched into the toolchain's store root, so one
  # `store` root covers both, as under a user's store root (and the record
  # run, which names its store root, sees the toolchain under it). Like the
  # toolchain they stay: a prefix is named by its content, so a later run
  # finds the same one there, as the fetch edges do in any store.
  defer:
    if existsEnv("RQE_CG5_KEEP"): echo "kept ", work
    else: removeTestTree(work)
  let reg = setupRegistry(work, smReal, withRegmid = true,
    store = tc.storeRoot)
  let a = work / "checkout-a" / "ws"
  writeRegistryWorkspace(a)
  lockWorkspace(a, work, reg)
  let b = work / "checkout-b" / "ws"
  copyDir(a, b)
  let env = prepareModeAEnv(work, "rqe-cg5-shared")
  # The Nix store resolver asks this host's `nix` for the NAR hash of a
  # store path a record reads (the loader and C library the record wrapper
  # is linked with). It finds `nix` on `PATH`, which the next line narrows,
  # so it is named here, from the `PATH` the case started with.
  let nix = findExe("nix")
  require nix.len > 0
  let callerNix = (existsEnv("REPRO_FOREIGN_ENV_NIX"),
    getEnv("REPRO_FOREIGN_ENV_NIX"))
  putEnv("REPRO_FOREIGN_ENV_NIX", nix)
  defer:
    if callerNix[0]: putEnv("REPRO_FOREIGN_ENV_NIX", callerNix[1])
    else: delEnv("REPRO_FOREIGN_ENV_NIX")
  # The convention resolves cargo, rustc and cc on `PATH`: the store-root
  # toolchain's, nothing from the Nix store.
  putEnv("PATH", tc.rustc.prefix / "bin" & ":" & parentDir(tc.gcc.executable))
  putEnv("REPRO_STORE_ROOT", reg.store)
  putEnv(ModeARegistrySwitch, "on")
  defer: delEnv(ModeARegistrySwitch)
  let shared = work / "shared-cache"

  let first = build(env, a, shared, tc.storeRoot)
  check first.planResult.status == asSucceeded
  check first.planResult.launched
  # cargo draws entropy (hash-map seeds), so the plan edge is a
  # determinism-probe candidate on its first run and is recorded, with its
  # portable record, by the second run with the same inputs.
  let probe = build(env, a, shared, tc.storeRoot)
  let pa = probe.planResult
  require pa.status in {asSucceeded, asCacheHit, asUpToDate}
  check pa.portable

  let second = build(env, b, shared, tc.storeRoot)
  let pb = second.planResult
  require pb.status in {asSucceeded, asCacheHit, asUpToDate}
  check not pb.launched
  check pb.portable
  check readFile(b / PlanFileRel) == readFile(a / PlanFileRel)

suite "the plan is shared across checkouts":

  test "test_rqe_cg5_plan_edge_shared_across_checkouts":
    when not (defined(linux) and defined(amd64)):
      skip("the catalog relocates the store-root Rust toolchain on " &
        "Linux x86_64 only")
    else:
      let preload = foreignPreload()
      if preload.len > 0:
        checkpoint "a library other than the monitor shim is preloaded (" &
          preload & "); every process reads it from outside every root"
        fail()
      else:
        runShared()
