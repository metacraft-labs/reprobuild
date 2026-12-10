## How a lock-file designation travels down a dependency closure.
##
## The `propagation` module's rule, in its own words: "a pin at the
## dependency's own declaration wins, then the dependency-list split, then
## inheritance from the consumer". `nativeBuildDeps:` resolve under
## `hostTools`; `buildDeps:` and `runtimeDeps:` under the consuming artifact's
## lock file. A root artifact with no designation resolves under `default`,
## and a package that pins a lock file is built under it "whoever pulls it
## in" -- a root included.
##
## The walk is per (package, lock file), so a package reached under two lock
## files is instantiated twice, and the results are reported sorted.
##
## ## Test-double policy: NO mocks, doubles, or fakes
##
## `childLockFile` and `propagate` are the real functions the lock-generation
## path calls.

import std/[tables, unittest]

import repro_lock_files

const
  HostTools = HostToolsLockFileName
  TargetRuntime = "targetRuntime"

proc dep(name: string; platform = dpTarget): PropDep =
  PropDep(name: name, platform: platform)

proc pkg(name: string; deps: openArray[PropDep] = @[];
         pinned = ""): PropPackage =
  PropPackage(name: name, pinnedLockFile: pinned, deps: @deps)

proc root(package: string; lockFile = ""): PropRoot =
  PropRoot(artifact: package, package: package, lockFile: lockFile)

suite "designation propagation: one edge":

  test "a pin at the dependency's declaration wins over the list split":
    check childLockFile(TargetRuntime, dep("protoc", dpNative), "pinned") ==
      "pinned"
    check childLockFile(TargetRuntime, dep("libfoo", dpTarget), "pinned") ==
      "pinned"

  test "a `nativeBuildDeps:` edge resolves under `hostTools`":
    check childLockFile(TargetRuntime, dep("protoc", dpNative), "") ==
      HostTools

  test "`buildDeps:` and `runtimeDeps:` edges inherit the consumer's":
    check childLockFile(TargetRuntime, dep("libfoo", dpTarget), "") ==
      TargetRuntime
    check childLockFile(TargetRuntime, dep("libssl", dpRuntime), "") ==
      TargetRuntime

suite "designation propagation: the closure":

  test "a root with no designation resolves under `default`":
    let r = propagate([root("app")], [pkg("app")])
    check r.lockFilesInUse() == @[DefaultLockFileName]
    check r.packagesByLockFile[DefaultLockFileName] == @["app"]

  test "a pinned root package is built under its pin, whatever designated it":
    let r = propagate([root("protoc", TargetRuntime)],
      [pkg("protoc", pinned = HostTools)])
    check r.lockFilesInUse() == @[HostTools]
    check r.lockFilesByPackage["protoc"] == @[HostTools]

  test "a dependency pinned in its own declaration keeps its pin":
    # Written in `buildDeps:`, which would otherwise inherit `targetRuntime`.
    let r = propagate([root("app", TargetRuntime)],
      [pkg("app", [dep("codegen")]), pkg("codegen", pinned = HostTools)])
    check r.lockFilesByPackage["codegen"] == @[HostTools]

  test "a library reached under two lock files is instantiated twice":
    let r = propagate([root("app", TargetRuntime)],
      [pkg("app", [dep("zlib"), dep("protoc", dpNative)]),
       pkg("protoc", [dep("zlib")])])
    check r.instanceCount("zlib") == 2
    check r.instanceCount("app") == 1
    check r.instanceCount("absent") == 0
    # Discovered under `targetRuntime` first; reported sorted.
    check r.lockFilesByPackage["zlib"] == @[HostTools, TargetRuntime]

  test "each lock file's packages are reported sorted":
    let r = propagate([root("app")],
      [pkg("app", [dep("zlib"), dep("abseil")])])
    check r.packagesByLockFile[DefaultLockFileName] ==
      @["abseil", "app", "zlib"]

  test "the lock files in use are reported sorted":
    let r = propagate([root("ship", TargetRuntime), root("tool")],
      [pkg("ship", [dep("protoc", dpNative)])])
    check r.lockFilesInUse() == @[DefaultLockFileName, HostTools,
      TargetRuntime]

  test "a dependency cycle terminates, each package once per lock file":
    let r = propagate([root("a")],
      [pkg("a", [dep("b")]), pkg("b", [dep("a")])])
    check r.packagesByLockFile[DefaultLockFileName] == @["a", "b"]
    check r.instanceCount("a") == 1
    check r.instanceCount("b") == 1
