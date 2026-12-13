## Whether a completion edge's four files are optional or ordinary outputs.
##
## Only a binary whose Executable Protocol Note lists ``complete-request/1``
## gets completion files: one whose note does not list it, and one that
## carries no note, get none. The graph cannot know the note before the
## compile runs. So:
##
## * an edge no packaging producer asked for declares its files as
##   **optional** outputs: a plain build of such a binary succeeds, and the
##   absence of the files is cached;
## * an edge a producer asked for (``cliCompletionFilesOf``) declares them
##   as **ordinary** outputs, because the producer installs them: a package
##   of such a binary fails at the completion edge, which names the files,
##   and never ships scripts that call a word the program does not answer.
##   The edge of another installed name is ordinary too, and the program's
##   own edge beside it stays optional;
## * a real packaging producer (``installedPrefix``) asks for them and waits
##   for the edge, and with ``omitShellCompletion = true`` asks for nothing,
##   so the edge stays optional and the package does not wait for it;
## * for a binary without a note, the real producer program's run over the
##   edge's own arguments exits 0 and writes none of the files: under a
##   packaging producer every ordinary output is missing, which is what the
##   engine fails the edge for and names, and with ``omitShellCompletion``
##   none is, so nothing fails.
##
## No mocks: the fragment is the real ``buildPackageFragment`` over the
## real ``package`` macro's output, and each action is decoded with the
## real payload codec. The engine's half of the contract (an ordinary
## output that is missing fails the action, naming it; an optional one
## does not) is the engine's own and is covered by its tests
## (``t_declared_output_not_produced_fails_the_action``) and by
## ``tests/integration/test_cs_m14_package_build_generates_completion_files``.
## The "binary" of the no-note case is a small file without a note, read by
## nim-exec-protocols' own reader, the one the producer program passes
## ``runProducer``.
##
## Compiled with ``-d:reproProviderMode`` (``scripts/generate_test_edges.nim``,
## ``isProviderModePath``): ``buildPackageFragment`` and
## ``cliCompletionFilesOf`` exist only in that mode.

import std/[algorithm, os, sequtils, strutils, tempfiles, unittest]

import exec_protocols/reader

import repro_core
import repro_project_dsl
import repro_project_dsl/completion_files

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
    arguments: FixtureRoot,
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

proc callArg(edge: BuildActionDef; name: string): string =
  ## The value of the argument ``name`` of ``edge``'s call.
  for arg in edge.call.arguments:
    if arg.name == name:
      return arg.encodedValue
  raise newException(ValueError, edge.id & " has no argument " & name)

proc prefixAssembly(all: seq[BuildActionDef]): BuildActionDef =
  ## The installed prefix's assembly edge among ``all``.
  for a in all:
    if a.id.startsWith("installed-prefix-") and
        not a.id.startsWith("installed-prefix-gate-"):
      return a
  raise newException(ValueError, "no installed-prefix assembly among " &
    all.mapIt(it.id).join(", "))

proc noteCompletion(binary: string): NoteCompletion =
  ## What the producer program passes ``runProducer``
  ## (``apps/repro-completion-files``).
  let note = readExecProtocols(binary)
  if note.answers(CompleteRequestProtocol): ncListed
  elif note.documents.len > 0: ncUnlisted
  else: ncNoNote

proc missingAfterNoNoteRun(edge: BuildActionDef): seq[string] =
  ## Runs the producer over ``edge``'s own arguments, in a scratch project
  ## root, for a binary that carries no note, and returns ``edge``'s
  ## ordinary outputs that are not there afterwards: what the engine fails
  ## the edge for, naming them.
  let root = createTempDir("t-completion-edge-", "")
  defer: removeDir(root)
  let binary = edge.callArg("binary")
  createDir(root / binary.parentDir)
  writeFile(root / binary, "\x7fnot-an-image\0no note here\0")
  let argv = producerArgv(CompletionFilesProducerName,
    edge.callArg("program"), root / binary, root / edge.callArg("outDir"))
  check runProducer(argv[1 .. ^1], noteCompletion) == 0
  for output in edge.optionalOutputs:
    check not fileExists(root / output)
  for output in edge.outputs:
    if not fileExists(root / output):
      result.add(output)

suite "t_completion_edge_outputs: packaging producers and omitShellCompletion":

  test "a producer installs the files: ordinary outputs, and it waits":
    let all = actions("cePrefixPkg", buildCePrefixPkgPackage)
    let edge = all.action("ce.prefix.compile.completion-files")
    check edge.outputs.sorted == expectedFiles("ce-tool").sorted
    check edge.optionalOutputs.len == 0
    let assemble = all.prefixAssembly()
    check edge.id in assemble.deps
    # The prefix installs the Bash, Zsh and Fish scripts.
    for name in ["ce-tool.bash", "_ce-tool", "ce-tool.fish"]:
      checkpoint(name)
      check "build/completions/ce-tool/" & name in assemble.inputs

  test "omitShellCompletion: nothing asks, and the files stay optional":
    let all = actions("ceOmittedPkg", buildCeOmittedPkgPackage)
    let edge = all.action("ce.omitted.compile.completion-files")
    check edge.optionalOutputs.sorted == expectedFiles("ce-tool").sorted
    check edge.outputs.len == 0
    let assemble = all.prefixAssembly()
    check edge.id notin assemble.deps
    for input in assemble.inputs:
      check "completions" notin input

  test "a binary without a note fails the producer's edge, naming the files":
    let consumed = actions("cePrefixPkg", buildCePrefixPkgPackage)
      .action("ce.prefix.compile.completion-files")
    check consumed.missingAfterNoNoteRun().sorted ==
      expectedFiles("ce-tool").sorted
    # With ``omitShellCompletion``, the same run leaves nothing obligatory
    # missing: the edge succeeds, with no files.
    let omitted = actions("ceOmittedPkg", buildCeOmittedPkgPackage)
      .action("ce.omitted.compile.completion-files")
    check omitted.missingAfterNoNoteRun().len == 0
