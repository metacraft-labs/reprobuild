## Fixtures for ``t_completion_edge_outputs``: three packages, each with one
## executable that has a ``cli:`` section and one Nim compile that builds
## it.
##
## * ``ceUnconsumedPkg``: no packaging producer asks for the files;
## * ``ceConsumedPkg``: the ``build:`` body asks for them under the
##   program's own name, as a packaging producer does
##   (``cliCompletionFilesOf``);
## * ``ceRenamedPkg``: the ``build:`` body asks for them under another
##   installed name, which gets an edge of its own.
##
## Lives in a separate module from the test so the generated
## ``runPackageProvider`` shim's ``isMainModule`` guard does not fire in the
## test binary. Not named ``t_*`` / ``test_*``, so
## ``scripts/generate_test_edges.nim`` does not register it as a test.

import repro_project_dsl

const
  ToolBinary* = "build/bin/ce-tool"
    ## Where each fixture's compile writes its executable.
  RenamedProgram* = "ce-installed"
    ## The installed name ``ceRenamedPkg``'s producer asks for.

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

export buildCeUnconsumedPkgPackage
export buildCeConsumedPkgPackage
export buildCeRenamedPkgPackage
