## `repro self install` (`installSelfImage` / `installPinnedImage`) refuses a
## tree that is not a runnable image BEFORE a prefix exists, and reports
## where the prefix it did realize lies.
##
## A reprobuild image is three programs (the thin client `bin/repro`, the
## engine and the graph helper); a pinned compiler is `bin/nim` plus `lib/`.
## `t_removing_the_pin_makes_the_version_collectable` covers an empty tree
## and `t_the_provider_compiler_pin_lives_in_the_lock` a compiler tree with
## no `lib/system.nim`; this file covers each of the other missing parts and
## the arguments an install cannot do without, through both entry points.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/cli_images
import repro_lock
import repro_selfhost
import repro_selfhost/install

const Platform = "amd64-linux"

proc imageWith(dir: string; names: openArray[string]): string =
  createDir(dir / "bin")
  for name in names:
    writeFile(dir / "bin" / name, "image " & name & "\n")
  dir

proc fullImage(dir: string): string =
  imageWith(dir, [selfExecutableName(), reprobuildEngineExeName(),
                  reprobuildHelperExeName()])

proc nimTree(dir: string; withExe = true): string =
  createDir(dir / "bin")
  if withExe:
    writeFile(dir / "bin" / addFileExt("nim", ExeExt), "nim\n")
  createDir(dir / "lib")
  writeFile(dir / "lib" / "system.nim", "# system\n")
  dir

proc lockPinning(version: string): string =
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  sol.packages["reprobuild"] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  for i in 0 ..< ld.packages.len:
    ld.packages[i].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, Platform)
  serializeLockedDependencies(ld)

template refusedWith(fragment: string; body: untyped) =
  var refused = false
  try:
    body
  except ValueError as err:
    refused = true
    checkpoint(err.msg)
    check err.msg.contains(fragment)
  check refused

suite "a reprobuild image missing one of its programs is refused":

  test "the thin client without the engine is refused, naming the engine":
    let root = createTempDir("repro-selfhost-noengine-", "")
    defer: removeDir(root)
    let tree = imageWith(root / "img", [selfExecutableName()])
    # The helper's refusal also says "no bin/" followed by a name that
    # begins with the engine's, so the engine's is matched up to its period.
    let noEngine = "but no bin/" & reprobuildEngineExeName() & ". "
    refusedWith(noEngine):
      discard installSelfImage(root / "store", "0.1.4", Platform, tree)
    refusedWith(noEngine):
      discard installPinnedImage(reprobuildPin(), root / "store", "0.1.4",
        Platform, tree)
    check listSelfPrefixes(root / "store").len == 0

  test "the client and engine without the graph helper are refused, naming it":
    let root = createTempDir("repro-selfhost-nohelper-", "")
    defer: removeDir(root)
    let tree = imageWith(root / "img",
      [selfExecutableName(), reprobuildEngineExeName()])
    refusedWith("no bin/" & reprobuildHelperExeName()):
      discard installSelfImage(root / "store", "0.1.4", Platform, tree)
    refusedWith("no bin/" & reprobuildHelperExeName()):
      discard installPinnedImage(reprobuildPin(), root / "store", "0.1.4",
        Platform, tree)
    check listSelfPrefixes(root / "store").len == 0

  test "a tree with every program but the thin client is refused":
    let root = createTempDir("repro-selfhost-noclient-", "")
    defer: removeDir(root)
    let tree = imageWith(root / "img",
      [reprobuildEngineExeName(), reprobuildHelperExeName()])
    refusedWith("has no " & selfDeclaredExecutablePath()):
      discard installSelfImage(root / "store", "0.1.4", Platform, tree)
    check listSelfPrefixes(root / "store").len == 0

suite "a compiler tree missing its compiler is refused":

  test "lib/ without bin/nim is refused, naming bin/nim":
    let root = createTempDir("repro-selfhost-nonim-", "")
    defer: removeDir(root)
    let tree = nimTree(root / "nim", withExe = false)
    refusedWith("has no " & pinnedDeclaredExecutablePath(providerNimPin())):
      discard installPinnedImage(providerNimPin(), root / "store", "2.2.10",
        Platform, tree)
    check listPinnedPrefixes(providerNimPin(), root / "store").len == 0

suite "an install needs a version, a platform and a tree":

  test "each missing argument is refused, through both entry points":
    let root = createTempDir("repro-selfhost-args-", "")
    defer: removeDir(root)
    let store = root / "store"
    let image = fullImage(root / "img")
    let compiler = nimTree(root / "nim")
    refusedWith("version is required"):
      discard installSelfImage(store, "", Platform, image)
    refusedWith("platform is required"):
      discard installSelfImage(store, "0.1.4", "", image)
    refusedWith("source tree does not exist"):
      discard installSelfImage(store, "0.1.4", Platform, root / "missing")
    refusedWith("source tree does not exist"):
      discard installSelfImage(store, "0.1.4", Platform, "")
    refusedWith("version is required"):
      discard installPinnedImage(providerNimPin(), store, "", Platform,
        compiler)
    refusedWith("platform is required"):
      discard installPinnedImage(providerNimPin(), store, "2.2.10", "",
        compiler)
    refusedWith("source tree does not exist"):
      discard installPinnedImage(providerNimPin(), store, "2.2.10", Platform,
        root / "missing")
    check listSelfPrefixes(store).len == 0
    check listPinnedPrefixes(providerNimPin(), store).len == 0

suite "an install reports the prefix it realized":

  test "the result names the prefix the lock's pin resolves to":
    let root = createTempDir("repro-selfhost-result-", "")
    defer: removeDir(root)
    let store = root / "store"
    let project = root / "proj"
    createDir(project)
    writeFile(project / "repro.lock", lockPinning("0.1.4"))
    let res = installSelfImage(store, "0.1.4", Platform,
      fullImage(root / "img"))
    let pin = selfPinForProject(project)
    check pin.state == spsPinned
    check res.version == "0.1.4"
    check res.platform == Platform
    check res.storeAddress == pin.storeHash
    check res.storeAddress == storeAddressFor("0.1.4", Platform)
    check res.prefixId == selfPrefixId(pin)
    check res.relativePath == selfPrefixRelativePath(store, pin)
    check res.absolutePath == selfPrefixAbsolutePath(store, pin)
    check res.executablePath == selfExecutableIn(res.absolutePath)
    check fileExists(res.executablePath)

  test "the first install realizes, the second finds it already present":
    let root = createTempDir("repro-selfhost-again-", "")
    defer: removeDir(root)
    let store = root / "store"
    let first = installSelfImage(store, "0.1.4", Platform,
      fullImage(root / "img"))
    check not first.alreadyPresent
    let second = installSelfImage(store, "0.1.4", Platform,
      fullImage(root / "img2"))
    check second.alreadyPresent
    check second.prefixId == first.prefixId
    check second.relativePath == first.relativePath
    check listSelfPrefixes(store).len == 1

    let nimFirst = installPinnedImage(providerNimPin(), store, "2.2.10",
      Platform, nimTree(root / "nim"))
    check not nimFirst.alreadyPresent
    check nimFirst.version == "2.2.10"
    check nimFirst.platform == Platform
    let nimSecond = installPinnedImage(providerNimPin(), store, "2.2.10",
      Platform, nimTree(root / "nim2"))
    check nimSecond.alreadyPresent
