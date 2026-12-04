## Shared pieces of the cases that run a crates.io workspace's fetch edges
## and plan edge, as `repro build` lowers them from the Rust convention's
## real fragment, through the engine and its monitor (no `repro` process),
## with the portable roots each case declares.

import std/[os, strutils, unittest]

import repro_build_engine
import repro_cli_support
from repro_cli_support/portable_cache import wireHostBindings
import repro_cargo_fetch
import repro_local_store
import repro_provider_runtime
import repro_tool_profiles
import repro_project_dsl

import ./rqe_cg5_mode_a_support

const ReproBuildBin* = currentSourcePath().parentDir.parentDir.parentDir /
  "build" / "bin"
  ## This tree's built binaries, the record wrapper among them.

proc snapshotOf*(fragment: GraphFragment): ProviderGraphSnapshot =
  ProviderGraphSnapshot(providerArtifactId: "test-provider",
    fragments: @[StoredGraphFragment(
      providerArtifactId: "test-provider",
      entryPointId: fragment.entryPointId,
      entryPointBodyHash: fragment.entryPointBodyHash,
      arguments: fragment.arguments,
      namespace: fragment.namespace,
      fragmentDigest: fragment.fragmentDigest,
      nodes: fragment.nodes,
      edges: fragment.edges,
      evaluationInputs: fragment.evaluationInputs)])

proc planEdges*(ws: string): seq[BuildAction] =
  ## The workspace's fetch edges and plan edge, as `repro build` lowers them.
  let fragment = emitWorkspace(ws)
  var selectors: seq[string]
  for def in actionDefs(fragment):
    if def.id.startsWith("cargo.fetch/") or def.id.startsWith("cargo.plan/"):
      selectors.add def.id
  for a in lowerProviderSnapshot(snapshotOf(fragment), PathOnlyBuildIdentity(),
      ws, selectors).actions:
    if a.id.startsWith("cargo.fetch/") or a.id.startsWith("cargo.plan/"):
      result.add a

proc runPlanEdges*(env: ModeAEnv; ws, shared: string;
                   roots: seq[LogicalRoot]): BuildRunResult =
  ## One engine run of ``ws``'s fetch and plan edges, with ``shared`` as the
  ## action cache and ``roots`` as the portable roots; each edge's result
  ## and portable trace are checkpointed for a failing check.
  var config = engineConfig(env, ws.parentDir / "cache")
  config.actionCacheRoot = shared
  config.portableRoots = roots
  config.portableContentCheckedOnly = true
  config.portableLookup = true
  # The host bindings `repro build`'s configuration carries
  # (`wirePortableCache`): a read of the Nix store, such as the loader the
  # record wrapper is linked with, is named by its store path and NAR hash.
  wireHostBindings(config)
  registerSourceFetchExecutor(CrateFetchEdgePrefix, crateFetchSourceExecutor())
  defer: clearSourceFetchExecutor(CrateFetchEdgePrefix)
  result = runBuild(graph(planEdges(ws)), config)
  for r in result.results:
    checkpoint r.id & ": " & $r.status & " launched=" & $r.launched &
      " portable=" & $r.portable & " " & r.portableReason & " " &
      r.cachePublishSkipReason &
      (if r.stderr.len > 0: "\nstderr: " & r.stderr else: "")
  for item in result.trace:
    if item.event.startsWith("portable") or
        item.event.startsWith("determinism"):
      checkpoint item.actionId & " " & item.event & ": " & item.detail

proc planResult*(run: BuildRunResult): ActionResult =
  for r in run.results:
    if r.id.startsWith("cargo.plan/"): return r
  raise newException(KeyError, "no plan edge in the build")
