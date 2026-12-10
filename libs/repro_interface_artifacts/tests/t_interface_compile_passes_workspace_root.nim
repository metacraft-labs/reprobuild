## The interface-extraction compile names the workspace root.
##
## A recipe that imports a module of another checkout of its workspace has
## to spell that import as a compile-time literal. Relative to the recipe
## (`"../other-checkout/..."`) the literal encodes the depth at which the
## repository sits under the workspace root, so it is right in one layout
## and wrong in every other: a workspace may place a repository directly at
## its root or nest it (`<workspace>/group/repo`), and both are legitimate.
## Nim reads no `config.nims` beside the recipe either: the extraction
## compiles a generated runner, which is the main module, and imports the
## recipe by absolute path.
##
## So the compile itself carries the workspace root -- the directory holding
## `repro-workspace.toml`, as `repro_core/workspace_root.findWorkspaceRoot`
## finds it from the recipe -- both as a search path, so a sibling import can
## be spelled workspace-relative (`import "other-checkout/pkg/module"`), and
## as `-d:reproWorkspaceRoot`, so a recipe can name that directory in a guard.
## These cases hold that by behaviour:
##
## * a recipe NESTED one level below the workspace root imports a sibling
##   checkout by its workspace-relative path, and sees the root in
##   `reproWorkspaceRoot`;
## * the same recipe text placed DIRECTLY at the workspace root resolves the
##   same import to the same file;
## * an edit to the imported sibling module re-keys the extraction: the warm
##   short-circuit does not serve the artifact extracted against the old
##   text, so the module is part of the extraction's source closure;
## * a recipe outside any workspace compiles as before, with an empty
##   `reproWorkspaceRoot`.
##
## *Mocking.* None: real recipes in a real workspace layout, compiled by the
## real extractor. `REPRO_WORKSPACE_CONFIG` is cleared for the duration of a
## case, since it would name a workspace root of its own.

import std/[os, strutils, unittest]

import repro_interface_artifacts

const WorkspaceConfigEnv = "REPRO_WORKSPACE_CONFIG"

proc scratchRoot(tag: string): string =
  ## Per-process and per-case: the runner executes each case as its own
  ## process and runs cases of one binary concurrently.
  result = absolutePath(getTempDir() / ("repro-workspace-root-extract-" &
    $getCurrentProcessId() & "-" & tag))
  removeDir(result)
  createDir(result)

template withoutWorkspaceConfig(body: untyped) =
  let present = existsEnv(WorkspaceConfigEnv)
  let saved = getEnv(WorkspaceConfigEnv)
  delEnv(WorkspaceConfigEnv)
  try:
    body
  finally:
    if present: putEnv(WorkspaceConfigEnv, saved)

proc writeSibling(workspace: string; marker: int) =
  ## The other checkout: `<workspace>/shared-recipes`, with a module two
  ## directories down, as a package collection lays its packages out.
  let dir = workspace / "shared-recipes" / "packages" / "names"
  createDir(dir)
  writeFile(dir / "names.nim",
    "const siblingMarker* = " & $marker & "\n")

proc workspace(base: string): string =
  ## A workspace root (it holds `repro-workspace.toml`) with the sibling
  ## checkout in it.
  result = base / "ws"
  createDir(result)
  writeFile(result / "repro-workspace.toml",
    "schema = \"reprobuild.workspace.settings.v1\"\n")
  writeSibling(result, 1)

proc consumerRecipe(expectedRoot: string): string =
  ## A recipe importing the sibling by its WORKSPACE-relative path, and
  ## asserting at compile time what it was handed. A failed assertion fails
  ## the extraction compile, so a successful extraction is the evidence.
  "import repro_project_dsl\n" &
  "import \"shared-recipes/packages/names/names\" as siblingNames\n\n" &
  "const reproWorkspaceRoot {.strdefine.} = \"\"\n\n" &
  "static:\n" &
  "  doAssert siblingNames.siblingMarker == 1,\n" &
  "    \"siblingMarker is \" & $siblingNames.siblingMarker\n" &
  "  doAssert reproWorkspaceRoot == " & expectedRoot.escape & ",\n" &
  "    \"reproWorkspaceRoot is '\" & reproWorkspaceRoot & \"'\"\n\n" &
  "package workspaceRootProbe:\n" &
  "  executable placeholder:\n" &
  "    discard\n"

proc repo(dir, recipe: string): string =
  createDir(dir)
  writeFile(dir / "repro.nim", recipe)
  dir

proc extract(projectRoot, outDir: string): ProjectInterfaceArtifact =
  createDir(outDir)
  extractInterfaceFromModule(projectRoot / "repro.nim",
    outDir / "project-interface.rbsz", outDir / "project-interface.nim",
    workDir = getCurrentDir(), consumerRoot = projectRoot)

suite "the interface-extraction compile names the workspace root":

  test "a nested repo imports a sibling checkout by its workspace-relative path":
    withoutWorkspaceConfig:
      let base = scratchRoot("nested")
      defer: removeDir(base)
      let ws = workspace(base)
      let consumer = repo(ws / "group" / "consumer", consumerRecipe(ws))
      let artifact = extract(consumer, base / "out")
      check artifact.projectInterface.projectName == "workspaceRootProbe"
      check fileExists(base / "out" / "project-interface.rbsz")

  test "the same import resolves when the repo sits at the workspace root":
    withoutWorkspaceConfig:
      let base = scratchRoot("top-level")
      defer: removeDir(base)
      let ws = workspace(base)
      let consumer = repo(ws / "consumer", consumerRecipe(ws))
      let artifact = extract(consumer, base / "out")
      check artifact.projectInterface.projectName == "workspaceRootProbe"

  test "an edit to the imported sibling module re-keys the extraction":
    withoutWorkspaceConfig:
      let base = scratchRoot("sibling-edit")
      defer: removeDir(base)
      let ws = workspace(base)
      let consumer = repo(ws / "group" / "consumer", consumerRecipe(ws))
      let first = extract(consumer, base / "out")
      check first.projectInterface.projectName == "workspaceRootProbe"
      # The recipe's compile-time assertion now fails. A warm short-circuit
      # whose key left the sibling out would return the first artifact.
      writeSibling(ws, 2)
      var refused = ""
      try:
        discard extract(consumer, base / "out")
      except CatchableError as e:
        refused = e.msg
      check "siblingMarker is 2" in refused

  test "a recipe outside any workspace gets no workspace root":
    withoutWorkspaceConfig:
      let base = scratchRoot("no-workspace")
      defer: removeDir(base)
      let recipe =
        "import repro_project_dsl\n\n" &
        "const reproWorkspaceRoot {.strdefine.} = \"\"\n\n" &
        "static:\n" &
        "  doAssert reproWorkspaceRoot.len == 0,\n" &
        "    \"reproWorkspaceRoot is '\" & reproWorkspaceRoot & \"'\"\n\n" &
        "package noWorkspaceProbe:\n" &
        "  executable placeholder:\n" &
        "    discard\n"
      let consumer = repo(base / "standalone", recipe)
      let artifact = extract(consumer, base / "out")
      check artifact.projectInterface.projectName == "noWorkspaceProbe"
