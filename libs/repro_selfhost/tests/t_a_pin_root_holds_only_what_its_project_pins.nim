## A pin root (`rkPin`, `pin:<package>:<project>`) holds exactly the prefix
## its project's lock pins, and nothing else:
##
## * `attachPinRoot` holds only an installed prefix, and re-attaching a
##   project to another prefix releases the one it held;
## * `dropPinRoot` releases it;
## * `prunePinRoots` drops a root whose project pins a version the store
##   does not hold, and leaves every root that is not a pin root alone,
##   whatever its id looks like;
## * `listSelfPrefixes` lists only prefixes the self-host adapter realized,
##   so a `reprobuild` realized by any other adapter is never mistaken for
##   an image a pin may exec.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/cli_images
import repro_lock
import repro_local_store
import repro_local_store/realization_hash
import repro_selfhost
import repro_selfhost/install

const Platform = "amd64-linux"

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

proc makeImage(dir, marker: string): string =
  createDir(dir / "bin")
  for name in [selfExecutableName(), reprobuildEngineExeName(),
               reprobuildHelperExeName()]:
    writeFile(dir / "bin" / name, "image " & marker & " " & name & "\n")
  dir

type Scenario = object
  root, store, project: string
  idA, idB: PrefixIdBytes

proc newScenario(): Scenario =
  ## Two installed versions and one project pinning the first; no roots.
  result.root = createTempDir("repro-selfhost-roots-", "")
  result.store = result.root / "store"
  result.project = result.root / "proj"
  createDir(result.store)
  createDir(result.project)
  writeFile(result.project / "repro.lock", lockPinning("0.1.4"))
  result.idA = installSelfImage(result.store, "0.1.4", Platform,
    makeImage(result.root / "img-a", "0.1.4")).prefixId
  result.idB = installSelfImage(result.store, "0.1.5", Platform,
    makeImage(result.root / "img-b", "0.1.5")).prefixId

proc gcQuarantined(storeRoot: string): seq[string] =
  var store = openStore(storeRoot)
  defer: store.close()
  for q in store.gc(graceSeconds = 0).quarantined:
    result.add(q.version)

proc held(storeRoot, rootId: string): seq[PrefixIdBytes] =
  var store = openStore(storeRoot)
  defer: store.close()
  store.prefixesHeldByRoot(rootId)

proc rootIds(storeRoot: string): seq[string] =
  var store = openStore(storeRoot)
  defer: store.close()
  for row in store.listRoots():
    result.add(row.rootId)

suite "attachPinRoot holds one installed prefix per project":

  test "a prefix the store does not hold is not attached":
    let s = newScenario()
    defer: removeDir(s.root)
    let absent = prefixIdFor("9.9.9", storeAddressFor("9.9.9", Platform))
    check not attachPinRoot(s.store, s.project, absent)
    check pinRootIdFor(s.project) notin rootIds(s.store)

  test "re-attaching a project to another prefix releases the first":
    let s = newScenario()
    defer: removeDir(s.root)
    check attachPinRoot(s.store, s.project, s.idA)
    check held(s.store, pinRootIdFor(s.project)) == @[s.idA]
    check attachPinRoot(s.store, s.project, s.idB)
    check held(s.store, pinRootIdFor(s.project)) == @[s.idB]
    check gcQuarantined(s.store) == @["0.1.4"]

  test "dropPinRoot releases what the project held":
    let s = newScenario()
    defer: removeDir(s.root)
    let other = s.root / "other-proj"
    check attachPinRoot(s.store, s.project, s.idA)
    check attachPinRoot(s.store, other, s.idB)
    dropPinRoot(s.store, s.project)
    check pinRootIdFor(s.project) notin rootIds(s.store)
    check pinRootIdFor(other) in rootIds(s.store)
    check gcQuarantined(s.store) == @["0.1.4"]

suite "prunePinRoots re-derives pin roots and nothing else":

  test "a project pinning a version the store does not hold is dropped":
    let s = newScenario()
    defer: removeDir(s.root)
    check attachPinRoot(s.store, s.project, s.idA)
    writeFile(s.project / "repro.lock", lockPinning("0.1.9"))
    let outcomes = prunePinRoots(s.store)
    check outcomes.len == 1
    check outcomes[0].rootId == pinRootIdFor(s.project)
    check outcomes[0].action == praDropped
    check outcomes[0].reason.contains("no prefix for it is installed")
    check outcomes[0].prefixIdHex == ""
    check pinRootIdFor(s.project) notin rootIds(s.store)

  test "a tampered pin holds nothing, even where its address is installed":
    # Re-stamping the platform leaves a store hash that IS installed (the
    # one `repro lock refresh` wrote for the real platform), so only the
    # tamper check stands between the edit and a root on that prefix.
    let s = newScenario()
    defer: removeDir(s.root)
    check attachPinRoot(s.store, s.project, s.idA)
    writeFile(s.project / "repro.lock", lockPinning("0.1.4").replace(
      "platform = \"" & Platform & "\"", "platform = \"amd64-windows\""))
    let pin = selfPinForProject(s.project)
    check pin.state == spsTampered
    let outcomes = prunePinRoots(s.store)
    check outcomes.len == 1
    check outcomes[0].action == praDropped
    check outcomes[0].reason == pin.detail
    check pinRootIdFor(s.project) notin rootIds(s.store)

  test "a root of another kind is left alone, whatever its id looks like":
    let s = newScenario()
    defer: removeDir(s.root)
    let lookalike = pinRootIdFor(s.root / "no-such-project")
    var store = openStore(s.store)
    store.registerRoot(lookalike, rkProfile)
    store.attachPrefixToRoot(lookalike, s.idA)
    store.close()
    check prunePinRoots(s.store).len == 0
    check lookalike in rootIds(s.store)
    check held(s.store, lookalike) == @[s.idA]
    check gcQuarantined(s.store) == @["0.1.5"]

suite "only the self-host adapter's prefixes are reprobuild images":

  test "a reprobuild realized by another adapter is not listed":
    let s = newScenario()
    defer: removeDir(s.root)
    let foreignId = computeRealizationHash(SelfPackageName, "0.1.6", "nix",
      "nix-identity", "bin/" & selfExecutableName())
    var store = openStore(s.store)
    discard store.realizePrefix(foreignId, StoreReceiptHint(
        adapter: "nix", packageName: SelfPackageName, version: "0.1.6",
        declaredExecutablePath: "bin/" & selfExecutableName(),
        exportedExecutables: @[selfExecutableName()],
        lockIdentity: "nix-identity"),
      proc (stagingDir: string; mechanism: var string) =
      createDir(stagingDir / "bin")
      writeFile(stagingDir / "bin" / selfExecutableName(), "foreign\n")
      mechanism = "copy")
    store.close()
    var versions: seq[string]
    for row in listSelfPrefixes(s.store):
      check row.adapter == SelfHostAdapter
      check row.packageName == SelfPackageName
      versions.add(row.version)
    check versions.len == 2
    check "0.1.6" notin versions

  test "a prefix of the self-host adapter under another name is not listed":
    let s = newScenario()
    defer: removeDir(s.root)
    let otherId = computeRealizationHash("not-reprobuild", "0.1.4",
      SelfHostAdapter, "other-identity", "bin/" & selfExecutableName())
    var store = openStore(s.store)
    discard store.realizePrefix(otherId, StoreReceiptHint(
        adapter: SelfHostAdapter, packageName: "not-reprobuild",
        version: "0.1.4",
        declaredExecutablePath: "bin/" & selfExecutableName(),
        exportedExecutables: @[selfExecutableName()],
        lockIdentity: "other-identity"),
      proc (stagingDir: string; mechanism: var string) =
      createDir(stagingDir / "bin")
      writeFile(stagingDir / "bin" / selfExecutableName(), "other\n")
      mechanism = "copy")
    store.close()
    check listSelfPrefixes(s.store).len == 2
    for row in listSelfPrefixes(s.store):
      check row.packageName == SelfPackageName
