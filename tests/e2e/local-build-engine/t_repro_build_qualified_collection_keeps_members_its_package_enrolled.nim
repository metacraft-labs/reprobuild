## ``repro build <package>:<collection>`` materializes the one-package view of
## a collection: every member that package enrolled through its own
## ``collect(...)`` calls, whichever package owns the referenced node, and
## none of the members other packages contributed to a collection of the
## same name.
##
## The fixture (``qualified_collection_fixture``) holds real package
## fragments produced by ``buildPackageFragment``. ``qcFixtureB`` exports a
## test target ``bTest`` and contributes ``bOther`` to its own ``test``;
## ``qcFixtureA`` enrols ``b.bTest`` and its own ``aTest`` in its ``test``.
## The qualified selection must hold ``aTest`` and ``bTest`` but not
## ``bOther``; the bare ``test`` selects all three.
##
## A provider run evaluates one package, so a graph holding both packages'
## ``test`` is assembled here from the two fragments, and the selection is
## driven through ``selectProviderActionsAndRoots`` — the one selection both
## the build's lowering and its certificate plan use — with the build
## targets every fragment declares, same-named collections unioned. The
## single-package case goes through ``lowerProviderSnapshot`` itself, which
## is what ``repro build qcFixtureSolo:test`` plans.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[algorithm, sets, tables, unittest]

import repro_build_engine
import repro_provider_runtime
import repro_project_dsl
import repro_cli_support
import repro_tool_profiles
from repro_core/codec import toBytes

import qualified_collection_fixture

const FixtureRoot = "/tmp/test-fixture-root"

proc fixtureFragment(packageName: string; build: proc ()):
    StoredGraphFragment =
  var pkg: PackageDef
  for candidate in registeredPackages():
    if candidate.packageName == packageName:
      pkg = candidate
  doAssert pkg.packageName == packageName,
    "fixture package missing: " & packageName
  let request = ProviderGraphRequest(
    kind: prkGraphInvocation,
    providerArtifactId: "test-provider-" & packageName,
    entryPointId: packageName & ".root",
    entryPointBodyHash: packageName & ".build.v1",
    reason: girExplicitUserRequest,
    arguments: FixtureRoot,
    namespace: "project-" & packageName)
  let fragment = buildPackageFragment(pkg, request, build,
    includeDefault = false)
  StoredGraphFragment(
    providerArtifactId: request.providerArtifactId,
    entryPointId: fragment.entryPointId,
    entryPointBodyHash: fragment.entryPointBodyHash,
    arguments: fragment.arguments,
    namespace: fragment.namespace,
    nodes: fragment.nodes,
    edges: fragment.edges,
    effectClaims: fragment.effectClaims,
    childEntryPoints: fragment.childEntryPoints,
    evaluationInputs: fragment.evaluationInputs)

proc twoPackageSnapshot(): ProviderGraphSnapshot =
  # B first: A's build body enrols the handle B's body exports.
  result.fragments.add(fixtureFragment("qcFixtureB", buildQcFixtureBPackage))
  result.fragments.add(fixtureFragment("qcFixtureA", buildQcFixtureAPackage))

proc declaredGraph(snapshot: ProviderGraphSnapshot):
    tuple[actions: seq[BuildActionDef];
          targets: Table[string, BuildTargetDef]] =
  ## Every declared action, and every build target by name with the
  ## contributions to a same-named collection unioned.
  for fragment in snapshot.fragments:
    for node in fragment.nodes:
      if node.kind == gnkAction:
        result.actions.add(decodeBuildActionPayload(toBytes(node.payload)))
      elif node.kind == gnkMetadata and
          node.stableName == "reprobuild.build-target.v1":
        let target = decodeBuildTargetPayload(toBytes(node.payload))
        if not result.targets.hasKey(target.name):
          result.targets[target.name] = target
          continue
        doAssert target.kind == btkCollection and
          result.targets[target.name].kind == btkCollection,
          "fixture declares build target twice: " & target.name
        for actionId in target.actions:
          if actionId notin result.targets[target.name].actions:
            result.targets[target.name].actions.add(actionId)
        for nested in target.targets:
          if nested notin result.targets[target.name].targets:
            result.targets[target.name].targets.add(nested)
  result.actions = inferDeclaredActionDeps(result.actions, FixtureRoot)

proc selectedIds(snapshot: ProviderGraphSnapshot;
                 selector: string): seq[string] =
  let graph = declaredGraph(snapshot)
  for id in selectProviderActionsAndRoots(snapshot, graph.actions,
      graph.targets, [selector]).selected:
    result.add(id)
  result.sort()

proc loweredIds(snapshot: ProviderGraphSnapshot;
                selector: string): seq[string] =
  for action in lowerProviderSnapshot(snapshot, PathOnlyBuildIdentity(),
      FixtureRoot, [selector]).actions:
    result.add(action.id)
  result.sort()

suite "t_repro_build_qualified_collection_keeps_members_its_package_enrolled":

  test "A:test keeps the foreign target A enrolled and leaves out B's own test":
    check selectedIds(twoPackageSnapshot(), "qcFixtureA:test") ==
      @["qca.a_test", "qcb.b_test"]

  test "B:test holds only B's own contribution":
    check selectedIds(twoPackageSnapshot(), "qcFixtureB:test") ==
      @["qcb.b_other"]

  test "control: the bare collection name selects every contribution":
    check selectedIds(twoPackageSnapshot(), "test") ==
      @["qca.a_test", "qcb.b_other", "qcb.b_test"]

  test "a package's qualified collection builds every member it enrolled":
    var snapshot: ProviderGraphSnapshot
    snapshot.fragments.add(fixtureFragment("qcFixtureSolo",
      buildQcFixtureSoloPackage))
    check loweredIds(snapshot, "qcFixtureSolo:test") ==
      @["qcs.first_test", "qcs.second_test"]
    check loweredIds(snapshot, "qcFixtureSolo:test") ==
      loweredIds(snapshot, "test")
