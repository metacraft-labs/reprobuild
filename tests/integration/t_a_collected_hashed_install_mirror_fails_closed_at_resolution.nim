## A hashed install mirror that the store has collected fails closed when a
## consumer resolves it.
##
## The property. When a dependency's realization sidecar names a hashed
## store prefix, the install-mirror resolver binds the consumer to THAT
## prefix. If the store no longer holds it -- an eager `Store.gc`, such as the
## one `repro home apply` runs after every successful apply, collected it --
## the resolution is an ambiguous correctness failure and must fail closed,
## naming the prefix:
##   * mode `hashed` must not return the missing path (compilers and linkers
##     skip `-I` / `-L` / pkg-config directories that do not exist, so the
##     build would silently pick up whatever else is on the search path);
##   * mode `hashed-with-legacy-fallback` must not fall back to the mutable
##     legacy mirror (the build would bind to state the sidecar does not name).
## The legacy fallback is only for a dependency that has NO hashed realization
## recorded; the control suite pins that, and pins that the same resolution
## before the collection returns the live prefix, so a red result here cannot
## come from the fixture.
##
## The provocation follows the production order: the production publisher
## (`publishInstallMirrorToStore`) puts the mirror into a real store and
## writes the sidecar; the production `Store.gc` (with its default grace, as
## the home-apply pipeline calls it) collects whatever no root holds; the
## production resolver (`packageInstallMirrorRoot`, which every
## `-I`/`-L`/pkg-config/CMake helper goes through) then resolves the
## dependency.
##
## MOCK POLICY: none. Every case runs the production publisher, a real
## `Store` on a real temporary directory and the production resolver. The
## only process state the test sets is the two environment variables the
## resolver reads (`REPRO_INSTALL_MIRROR_MODE`, `REPRO_STORE_ROOT`), and it
## clears `REPRO_VARIANTS` so the build is native.

import std/[os, strutils, tempfiles, unittest]

import repro_local_store
import repro_project_dsl/install_mirror_resolver
import repro_project_dsl/install_mirror_publish

const DepName = "fail-closed-demo"
const NoSidecarDepName = "never-published-demo"
const DepVersion = "1.0"

type SavedEnv = seq[tuple[name: string; wasSet: bool; value: string]]

proc setEnvFor(vars: openArray[tuple[name, value: string]];
               unset: openArray[string]): SavedEnv =
  for (name, value) in vars:
    result.add((name, existsEnv(name), getEnv(name)))
    putEnv(name, value)
  for name in unset:
    result.add((name, existsEnv(name), getEnv(name)))
    delEnv(name)

proc restoreEnv(saved: SavedEnv) =
  for (name, wasSet, value) in saved:
    if wasSet: putEnv(name, value)
    else: delEnv(name)

proc forceRemove(root: string) =
  ## Fixture teardown: the published prefix and the pending-deletion tree are
  ## read-only, so restore the directories' write bits before removing.
  if not dirExists(root): return
  for entry in walkDirRec(root, yieldFilter = {pcDir}, followFilter = {pcDir}):
    try: setFilePermissions(entry, {fpUserRead, fpUserWrite, fpUserExec})
    except OSError: discard
  try: setFilePermissions(root, {fpUserRead, fpUserWrite, fpUserExec})
  except OSError: discard
  try: removeDir(root) except OSError: discard

type
  Fixture = object
    root, storeRoot, recipesRoot: string

  Resolution = object
    path: string
    error: string

proc legacyMirror(f: Fixture; depName: string): string =
  (f.recipesRoot / depName / ".repro" / "output" / "install").replace("\\", "/")

proc newFixture(): Fixture =
  result.root = createTempDir("repro-fail-closed-mirror-", "")
  result.storeRoot = result.root / "store"
  result.recipesRoot = result.root / "recipes"
  # Both dependencies have a populated legacy (mutable) mirror, so a
  # fallback to it is observable: it exists and has the header.
  for dep in [DepName, NoSidecarDepName]:
    let includeDir = result.legacyMirror(dep) / "usr" / "include"
    createDir(includeDir)
    writeFile(includeDir / (dep & ".h"), "#define FROM_" & dep.replace("-", "_") &
      " 1\n")

proc publish(f: Fixture): InstallMirrorPublishResult =
  ## The producer side, as `repro-install-mirror-publish` runs it: the
  ## staged legacy mirror is published into the store and the sidecar
  ## records the prefix.
  result = publishInstallMirrorToStore(f.recipesRoot, DepName, DepVersion,
    f.legacyMirror(DepName), f.storeRoot)
  doAssert dirExists(result.absolutePath),
    "SETUP: the publisher did not leave the prefix at " & result.absolutePath
  let info = readRealizationInfoFile(f.recipesRoot, DepName)
  doAssert info.storeRelativePath == result.storeRelativePath,
    "SETUP: the sidecar does not record the published prefix (" &
    info.storeRelativePath & " vs " & result.storeRelativePath & ")"

proc collectLikeHomeApply(f: Fixture; published: InstallMirrorPublishResult) =
  ## The eager GC step of `repro home apply`: `gc(store)` with its default
  ## grace, on the same store.
  var store = openStore(f.storeRoot)
  defer: store.close()
  let report = store.gc()
  var collected = false
  for row in report.quarantined:
    if prefixIdHex(row.prefixId) == published.realizationHashHex:
      collected = true
  doAssert collected,
    "SETUP: Store.gc did not collect the published prefix " &
    published.storeRelativePath & " (quarantined " & $report.quarantined.len &
    " prefixes)"
  doAssert not dirExists(published.absolutePath),
    "SETUP: the collected prefix is still at " & published.absolutePath

proc resolve(f: Fixture; depName, mode: string): Resolution =
  let saved = setEnvFor(
    [(InstallMirrorModeEnvVar, mode), (install_mirror_resolver.StoreRootEnvVar, f.storeRoot)],
    ["REPRO_VARIANTS"])
  defer: restoreEnv(saved)
  try:
    result.path = packageInstallMirrorRoot(f.recipesRoot, depName)
  except CatchableError as err:
    result.error = err.msg

proc describe(f: Fixture; r: Resolution; depName: string): string =
  if r.error.len > 0:
    return "failed: " & r.error
  result = "returned " & r.path
  if r.path == f.legacyMirror(depName):
    result.add(" -- the legacy mirror")
  if not dirExists(r.path):
    result.add(" -- which does not exist")

proc namesPrefix(error: string; published: InstallMirrorPublishResult): bool =
  published.storeRelativePath in error or
    published.realizationHashHex in error

proc failClosedViolation(f: Fixture; mode: string;
                         published: InstallMirrorPublishResult): string =
  ## "" when resolving the dependency in `mode` failed and named the missing
  ## prefix; otherwise what the resolver did instead.
  let r = f.resolve(DepName, mode)
  if r.error.len == 0:
    "mode " & mode & " did not fail closed after Store.gc " &
      "collected the prefix the sidecar records (" &
      published.storeRelativePath & "): it " & f.describe(r, DepName)
  elif not namesPrefix(r.error, published):
    "mode " & mode & " failed, but without naming the missing " &
      "prefix " & published.storeRelativePath & ": " & r.error
  else:
    ""

suite "a collected hashed install mirror fails closed at resolution":
  test "mode hashed fails, naming the prefix, instead of returning the missing path":
    let f = newFixture()
    defer: forceRemove(f.root)
    let published = f.publish()
    f.collectLikeHomeApply(published)
    let violation = f.failClosedViolation($immHashed, published)
    checkpoint(violation)
    check violation.len == 0

  test "mode hashed-with-legacy-fallback fails, naming the prefix, instead of falling back to the legacy mirror":
    let f = newFixture()
    defer: forceRemove(f.root)
    let published = f.publish()
    f.collectLikeHomeApply(published)
    let violation = f.failClosedViolation($immHashedWithLegacyFallback,
      published)
    checkpoint(violation)
    check violation.len == 0

suite "control: the same resolutions without the collection":
  test "before the collection, both hashed modes resolve the live prefix":
    let f = newFixture()
    defer: forceRemove(f.root)
    let published = f.publish()
    for mode in [$immHashed, $immHashedWithLegacyFallback]:
      let r = f.resolve(DepName, mode)
      checkpoint("mode " & mode & ": " & f.describe(r, DepName))
      check r.error.len == 0
      check r.path == published.absolutePath
      check dirExists(r.path)

  test "a dependency with no sidecar falls back to the legacy mirror in both hashed modes":
    let f = newFixture()
    defer: forceRemove(f.root)
    # Publish the OTHER dependency and collect it, so the store and the GC
    # are exercised exactly as in the hostile cases.
    let published = f.publish()
    f.collectLikeHomeApply(published)
    for mode in [$immHashed, $immHashedWithLegacyFallback]:
      let r = f.resolve(NoSidecarDepName, mode)
      checkpoint("mode " & mode & ": " & f.describe(r, NoSidecarDepName))
      check r.error.len == 0
      check r.path == f.legacyMirror(NoSidecarDepName)
