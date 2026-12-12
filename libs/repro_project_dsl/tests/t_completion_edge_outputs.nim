## Whether a completion edge's four files are optional or ordinary outputs.
##
## A binary whose Executable Protocol Note does not list
## ``complete-request/1`` gets no completion files, and the graph cannot
## know the note before the compile runs. So:
##
## * an edge no packaging producer asked for declares its files as
##   **optional** outputs: a plain build of such a binary succeeds, and the
##   absence of the files is cached;
## * an edge a producer asked for (``cliCompletionFilesOf``) declares them
##   as **ordinary** outputs, because the producer installs them: a package
##   of such a binary fails at the completion edge, which names the files,
##   and never ships scripts that call a word the program does not answer.
##   The edge of another installed name is ordinary too, and the program's
##   own edge beside it stays optional.
##
## No mocks: the fragment is the real ``buildPackageFragment`` over the
## real ``package`` macro's output, and each action is decoded with the
## real payload codec. The engine's half of the contract (an ordinary
## output that is missing fails the action, naming it; an optional one
## does not) is the engine's own and is covered by its tests and by
## ``tests/integration/test_cs_m14_package_build_generates_completion_files``.
##
## Compiled with ``-d:reproProviderMode`` (``scripts/generate_test_edges.nim``,
## ``isProviderModePath``): ``buildPackageFragment`` and
## ``cliCompletionFilesOf`` exist only in that mode.

import std/[algorithm, sequtils, strutils, unittest]

import repro_core
import repro_project_dsl

import completion_edge_fixtures

proc fixturePackage(name: string): PackageDef =
  for pkg in registeredPackages():
    if pkg.packageName == name:
      return pkg
  raise newException(ValueError, "fixture package missing: " & name)

proc request(pkg: PackageDef): ProviderGraphRequest =
  ProviderGraphRequest(
    kind: prkGraphInvocation,
    providerArtifactId: "test-provider",
    entryPointId: pkg.packageName & ".root",
    entryPointBodyHash: pkg.packageName & ".build.v1",
    reason: girExplicitUserRequest,
    arguments: "/tmp/completion-edge-fixture-root",
    namespace: "project-" & pkg.packageName)

proc actions(name: string; buildProc: proc ()): seq[BuildActionDef] =
  ## The actions of fixture package ``name``'s fragment.
  let pkg = fixturePackage(name)
  let fragment = buildPackageFragment(pkg, request(pkg), buildProc,
    includeDefault = false)
  for node in fragment.nodes:
    if node.kind == gnkAction:
      result.add(decodeBuildActionPayload(toBytes(node.payload)))

proc action(all: seq[BuildActionDef]; id: string): BuildActionDef =
  for a in all:
    if a.id == id:
      return a
  raise newException(ValueError, "no action " & id & " among " &
    all.mapIt(it.id).join(", "))

proc expectedFiles(program: string): seq[string] =
  ## The four files of ``program``, as the edge declares them.
  for name in [program & ".bash", "_" & program, program & ".fish",
               program & ".ps1"]:
    result.add("build/completions/ce-tool/" & name)

suite "t_completion_edge_outputs":

  test "no producer asked: the files are optional outputs":
    let edge = actions("ceUnconsumedPkg", buildCeUnconsumedPkgPackage)
      .action("ce.unconsumed.compile.completion-files")
    check edge.optionalOutputs.sorted == expectedFiles("ce-tool").sorted
    check edge.outputs.len == 0

  test "a producer asked: the files are ordinary outputs":
    let edge = actions("ceConsumedPkg", buildCeConsumedPkgPackage)
      .action("ce.consumed.compile.completion-files")
    check edge.outputs.sorted == expectedFiles("ce-tool").sorted
    check edge.optionalOutputs.len == 0

  test "another installed name: its edge ordinary, the program's optional":
    let all = actions("ceRenamedPkg", buildCeRenamedPkgPackage)
    let renamed = all.action("ce.renamed.compile.completion-files." &
      RenamedProgram)
    check renamed.outputs.sorted == expectedFiles(RenamedProgram).sorted
    check renamed.optionalOutputs.len == 0
    let own = all.action("ce.renamed.compile.completion-files")
    check own.optionalOutputs.sorted == expectedFiles("ce-tool").sorted
    check own.outputs.len == 0
