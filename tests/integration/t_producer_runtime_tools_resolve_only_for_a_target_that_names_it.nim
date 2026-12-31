## A cross-repository producer's runtime tools are resolved only for a target
## whose action closure names the producer.
##
## Spec: External-Package-Catalog-Adapters.md §"Which Tools A Build Realizes"
## (a declared tool no selected action references is not resolved, probed or
## recorded) and Cross-Repo-Source-Consumption.md §4.2 point 5 (a producer's
## `runtimeDeps:` travel with its compiled channel, which a build admits only
## when the selected closure names the producer, §4.2c "Admission").
##
## The defect this pins: a consumer whose `uses:` names a producer that
## exports a Nim source root AND an executable, and whose producer declares
## `runtimeDeps:`, could not build ANY target under
## `--tool-provisioning=path` on a host lacking those runtime tools. The
## producer loop resolved the producer's runtime tools for every producer it
## discovered, before deciding whether the build used the producer at all.
## A runtime library with only a Nix arm is never realizable in path mode,
## and a runtime executable missing from PATH is refused, so a lint whose one
## action runs `sh` failed on tools that only the producer's executable needs.
##
## Fixture (black-box, the built `build/bin/repro`, every path in a fresh
## scratch directory):
##
##   develop/
##     toolsib/    the producer: `library toolsib` (src/toolsib.nim),
##                 `executable toolsib` built to build/bin/toolsib, and
##                 `runtimeDeps:` naming
##                   toolsibLib      a library: its only arm is a Nix arm
##                                   anchored on lib/libtoolsib.so
##                   toolsibMissing  an executable no host carries
##     consumer/   `uses: "toolsib"` (develop override to ../toolsib) and
##                 two actions:
##                   consumer.lint.stamp  runs `sh`/`mkdir` only; the
##                                        `lint` collection
##                   consumer.uses.toolsib runs the producer's executable;
##                                        the target `uses-toolsib`
##
## Cases:
##   1. `repro lint` exits 0 and runs the lint action. Neither runtime tool is
##      named in its output: they were not resolved. (Red before the fix: the
##      lint failed with "'toolsibLib' ... selects a library".)
##   2. Negative control: `repro build <consumer> uses-toolsib`, whose action
##      names the producer, still resolves the runtime tools and is refused on
##      `toolsibLib` under path mode, as before. This shows the fixture's
##      runtime tools are real and resolution still happens where the
##      producer's executable is consumed, so case 1 passes for the stated
##      reason and not because runtime tools stopped being resolved at all.
##
## No mock: the real `repro` binary, a real develop override and real
## path-mode resolution. Skip rule: `build/bin/repro` unbuilt.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import repro_test_support/reasoned_skip
import std/[os, osproc, strutils, unittest]

const ReprobuildRepoRoot = currentSourcePath().parentDir().parentDir().parentDir()
const reproBinary = ReprobuildRepoRoot / "build/bin/repro".addFileExt(ExeExt)

# A name no host carries, so path mode cannot find the runtime executable.
const missingToolName = "toolsib-runtime-tool-absent-6d1f"

const producerReproTemplate = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package toolsib:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"
    "chmod"

  runtimeDeps:
    "toolsibLib"
    "toolsibMissing"

  library toolsib:
    kind: static

  executable toolsib:
    name: "toolsib"

  build:
    discard shell(
      command = "mkdir -p build/bin && printf '#!/bin/sh\\necho toolsib-ran\\n' > build/bin/toolsib && chmod +x build/bin/toolsib",
      actionId = "toolsib.build.exe",
      extraOutputs = @["build/bin/toolsib"])

package toolsibLib:
  provisioning:
    nixPackage "nixpkgs#hello", executablePath = "lib/libtoolsib.so",
      nixpkgsRev = "0000000000000000000000000000000000000000",
      nixpkgsNarHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

  library toolsib_native

package toolsibMissing:
  provisioning:
    nixPackage "nixpkgs#hello", executablePath = "bin/MISSING_TOOL",
      nixpkgsRev = "0000000000000000000000000000000000000000",
      nixpkgsNarHash = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="

  executable toolsibMissing:
    name: "MISSING_TOOL"
"""

let producerRepro = producerReproTemplate.replace("MISSING_TOOL", missingToolName)

const producerModule = "proc toolsibGreeting*(): string = \"toolsib\"\n"

const consumerRepro = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

proc withToolIdentities(action: BuildActionDef;
                        tools: openArray[string]): BuildActionDef =
  appendRegisteredActionToolIdentityRefs(action.id, tools)
  action

package consumer:
  defaultToolProvisioning "path"

  uses:
    "sh"
    "mkdir"
    "toolsib"

  build:
    let lintStamp = shell(
      command = "mkdir -p build && printf linted > build/lint.stamp",
      actionId = "consumer.lint.stamp",
      extraOutputs = @["build/lint.stamp"],
      cacheable = false)
    discard collect("lint", actions = @[lintStamp])

    let usesToolsib = shell(
      command = "mkdir -p build && toolsib > build/used.txt",
      actionId = "consumer.uses.toolsib",
      extraOutputs = @["build/used.txt"],
      cacheable = false).withToolIdentities(["sh", "mkdir", "toolsib"])
    discard target("uses-toolsib", usesToolsib)
"""

const developOverrides = """
schema = "reprobuild.workspace.develop-overrides.v1"

[[override]]
package = "toolsib"
local_path = "../toolsib"
state = "editable"
created_at = "2026-12-28T00:00:00Z"
"""

proc q(value: string): string = quoteShell(value)

proc run(command, cwd: string): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc commonFlags(cacheRoot: string): string =
  " --tool-provisioning=path --daemon=off --log=quiet --progress=quiet" &
    " --measure=none --action-cache-root=" & q(cacheRoot)

suite "a producer's runtime tools follow the selected closure":

  test "lint resolves none of an unnamed producer's runtime tools":
    if not fileExists(reproBinary):
      skip("build/bin/repro unbuilt")
    else:
      let scratch = getTempDir() / "producer-runtime-scope-" &
        $getCurrentProcessId()
      removeDir(scratch)
      createDir(scratch)
      defer: removeDir(scratch)
      let savedStore = getEnv("REPRO_STORE_ROOT")
      putEnv("REPRO_STORE_ROOT", scratch / "store")
      defer:
        if savedStore.len > 0: putEnv("REPRO_STORE_ROOT", savedStore)
        else: delEnv("REPRO_STORE_ROOT")

      let devRoot = absolutePath(scratch / "develop")
      let producerRoot = devRoot / "toolsib"
      let consumerRoot = devRoot / "consumer"
      createDir(producerRoot / "src")
      writeFile(producerRoot / "repro.nim", producerRepro)
      writeFile(producerRoot / "src" / "toolsib.nim", producerModule)
      createDir(consumerRoot / ".repro")
      writeFile(consumerRoot / "repro.nim", consumerRepro)
      writeFile(consumerRoot / ".repro" / "develop-overrides.toml",
        developOverrides)
      let cacheRoot = absolutePath(scratch / "cache")
      createDir(cacheRoot)
      let reproAbs = absolutePath(reproBinary)

      # Anti-vacuity: the runtime executable really is absent here, so a
      # resolution of it could only be refused.
      require findExe(missingToolName).len == 0

      # Case 1: the lint's one action runs sh and mkdir only.
      let lintCmd = q(reproAbs) & " lint" & commonFlags(cacheRoot)
      checkpoint("lint: " & lintCmd)
      let lint = run(lintCmd, consumerRoot)
      checkpoint("lint exit=" & $lint.code)
      checkpoint(lint.output)
      check lint.code == 0
      check fileExists(consumerRoot / "build" / "lint.stamp")
      # Anti-vacuity: the lint discovered toolsib and extracted its interface,
      # so the gate below was really asked about it. Without this, a lint that
      # stopped honouring the develop override would pass on the base too.
      var toolsibInterfaces: seq[string]
      for path in walkDirRec(consumerRoot / ".repro" / "build"):
        if path.extractFilename == "producer-interface.rbsz" and
            "toolsib" in path.parentDir.extractFilename:
          toolsibInterfaces.add path
      checkpoint("toolsib interfaces: " & $toolsibInterfaces)
      check toolsibInterfaces.len > 0
      check "toolsibLib" notin lint.output
      check missingToolName notin lint.output
      check "selects a library" notin lint.output

      # Case 2 (negative control): a target whose action runs the producer's
      # executable still resolves the producer's runtime tools, and path
      # mode refuses the library one by name.
      let useCmd = q(reproAbs) & " build " & q(consumerRoot / "repro.nim") &
        " uses-toolsib" & commonFlags(cacheRoot)
      checkpoint("uses-toolsib: " & useCmd)
      let used = run(useCmd, consumerRoot)
      checkpoint("uses-toolsib exit=" & $used.code)
      checkpoint(used.output)
      check used.code != 0
      check used.output.contains("'toolsibLib'")
      check used.output.contains("selects a library")
