## Fixtures for ``t_completion_edge_outputs``: five packages, each with one
## executable that has a ``cli:`` section and one Nim compile that builds
## it.
##
## * ``ceUnconsumedPkg``: no packaging producer asks for the files;
## * ``ceConsumedPkg``: the ``build:`` body asks for them under the
##   program's own name, as a packaging producer does
##   (``cliCompletionFilesOf``);
## * ``ceRenamedPkg``: the ``build:`` body asks for them under another
##   installed name, which gets an edge of its own;
## * ``cePrefixPkg``: a real packaging producer, ``installedPrefix``, installs
##   the executable under ``bin/``, and so asks for the files;
## * ``ceOmittedPkg``: the same producer with ``omitShellCompletion = true``,
##   which asks for nothing.
##
## Lives in a separate module from the test so the generated
## ``runPackageProvider`` shim's ``isMainModule`` guard does not fire in the
## test binary. Not named ``t_*`` / ``test_*``, so
## ``scripts/generate_test_edges.nim`` does not register it as a test.

import repro_project_dsl
import repro_dsl_stdlib/packaging/producers/installed_prefix

const
  ToolBinary* = "build/bin/ce-tool"
    ## Where each fixture's compile writes its executable.
  RenamedProgram* = "ce-installed"
    ## The installed name ``ceRenamedPkg``'s producer asks for.
  FixtureRoot* = "/tmp/completion-edge-fixture-root"
    ## The project root the fixtures' fragments are built for.

proc compileTool(actionId: string) =
  ## A ``nim c`` whose ``--out:`` is ``ToolBinary``: the provider takes the
  ## Nim compile whose ``--out:`` file is named after the executable's
  ## binary as the compile that builds it.
  discard buildAction(actionId,
    publicCliCall("nim", "nim", "c", "nim.nim.c",
      [cliArg("output", ToolBinary), cliArg("source", "src/ce_tool.nim",
        kind = cpkPositional)]),
    inputs = ["src/ce_tool.nim"], outputs = [ToolBinary])

package ceUnconsumedPkg:
  executable ceUnconsumedTool:
    name: "ce-tool"
    cli:
      flag jobs is int, default = 2, help = "How many jobs to run"
  build:
    compileTool("ce.unconsumed.compile")

package ceConsumedPkg:
  executable ceConsumedTool:
    name: "ce-tool"
    cli:
      flag jobs is int, default = 2, help = "How many jobs to run"
  build:
    compileTool("ce.consumed.compile")
    discard cliCompletionFilesOf("", ToolBinary, "")

package ceRenamedPkg:
  executable ceRenamedTool:
    name: "ce-tool"
    cli:
      flag jobs is int, default = 2, help = "How many jobs to run"
  build:
    compileTool("ce.renamed.compile")
    discard cliCompletionFilesOf("", ToolBinary, RenamedProgram)

proc prefixOf(name, compileId: string; omit: bool): InstalledPrefix =
  ## An installed prefix holding ``ToolBinary`` as ``bin/ce-tool``, with or
  ## without its shell completion files.
  installedPrefix(InstalledPrefixSpec(
    name: name,
    triple: "x86_64-unknown-linux-gnu",
    output: "build/prefix-" & name,
    entries: @[PrefixEntry(source: ToolBinary, dest: "bin/ce-tool",
      producer: compileId)],
    omitShellCompletion: omit), FixtureRoot)

package cePrefixPkg:
  executable cePrefixTool:
    name: "ce-tool"
    cli:
      flag jobs is int, default = 2, help = "How many jobs to run"
  build:
    compileTool("ce.prefix.compile")
    discard prefixOf("ce-prefix", "ce.prefix.compile", omit = false)

package ceOmittedPkg:
  executable ceOmittedTool:
    name: "ce-tool"
    cli:
      flag jobs is int, default = 2, help = "How many jobs to run"
  build:
    compileTool("ce.omitted.compile")
    discard prefixOf("ce-omitted", "ce.omitted.compile", omit = true)

export buildCeUnconsumedPkgPackage
export buildCeConsumedPkgPackage
export buildCeRenamedPkgPackage
export buildCePrefixPkgPackage
export buildCeOmittedPkgPackage
