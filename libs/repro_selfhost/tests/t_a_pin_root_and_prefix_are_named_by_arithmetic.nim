## The names a pin produces -- its pin root id, its prefix id, its prefix
## path and the receipt the store writes for it -- are arithmetic over the
## lock, and each one says what it is.
##
## * A pin root id names ONE project however its path is spelled, so a
##   superseded version is not kept alive by a second root for the same
##   project.
## * The compiler's prefix id is fixed by the same fold as reprobuild's
##   (`t_the_provider_compiler_pin_lives_in_the_lock` pins reprobuild's).
## * A prefix an older build installed under its 16-hex name is found there.
## * The realized prefix's receipt names the adapter, the image path and the
##   lock identity the prefix id was computed from.

import std/[os, strutils, tables, tempfiles, unittest]

import repro_core/cli_images
import repro_lock
import repro_local_store
import repro_local_store/realization_hash
import repro_test_support/legacy_store_prefixes
import repro_selfhost
import repro_selfhost/install

const Platform = "amd64-linux"

proc lockPinning(name, version: string): string =
  var sol = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: true)
  sol.packages[name] = version
  var ld = lockedDepsFromSolved(solutionToLock(sol, Platform, ""))
  for i in 0 ..< ld.packages.len:
    ld.packages[i].source = "store"
  ld.deps = lockedDepsFromPackages(ld.packages, Platform)
  serializeLockedDependencies(ld)

proc makeReprobuildImage(dir: string): string =
  createDir(dir / "bin")
  for name in [selfExecutableName(), reprobuildEngineExeName(),
               reprobuildHelperExeName()]:
    writeFile(dir / "bin" / name, "image " & name & "\n")
  dir

proc makeNimTree(dir: string): string =
  createDir(dir / "bin")
  writeFile(dir / "bin" / addFileExt("nim", ExeExt), "nim\n")
  createDir(dir / "lib")
  writeFile(dir / "lib" / "system.nim", "# system\n")
  dir

suite "a pin root names one project however its path is spelled":

  test "trailing separators do not make a second root":
    let project = getTempDir() / "repro-selfhost-some-project"
    for pkg in [reprobuildPin(), providerNimPin()]:
      let plain = pinRootIdFor(pkg, project)
      check pinRootIdFor(pkg, project & "/") == plain
      check pinRootIdFor(pkg, project & "//") == plain
      check pinRootIdFor(pkg, project & "///") == plain
      check projectRootFromPinRootId(pkg, plain) == project

  test "a relative spelling names the absolute project":
    let rel = "repro-selfhost-relative-project"
    check pinRootIdFor(rel) == pinRootIdFor(getCurrentDir() / rel)
    check projectRootFromPinRootId(pinRootIdFor(rel)) ==
      getCurrentDir() / rel

  test "the filesystem root is a project like any other, and inverts":
    when not defined(windows):
      check pinRootIdFor("/") == PinRootPrefix & "/"
      check projectRootFromPinRootId(pinRootIdFor("/")) == "/"

suite "the compiler prefix id is the same fold as reprobuild's":

  test "the nim prefix id folds the nim adapter, lock identity and image path":
    let h = storeAddressFor(providerNimPin(), "2.2.10", Platform)
    let expected = computeRealizationHash("nim", "2.2.10",
      "reprobuild-provider-nim", "blake3:" & h,
      "bin/" & addFileExt("nim", ExeExt))
    check prefixIdFor(providerNimPin(), "2.2.10", h) == expected
    check ProviderNimAdapter == "reprobuild-provider-nim"

suite "a prefix is found where the store put it":

  test "a prefix an older build named at 16 hex is where the pin resolves":
    let root = createTempDir("repro-selfhost-legacy-", "")
    defer: removeDir(root)
    let storeRoot = root / "store"
    let project = root / "proj"
    createDir(project)
    writeFile(project / "repro.lock", lockPinning("reprobuild", "0.1.4"))
    discard installSelfImage(storeRoot, "0.1.4", Platform,
      makeReprobuildImage(root / "img"))
    let pin = selfPinForProject(project)
    check pin.state == spsPinned
    let fresh = selfPrefixAbsolutePath(storeRoot, pin)
    check fresh == storeRoot / selfPrefixRelativePath(pin)

    var store = openStore(storeRoot)
    let legacyRel = store.renameToLegacyWidth(selfPrefixId(pin))
    store.close()
    check legacyRel != selfPrefixRelativePath(pin)
    check selfPrefixRelativePath(storeRoot, pin) == legacyRel
    check selfPrefixAbsolutePath(storeRoot, pin) == storeRoot / legacyRel
    check fileExists(selfExecutableIn(selfPrefixAbsolutePath(storeRoot, pin)))
    # The store-independent overload still names where a NEW prefix goes.
    check selfPrefixRelativePath(pin) != legacyRel

suite "the receipt says what the prefix is":

  test "a reprobuild image's receipt names its adapter, image and identity":
    let root = createTempDir("repro-selfhost-receipt-", "")
    defer: removeDir(root)
    let res = installSelfImage(root / "store", "0.1.4", Platform,
      makeReprobuildImage(root / "img"))
    let receipt = readReceiptFile(res.absolutePath / ReceiptFileName)
    check receipt.adapter == SelfHostAdapter
    check receipt.packageName == SelfPackageName
    check receipt.version == "0.1.4"
    check receipt.declaredExecutablePath == selfDeclaredExecutablePath()
    check receipt.exportedExecutables == @[selfExecutableName()]
    check receipt.lockIdentity == selfLockIdentity(res.storeAddress)

  test "a pinned compiler's receipt names its own adapter, image and identity":
    let root = createTempDir("repro-selfhost-receipt-nim-", "")
    defer: removeDir(root)
    let pkg = providerNimPin()
    let res = installPinnedImage(pkg, root / "store", "2.2.10", Platform,
      makeNimTree(root / "nim"))
    let receipt = readReceiptFile(res.absolutePath / ReceiptFileName)
    check receipt.adapter == ProviderNimAdapter
    check receipt.packageName == ProviderNimPackageName
    check receipt.declaredExecutablePath == pinnedDeclaredExecutablePath(pkg)
    check receipt.declaredExecutablePath == "bin/" & addFileExt("nim", ExeExt)
    check receipt.exportedExecutables == @[pinnedExecutableName(pkg)]
    check receipt.lockIdentity == "blake3:" & res.storeAddress
