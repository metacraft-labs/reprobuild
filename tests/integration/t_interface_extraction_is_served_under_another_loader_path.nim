## t_interface_extraction_is_served_under_another_loader_path — an
## up-to-date project built again from a shell that differs only in variables
## the extraction does not read gets its project interface from the cache,
## not from a second extraction compile.
##
## The defect it guards against (measured with reprobuild at `bfcb795f7`):
## the extraction edge inherited the caller's `LD_LIBRARY_PATH`, which GNU ld
## reads while linking the extraction's runner, so the monitor recorded it by
## value and a second build whose shell set it differently missed with
##
##   input changed: environment: LD_LIBRARY_PATH
##
## and re-extracted. A codetracer build re-extracted its project interface
## and all 35 cross-repo producer interfaces this way (3716 s, every target
## then `up-to-date`) because a test harness had set the variable. The other
## variables that harness changed (`XDG_STATE_HOME`, product paths such as
## `CT_BIN`, an extra `PATH` entry) were measured to hit already; they are
## kept in the second build so a regression in any of them fails here too.
##
## Fixed by declaring the variable for the extraction edge, as its `PATH` is
## declared (`extractInterfaceEdge`).
##
## MOCK POLICY — none. The real `build/bin/repro` runs real extraction
## compiles against a real recipe.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, streams, strtabs, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip
import repro_core/process_streams
import repro_core/process_env

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const Recipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package interfaceEnvProbe:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"

  build:
    let keyed = shell(
      command = "mkdir -p build && printf 'k\\n' > build/keyed.txt",
      actionId = "interface-env.keyed",
      extraOutputs = @["build/keyed.txt"])
    discard target("keyed", keyed)
"""

type BuildRun = object
  exitCode: int
  output: string
  report: JsonNode

proc build(project, actionCacheRoot: string;
    extraEnv: openArray[(string, string)] = []): BuildRun =
  var env = inheritedEnvTable()
  for (k, v) in extraEnv: env[k] = v
  let p = startProcess(reproBin, workingDir = project, args = ["build",
    "keyed", "--tool-provisioning=path", "--daemon=off", "--no-runquota",
    "--progress=quiet", "--log=quiet",
    "--action-cache-root=" & actionCacheRoot, "--write-report"], env = env,
    options = {poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()
  let reportPath = project / ".repro" / "build" / "repro" /
    "build-report.json"
  result.report =
    if fileExists(reportPath): parseFile(reportPath) else: newJObject()

proc explain(run: BuildRun): string =
  "exit=" & $run.exitCode & "\n--- interfaceExtractActions ---\n" &
    $run.report{"interfaceExtractActions"} & "\n--- output ---\n" & run.output

suite "the interface extraction is not keyed on the caller's loader path":

  test "a second build under another LD_LIBRARY_PATH is served from the cache":
    when defined(windows):
      skip("no LD_LIBRARY_PATH on Windows")
    else:
      if not fileExists(reproBin):
        checkpoint("missing " & reproBin & "; run `just build` first")
        fail()
      else:
        let root = createTempDir("repro-iface-env-", "")
        defer: removeDir(root)
        let actionCacheRoot = root / "action-cache"
        createDir(actionCacheRoot)
        let project = root / "project"
        createDir(project)
        writeFile(project / "repro.nim", Recipe)

        let first = build(project, actionCacheRoot)
        checkpoint("first: " & explain(first))
        require first.exitCode == 0
        let itemsA = first.report{"interfaceExtractActions"}.getElems()
        require itemsA.len >= 1
        check itemsA[0]{"launched"}.getBool

        let second = build(project, actionCacheRoot, [
          ("LD_LIBRARY_PATH", root / "no-such-lib" & ":" &
            getEnv("LD_LIBRARY_PATH")),
          ("XDG_STATE_HOME", root / "state"),
          ("CT_BIN", root / "ct"),
          ("PATH", root / "bin" & ":" & getEnv("PATH"))])
        checkpoint("second: " & explain(second))
        require second.exitCode == 0
        let itemsB = second.report{"interfaceExtractActions"}.getElems()
        require itemsB.len >= 1
        for item in itemsB:
          check not item{"launched"}.getBool
          check item{"cacheDecision"}.getStr in ["cdHit", "cdHybridCutoff"]
          check "environment" notin item{"cacheMissReason"}.getStr
