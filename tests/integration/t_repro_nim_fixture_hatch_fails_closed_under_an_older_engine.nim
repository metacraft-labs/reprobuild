## Reprobuild's own recipe compiles under an engine older than the network
## escape-hatch declaration, and its nix package fixture edge then fails
## closed (SEC-844).
##
## Sandbox-And-Monitoring.md, "An engine that cannot carry the declaration
## fails the edge closed". Every gate that runs the org-pinned engine compiles
## `repro.nim`. The fixture edge's `nix build` needs the network escape hatch,
## and an engine that predates `withNetworkEscapeHatch` cannot declare it. The
## recipe must still compile there, and the edge must neither run undeclared
## nor disappear.
##
## THE CASES, each a real `repro graph --json` of this checkout:
##
## 1. **An older engine** (`REPRO_OLDER_ENGINE`: a `repro` built before
##    `withNetworkEscapeHatch`, such as the org pin 0.2.38). The graph is
##    produced, so the recipe compiles. The fixture edge is still there under
##    its id, outputs and collection, but it declares no hatch and its command
##    runs neither `nix` nor the fixture script. That command, run, exits 1
##    and prints `NixPackageFixtureNeedsHatch` (`repro_recipe_support.nim`):
##    it fails closed.
##    It fails before doing any work: run in an empty directory, it leaves no
##    fixture output behind.
## 2. **Its consumers depend on it**: the execute edge that runs both gates
##    of the installed package (`nixPackageGateSources`; they are grouped
##    into one edge) has the fixture action as a dependency and does not
##    take its output as optional.
## 3. **A consumer of a failing edge fails too, uncached** (the older
##    engine, on a small project of the same shape): a producer edge that
##    fails the way the substitute does, and a consumer taking its output.
##    The build fails, the consumer never runs, and a second build fails the
##    same way: the failure is neither cached nor read as a skip.
## 4. **CONTROL: this tree's engine** (`build/bin/repro`). The fixture edge
##    runs `scripts/build_nix_package_fixture.sh` and declares the hatch, as
##    before.
##
## Falsifiable: with the recipe's fallback branch registering the real edge
## (without a declaration), case 1 finds the nix build undeclared. With the
## `when declared(...)` test forced false, case 4 finds the failing edge. And
## with the guard removed (the `networkEscapeHatch` argument back on
## `shell()`), case 1's graph fails to compile the recipe.
##
## NO MOCKS: real engines, the real recipe, a real graph.

import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support/reasoned_skip

let repoRoot = currentSourcePath().parentDir.parentDir.parentDir

proc recipeConst(name: string): string =
  ## A string constant of `repro_recipe_support.nim`, which `repro.nim`
  ## includes (so it is read, not imported).
  for line in readFile(repoRoot / "repro_recipe_support.nim").splitLines():
    let t = line.strip()
    if t.startsWith(name & "* = \""):
      return t[name.len + 5 .. ^1].strip(chars = {'"'})
  doAssert false, name & " not found in repro_recipe_support.nim"

let
  nixPackageFixtureActionId = recipeConst("nixPackageFixtureActionId")
  nixPackageOutPathFixture = recipeConst("nixPackageOutPathFixture")

proc ownSources(engine: string): seq[string] =
  ## The command prefix that makes an older `engine` compile providers
  ## against its OWN sources, as a gate that runs it does: without
  ## `REPROBUILD_SOURCE_ROOT`, which the test harness points at this tree
  ## (whose DSL has the declaration the older engine lacks).
  if engine == getEnv("REPRO_OLDER_ENGINE"):
    @["env", "-u", "REPROBUILD_SOURCE_ROOT", "-u", "REPROBUILD_PACKAGES_ROOT"]
  else: @[]

var graphs: seq[(string, tuple[node: JsonNode, output: string, code: int])]
  ## One graph per engine: each is a full provider compile of this recipe.

proc graphJsonUncached(engine: string; selector = ""):
    tuple[node: JsonNode, output: string, code: int] =
  ## `repro graph --json` of this checkout by `engine`, with its build state
  ## in a temporary directory.
  let tmp = createTempDir("hatchcompat-", "")
  defer: removeDir(tmp)
  let errFile = tmp / "stderr.txt"
  let (output, code) = execCmdEx(quoteShellCommand(ownSources(engine) & @[
    engine, "graph", repoRoot & selector, "--tool-provisioning=path",
    "--work-root=" & tmp / "work",
    "--action-cache-root=" & tmp / "action-cache", "--json"]) &
    " 2>" & quoteShell(errFile), workingDir = repoRoot)
  let err = try: readFile(errFile) except CatchableError: ""
  result.output = err & output
  result.code = code
  if code == 0:
    try: result.node = parseJson(output)
    except CatchableError: discard

const DownstreamRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package failClosedDownstreamProbe:
  defaultToolProvisioning "path"

  uses:
    "nim"
    "sh"

  build:
    discard nim.nimRepropathsConfig()
    # The substitute's shape: fails before any work, never cached.
    let producer = shell(
      command = "echo 'refused: no declaration' >&2; exit 1",
      actionId = "probe.fixture",
      extraOutputs = @["fixture.txt"],
      cacheable = false)
    let consumer = shell(
      command = "cat fixture.txt > consumed.txt",
      actionId = "probe.consumer",
      extraInputs = @["fixture.txt"],
      extraOutputs = @["consumed.txt"])
    discard producer
    discard target("consumer", consumer)
"""
  ## A producer that fails the way the fixture's substitute does, and a
  ## consumer that takes its output, as the gates take the fixture's.

proc graphJson(engine: string; selector = ""):
    tuple[node: JsonNode, output: string, code: int] =
  ## One graph per engine and selector (`#test`: the test collection).
  let key = engine & selector
  for (e, g) in graphs:
    if e == key: return g
  result = graphJsonUncached(engine, selector)
  graphs.add((key, result))

proc fixtureAction(graph: JsonNode): JsonNode =
  if graph.isNil or not graph.hasKey("actions"): return nil
  for a in graph["actions"]:
    if a{"id"}.getStr == nixPackageFixtureActionId: return a

proc argvText(action: JsonNode): string =
  var parts: seq[string]
  for p in action{"argv"}: parts.add p.getStr
  parts.join(" ")

suite "the nix package fixture edge under an engine older than the hatch":
  when defined(linux) or defined(macosx):
    test "an older engine compiles the recipe and the edge fails closed":
      let engine = getEnv("REPRO_OLDER_ENGINE")
      if engine.len == 0:
        skip("needs REPRO_OLDER_ENGINE, a repro built before " &
          "withNetworkEscapeHatch (the org pin 0.2.38 when this was written)")
      else:
        let g = graphJson(engine)
        checkpoint g.output[max(0, g.output.len - 4000) .. ^1]
        # Anti-vacuity: the engine compiled against its own sources, not
        # this tree's (whose DSL has the declaration).
        check "selected by $REPROBUILD_SOURCE_ROOT" notin g.output
        # The recipe compiles: no provider compile error from repro.nim.
        require g.code == 0
        let a = fixtureAction(g.node)
        require not a.isNil
        let argv = argvText(a)
        checkpoint argv
        # Not run undeclared: no hatch, and neither nix nor the script.
        check a{"networkEscapeHatch"}.getStr == ""
        check "build_nix_package_fixture.sh" notin argv
        # Its whole command is the message and the failure: nothing else
        # runs (the message itself names `nix build`, so no word check).
        var cmdArgs: seq[string]
        for p in a{"argv"}: cmdArgs.add p.getStr
        require cmdArgs.len > 0
        check cmdArgs[^1].startsWith("echo ")
        check cmdArgs[^1].endsWith(" >&2; exit 1")
        # Not dropped: the same outputs, so a gate that needs them fails.
        check nixPackageOutPathFixture in $a{"outputs"}
        # Fails closed, saying why.
        var args: seq[string]
        for p in a{"argv"}: args.add p.getStr
        require args.len > 0
        let scratch = createTempDir("hatchcompat-run-", "")
        defer: removeDir(scratch)
        let (o, c) = execCmdEx(quoteShellCommand(args), workingDir = scratch)
        checkpoint o
        check c == 1
        # No work first: nothing written where the fixture's output goes.
        check not fileExists(scratch / nixPackageOutPathFixture)
        check not dirExists(scratch / "build")
        # `NixPackageFixtureNeedsHatch`.
        check "the nix package fixture is not built by this engine" in o
        check "withNetworkEscapeHatch" in o

    test "the gates that run the installed package depend on the edge":
      let engine = getEnv("REPRO_OLDER_ENGINE")
      if engine.len == 0:
        skip("needs REPRO_OLDER_ENGINE (see the first case)")
      else:
        # The test collection: the gates' execute edges are in it.
        let g = graphJson(engine, "#test")
        checkpoint g.output[max(0, g.output.len - 2000) .. ^1]
        require g.code == 0
        var consumers: seq[string]
        for a in g.node["actions"]:
          if a{"id"}.getStr == nixPackageFixtureActionId: continue
          let text = $a
          if "nix_package" in text or "nix-package" in text:
            checkpoint "mentions the fixture: " & a{"id"}.getStr
          if nixPackageFixtureActionId notin $a{"deps"} and
              nixPackageOutPathFixture notin $a{"inputs"}:
            continue
          consumers.add a{"id"}.getStr
          checkpoint a{"id"}.getStr & " deps " & $a{"deps"}
          # A hard dependency, and not an optional input.
          check nixPackageFixtureActionId in $a{"deps"}
          check nixPackageOutPathFixture notin $a{"optionalOutputs"}
        checkpoint $consumers
        # Anti-vacuity: the gates' edge was found. Both gates
        # (`nixPackageGateSources`, under tests/e2e/m83) run in one grouped
        # execute edge (`reprobuild.test_execute.t_group_tests_e2e_m83_<n>`).
        check consumers.len >= 1
        check consumers.anyIt("e2e_m83" in it)

    test "a consumer of a failing producer fails too, and nothing is cached":
      let engine = getEnv("REPRO_OLDER_ENGINE")
      if engine.len == 0:
        skip("needs REPRO_OLDER_ENGINE (see the first case)")
      else:
        let root = createTempDir("hatchcompat-down-", "")
        defer: removeDir(root)
        let project = root / "project"
        createDir(project)
        writeFile(project / "repro.nim", DownstreamRecipe)
        proc buildOnce(): tuple[output: string, exitCode: int] =
          execCmdEx(quoteShellCommand(ownSources(engine) & @[engine, "build",
            ".", "--tool-provisioning=path", "--daemon=off", "--no-runquota",
            "--progress=quiet", "--action-cache-root=" & root / "cache"]),
            workingDir = project)
        for round in 1 .. 2:
          let r = buildOnce()
          checkpoint "round " & $round & " exit " & $r.exitCode & "\n" & r.output
          check r.exitCode != 0
          check "refused: no declaration" in r.output
          # The consumer never ran, and the producer wrote nothing.
          check not fileExists(project / "consumed.txt")
          check not fileExists(project / "fixture.txt")

    test "control: this tree's engine declares the hatch on the real edge":
      let engine = repoRoot / "build" / "bin" / "repro"
      if not fileExists(engine):
        skip("needs this tree's engine at build/bin/repro (just build)")
      else:
        let g = graphJson(engine)
        checkpoint g.output[max(0, g.output.len - 4000) .. ^1]
        require g.code == 0
        let a = fixtureAction(g.node)
        require not a.isNil
        let argv = argvText(a)
        checkpoint argv
        check "scripts/build_nix_package_fixture.sh" in argv
        check a{"networkEscapeHatch"}.getStr ==
          "nix build drives the nix-daemon, which fetches and substitutes " &
          "on its behalf"
