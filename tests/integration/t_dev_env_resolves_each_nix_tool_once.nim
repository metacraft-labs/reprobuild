## M19 deliverable 5, part 5c-ii, `t_dev_env_resolves_each_nix_tool_once`
## (Edge-Derived-Identities.md §5.4, the amendment "5c, the plan", items 4
## and 5).
##
## A development-environment activation (`repro exec`, `shell`, `run`,
## `tasks`) first makes sure of the compilers that compile the recipe
## (`ensureBootstrapToolchainEnv`). Each was realised by a private
## provisioning run of its own, configured apart from the command. Item 5
## makes them a bootstrap graph of their own, through the runner of the
## tools' bootstrap graph (`ensureBootstrapToolchain`).
##
## What this test asserts, through the real `repro exec`, cold and warm:
##   * the compilers are realised, into the user store's receipts;
##   * no private provisioning run starts: no record in any
##     `provisioning/cache`, under the project's `.repro` or the user store.
##
## Item 4, an activation that resolves each of its Nix tools once (today it
## realises each in its own graph and then again for its tool identity), is
## asserted here when it lands.
##
## MOCK POLICY -- NO MOCKS. The real graph-built `repro` activates a real
## recipe and realises the compilers by their routes on this host, with the
## host's Nix. The recipe's own tool comes from PATH
## (`REPRO_TOOL_PROVISIONING=path`), and the user store is the test's own
## (`REPRO_STORE_ROOT`).

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, streams, strtabs, strutils, tempfiles, unittest]

import repro_core/process_streams
import repro_test_support/reasoned_skip

const
  LinuxOnlyReason = "[platform N/A] M19's gates are specified on Linux"
  NoNixReason = "[host N/A] no nix on PATH; the tool is realised by Nix"

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))

const PathOnlyRecipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package devEnvProbe:
  uses:
    "sh"
  devEnv:
    setEnv "DEV_ENV_PROBE", "ready"
"""

proc exec(project, store, command: string):
    tuple[output: string; exitCode: int] =
  ## One `repro exec -- <command>`, as a developer runs it, with this test's
  ## user store.
  var env = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    env[key] = value
  env["REPRO_STORE_ROOT"] = store
  env["REPRO_TOOL_PROVISIONING"] = "path"
  env["REPRO_DAEMON"] = "off"
  # The compilers that compile the recipe are realised by their own routes,
  # not named by the caller (a development shell names them).
  for name in ["REPRO_NIM_COMPILER", "REPRO_BOOTSTRAP_CC"]:
    if env.hasKey(name):
      env.del(name)
  let p = startProcess(reproBin, workingDir = project,
    args = ["exec", "--", command], env = env,
    options = {poStdErrToStdOut})
  result.output = drainStream(p.outputStream)
  result.exitCode = p.waitForExit()
  p.close()

proc filesUnder(root, marker: string): seq[string] =
  if dirExists(root):
    for path in walkDirRec(root, yieldFilter = {pcFile}):
      if marker in path:
        result.add(path)

suite "a dev-env activation realises its toolchain in graphs":
  test "the compilers that compile the recipe are one bootstrap graph":
    # Item 5, alone: a recipe with no Nix tool, so whatever is realised is
    # the bootstrap toolchain. On this host its routes are Nix ones.
    when not defined(linux):
      skip(LinuxOnlyReason)
    else:
      if findExe("nix").len == 0:
        skip(NoNixReason)
      else:
        let root = createTempDir("repro-t-dev-env-compilers-", "")
        defer: removeDir(root)
        let project = root / "project"
        let store = root / "store"
        createDir(project)
        writeFile(project / "repro.nim", PathOnlyRecipe)
        for round in ["cold", "warm"]:
          checkpoint round
          let ran = exec(project, store, "true")
          checkpoint ran.output
          require ran.exitCode == 0
          # The compilers were realised, into the user store's receipts ...
          check filesUnder(store, "/provisioning/receipts/").len > 0
          # ... by the compilers' graph, not by a private run per compiler.
          check filesUnder(store, "/provisioning/cache/").len == 0
          check filesUnder(project / ".repro", "/provisioning/cache/").len == 0
