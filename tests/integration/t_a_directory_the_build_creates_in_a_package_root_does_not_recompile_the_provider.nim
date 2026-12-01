## t_a_directory_the_build_creates_in_a_package_root_does_not_recompile_the_provider
## -- a directory a build creates inside a sibling package root the provider
## compile searches does not make the next build compile the provider again.
##
## The defect (measured 2026-11-26 on codetracer's `just build-once`). Every
## recipe compiled against a sibling reprobuild checkout searches
## `../codetracer/src` for the `ct_incremental_adapter` package
## (`resolveCtIncrementalAdapterPath`). Deciding whether such a package root
## may displace an SDK root (`protectSdkCompilePaths`) LISTED the root, inside
## the monitored provider compile, so the compile was keyed on every entry of
## codetracer's `src/`. codetracer's own build creates
## `src/build-debug-repro/`, so the first re-run of a fresh checkout compiled
## the provider again on both edges: the two edges' records differed in the
## listing of `codetracer/src` and nothing else. The decision now probes the
## SDK's module names under the root instead (`providesAnyModule`).
##
## What is graded, in codetracer's shape: a workspace holding the SDK (a
## symlink to this checkout, named by `REPROBUILD_REPO_ROOT`) and a
## `codetracer` project whose `src/` holds `ct_incremental_adapter.nim`. The
## project's own build writes `src/build-out/keyed.txt`. It is built twice
## against one empty action cache:
##
##   * NOT VACUOUS: the provider compile's command names `codetracer/src` as
##     a `--path`, so the root really reached the compile;
##   * the first build compiles the provider (positive control) and creates
##     `src/build-out/`;
##   * the second must not compile it (`compiled=false` for the invocation).
##
## Negative control: `REPRO_TEST_SDK_ROOT` names another SDK tree, so the
## test can be run against a release and its own sources. Against
## 0.2.36 the second build reports `compiled=true`.
##
## MOCK POLICY -- none. The real `build/bin/repro` (or `$REPROBUILD_REPRO`)
## compiles a real recipe in real directories.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

proc repoRoot(): string =
  currentSourcePath().parentDir.parentDir.parentDir

let reproBin = getEnv("REPROBUILD_REPRO",
  repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt))
let sdkRoot = getEnv("REPRO_TEST_SDK_ROOT", repoRoot())

const Recipe = """
import repro_project_dsl
import repro_dsl_stdlib/packages/sh

package packageRootProbe:
  defaultToolProvisioning "path"

  uses:
    "nim"
    "sh"
    "mkdir >=1"

  build:
    let keyed = shell(
      command = "mkdir -p src/build-out && printf 'k\\n' > src/build-out/keyed.txt",
      actionId = "package-root.keyed",
      extraOutputs = @["src/build-out/keyed.txt"])
    appendRegisteredActionToolIdentityRefs(keyed.id, ["mkdir"])
    discard target("keyed", keyed)
"""

proc build(project, actionCacheRoot, diagnostics, sdk: string):
    tuple[output: string, exitCode: int] =
  let command = "env -u CODETRACER_SRC -u CODETRACER_PINNED_SRC " &
    "REPROBUILD_REPO_ROOT=" & quoteShell(sdk) & " " &
    quoteShellCommand([reproBin, "build", ".",
      "--tool-provisioning=path", "--daemon=off", "--no-runquota",
      "--progress=quiet", "--action-cache-root=" & actionCacheRoot,
      "--write-diagnostics=" & diagnostics])
  execCmdEx(command, workingDir = project)

proc providerLine(diagnostics: string): string =
  for line in readFile(diagnostics).splitLines():
    if line.startsWith("providerCompileAction:"):
      return line

proc commandNames(project, root: string): bool =
  ## Whether a provider-compile artifact under `project` carries `--path:root`.
  for path in walkDirRec(project / ".repro"):
    if path.endsWith("provider-compile.rbsz") and
        ("--path:" & root) in readFile(path):
      return true

suite "a directory the build creates in a package root":
  test "the second build does not compile the provider":
    when defined(windows):
      skip("the sibling package-root layout is exercised on POSIX hosts")
    else:
      if not fileExists(reproBin):
        checkpoint("missing " & reproBin & "; run `just build` first")
        fail()
      else:
        let root = createTempDir("repro-package-root-", "")
        defer: removeDir(root)
        let ws = root / "ws"
        createDir(ws)
        createSymlink(sdkRoot, ws / "reprobuild")
        let project = ws / "codetracer"
        createDir(project / "src")
        writeFile(project / "repro.nim", Recipe)
        writeFile(project / "src" / "ct_incremental_adapter.nim",
          "proc adapterProbe*(): int = 1\n")
        let cache = root / "action-cache"
        createDir(cache)
        let sdk = ws / "reprobuild"

        let first = build(project, cache, root / "first.diag", sdk)
        checkpoint("first: exit=" & $first.exitCode & "\n" & first.output)
        require first.exitCode == 0
        let firstLine = providerLine(root / "first.diag")
        checkpoint("first: " & firstLine)
        check "compiled=true" in firstLine
        check dirExists(project / "src" / "build-out")
        # Not vacuous: the root the build wrote into is on the compile's path.
        check commandNames(project, project / "src")

        let second = build(project, cache, root / "second.diag", sdk)
        checkpoint("second: exit=" & $second.exitCode & "\n" & second.output)
        require second.exitCode == 0
        let secondLine = providerLine(root / "second.diag")
        checkpoint("second: " & secondLine)
        for line in readFile(root / "second.diag").splitLines():
          if line.startsWith("providerCompileEdge:") or
              line.startsWith("  cache-miss:"):
            checkpoint("second: " & line)
        check secondLine.len > 0
        check "compiled=false" in secondLine
