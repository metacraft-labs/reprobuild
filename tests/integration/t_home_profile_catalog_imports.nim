## Federated-Catalog-Imports.md § Home profiles: a home profile imports
## catalogs by identity (`repro-catalogs.toml` beside `home.nim`), read from
## the shared bare clone at the pinned commit -- the planner resolves a
## package only the import defines from the PUBLISHED artifacts, with no
## provider compiled and no checkout read. Two suites:
##
##   * home_profile_imports_catalog_by_identity -- plan (resolution and
##     selection), export (`catalogImports`) and the import's coordinate for a
##     package defined only by an imported catalog; a checkout of the catalog
##     beside the profile, and a working tree that differs from its commit,
##     change nothing;
##   * home_profile_import_refusals -- a `ref` import, a package defined by an
##     import and by a `reprobuild-packages` catalog, a commit the remote does
##     not serve, artifacts failing their checks, a contribution to a
##     package no import defines. (IFD export of a profile with imports is
##     refused in `reprobuild.lib`: nix/tests/lib.nix.)
##   * pn7_home_profile_fetches_pinned_catalog -- Federated-Catalog-Imports.md
##     § Home profiles, "Fetching the pin" (PN7): an empty clones root (the
##     default one, and the `REPRO_WORKSPACE_CLONES` override) is filled with
##     a full, non-shallow bare clone and the import is read; a pin no branch
##     advertises is fetched by id; a clone of another repository and a
##     non-clone directory at the clone's path are refused and left alone;
##     with the commit present and the remote unreachable, nothing is
##     fetched. The edge's own pin checks are also driven directly.
##
## The world is the hermetic federated fixture: real git repositories, the
## production publisher, a shared bare clone filled by `git fetch`. No mocks.
## The fixture's remotes are `https://example.invalid/...` (the remote shape
## rule admits https only), so the fetch cases reach the fixture upstream
## through the user's git configuration -- a `url.<file-url>.insteadOf` in a
## file named by `GIT_CONFIG_GLOBAL`. That is the configuration the fetch is
## specified to honour (manager ruling 2, "credentials as `repro ws sync`
## uses them"), and discovery never reads it (it removes every `GIT_*`
## variable), so the rewrite reaches only the fetch, as a user's credential
## or transport settings would. It is real git over a real transport, not a
## stand-in for one.
##
## Falsifying mutations (each red, then restored): the reader returns no
## imports -> every case of the first suite is red; the reader accepts a `ref`
## -> the ref refusal is red; the clash check is skipped -> the clash
## refusal is red. PN7: discovery maps an absent tree or blob to a damaged
## store instead of an absent revision -> the commit-without-blobs case is
## red; the reader does not fetch on an absent revision ->
## the empty-root cases are red; the by-id fetch is removed -> the
## unadvertised-pin case is red; the edge's origin check is removed -> the
## foreign-origin edge case is red; the edge's presence check is removed ->
## the offline edge case is red.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[json, os, osproc, sequtils, strutils, tables, tempfiles, unittest]

import repro_build_engine
import git_tool
import git_actions

import repro_interface_artifacts
import repro_cli_support
import repro_cli_support/home_catalog_imports
import repro_cli_support/home_export
import repro_home_apply
import repro_home_apply/catalog_projection
import repro_home_apply/package_catalog
import repro_tool_profiles

import ./federated_catalog_fixture

# The world -- two archives, three published catalogs, a shared clone -- is
# built on the first case that RUNS, from each suite's `setup`, not at module
# scope: module-level code runs whenever the binary starts, so building it
# there made the runner's `--list-json` probe publish every catalog (and
# exceed its 300 s budget on a loaded host). The cases still share one world
# per process, as they did.
var
  fixtureBuilt = false
  root, shared: string
  archiveA, archiveB: FixtureArchive
  env: HermeticEnvironment
  world: StandardWorld
  profileDir, profilePath: string

proc buildFixture() =
  if fixtureBuilt:
    return
  fixtureBuilt = true
  root = createTempDir("repro-home-imports-", "")
  shared = root / "shared"
  createDir(shared)
  archiveA = buildFixtureArchive(shared, "a1", "tool-from-a",
    FedToolTopDir, FedToolExecutable)
  archiveB = buildFixtureArchive(shared, "b1", "tool-from-b",
    FedToolTopDir, FedToolExecutable)
  env = enterHermeticEnvironment(root)
  world = newStandardWorld(root, "home", archiveA, archiveB, env.clonesRoot)

  profileDir = root / "profile"
  createDir(profileDir)
  profilePath = profileDir / "home.nim"
  writeFile(profilePath, "# a profile; the imports tests never compile it\n")

proc declaration(imports: seq[string]): string =
  "schema = \"reprobuild.catalog-imports.v1\"\n\n" & imports.join("\n")

proc importTable(repo, remote, pin: string): string =
  "[[import]]\nrepo = \"" & repo & "\"\nremote = \"" & remote & "\"\n" & pin &
    "\n"

proc declare(imports: seq[string]) =
  writeFile(profileDir / "repro-catalogs.toml", declaration(imports))

proc standardDeclaration() =
  declare(@[
    importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & world.revPackages & "\""),
    importTable(FedRepoA, world.a.remote,
      "commit = \"" & world.revA1 & "\"")])

proc refusalOf(body: proc ()): string =
  try:
    body()
    ""
  except CatchableError as err:
    err.msg

proc fileUrl(path: string): string =
  when defined(windows): "file:///" & path.replace('\\', '/')
  else: "file://" & path

var transportSerial = 0

proc withTransport[T](body: proc (): T;
                      targets: seq[(string, string)] = @[]): T =
  ## Run ``body`` with the user's git configuration (`GIT_CONFIG_GLOBAL`)
  ## rewriting each fixture remote to its upstream (``targets`` overrides the
  ## destination, e.g. to a path that does not exist: an unreachable
  ## remote). See the module docstring for why this is not a mock.
  inc transportSerial
  let cfg = root / ("transport-" & $transportSerial & ".gitconfig")
  var text = ""
  var rewrites = @[(world.packages.remote, world.packages.upstream),
    (world.a.remote, world.a.upstream)]
  for t in targets:
    for i in 0 ..< rewrites.len:
      if rewrites[i][0] == t[0]:
        rewrites[i][1] = t[1]
  for (remote, upstream) in rewrites:
    text.add("[url \"" & fileUrl(upstream) & "\"]\n\tinsteadOf = " &
      remote & "\n")
  writeFile(cfg, text)
  let had = existsEnv("GIT_CONFIG_GLOBAL")
  let saved = getEnv("GIT_CONFIG_GLOBAL")
  putEnv("GIT_CONFIG_GLOBAL", cfg)
  defer:
    if had: putEnv("GIT_CONFIG_GLOBAL", saved)
    else: delEnv("GIT_CONFIG_GLOBAL")
  body()

var rootSerial = 0

proc freshClonesRoot(): string =
  ## A new, empty clones root, named by `REPRO_WORKSPACE_CLONES` (ruling 3:
  ## the override root is fetched into). Restored by `restoreClonesRoot`.
  inc rootSerial
  result = root / ("fresh-clones-" & $rootSerial)
  putEnv("REPRO_WORKSPACE_CLONES", result)

proc restoreClonesRoot() =
  putEnv("REPRO_WORKSPACE_CLONES", env.clonesRoot)

proc gitAt(bare: string; args: varargs[string]): string =
  git(@["--git-dir=" & bare] & @args).strip()

proc gitOk(bare: string; args: varargs[string]): bool =
  execCmdEx("git --git-dir=" & quoteShell(bare) & " " &
    args.mapIt(quoteShell(it)).join(" ")).exitCode == 0

suite "home_profile_imports_catalog_by_identity":
  setup:
    buildFixture()

  test "a package only an import defines is planned from its artifacts":
    standardDeclaration()
    let imported = readHomeCatalogImports(profilePath)
    check imported.declared
    check FedToolPackage in imported.packages
    check imported.coordinates.len == 2
    check imported.packages[FedToolPackage].coordinate.revision ==
      world.revPackages
    let scratch = root / "scratch-plan"
    let catalog = projectCatalogPackages([FedToolPackage], profilePath,
      scratch, [], imported)
    check FedToolPackage in catalog.uses
    check catalog.importedFrom[FedToolPackage].repo == FedRepoPackages
    check not dirExists(scratch)     # no synthetic recipe, no compile
    let use = catalog.uses[FedToolPackage]
    check use.executableName == FedToolExecutable
    check use.tarballProvisioning.len == 1
    check use.tarballProvisioning[0].url == archiveA.url
    # The selection a plan makes: the realization the contribution gave.
    let resolution = resolveProfilePackage(FedToolPackage,
      hostRealizationTarget(), @[rkTarball], catalog = catalog)
    check resolution.selection.tarball.url == archiveA.url

  test "the export records the import's coordinate":
    standardDeclaration()
    let imported = readHomeCatalogImports(profilePath)
    let doc = catalogImportsDocument(imported, @[FedToolPackage, "other"])
    check doc.len == 2
    var seen = initTable[string, JsonNode]()
    for node in doc:
      seen[node["repo"].getStr] = node
    check seen[FedRepoPackages]["revision"].getStr == world.revPackages
    check seen[FedRepoPackages]["packages"].len == 1
    check seen[FedRepoPackages]["packages"][0].getStr == FedToolPackage
    check seen[FedRepoA]["packages"].len == 0
    check seen[FedRepoPackages]["interfaceArtifact"].getStr.len == 64
    check HomeExportSchemaVersion == 6

  test "a checkout beside the profile and a differing working tree are ignored":
    standardDeclaration()
    let before = readHomeCatalogImports(profilePath)
    # A checkout of the imported catalog beside the profile, with other
    # content, and the upstream's working tree edited after the commit.
    let beside = root / FedRepoPackages
    createDir(beside / "published-interfaces")
    writeFile(beside / "published-interfaces" / "other.rbsz", "not an artifact")
    writeFile(beside / "repro.nim", "# a different catalog entirely\n")
    for f in walkDir(world.packages.upstream / "published-interfaces"):
      writeFile(f.path, "tampered after the commit")
    let after = readHomeCatalogImports(profilePath)
    check after.packages[FedToolPackage].use ==
      before.packages[FedToolPackage].use
    check after.coordinates == before.coordinates

suite "home_profile_import_refusals":
  setup:
    buildFixture()

  test "a ref import is refused: a home profile pins by commit":
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "ref = \"main\"")])
    let msg = refusalOf(proc () = discard readHomeCatalogImports(profilePath))
    check "pins by `commit` only" in msg
    check FedRepoPackages in msg

  test "an import of another kind is refused, not read as provisioning":
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "kind = \"nimble-index\"\ncommit = \"" & world.revPackages & "\"")])
    let msg = refusalOf(proc () = discard readHomeCatalogImports(profilePath))
    check "is of kind `nimble-index`" in msg
    check FedRepoPackages in msg

  test "a policy table in a home profile's declaration is refused":
    # Accepting and ignoring it would let two contributions of one package
    # be resolved by sort order instead of by the profile's stated choice.
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & world.revPackages & "\"")])
    let path = profileDir / "repro-catalogs.toml"
    writeFile(path, readFile(path) &
      "\n[[policy]]\npackage = \"" & FedToolPackage &
      "\"\ncontributor = \"github:metacraft-labs/x\"\n")
    let msg = refusalOf(proc () = discard readHomeCatalogImports(profilePath))
    check "`[[policy]]` table" in msg
    check FedToolPackage in msg

  test "a package defined by an import and by reprobuild-packages is refused":
    standardDeclaration()
    let imported = readHomeCatalogImports(profilePath)
    let other = root / "other-catalog"
    createDir(other / "packages" / "interfaces" / FedToolPackage)
    writeFile(other / "packages" / "interfaces" / FedToolPackage / "repro.nim",
      "import repro_project_dsl\npackage " & FedToolPackage &
      ":\n  discard\n")
    let saved = getEnv("REPROBUILD_PACKAGES_ROOT")
    putEnv("REPROBUILD_PACKAGES_ROOT", other)
    defer:
      if saved.len > 0: putEnv("REPROBUILD_PACKAGES_ROOT", saved)
      else: delEnv("REPROBUILD_PACKAGES_ROOT")
    let msg = refusalOf(proc () =
      discard projectCatalogPackages([FedToolPackage], profilePath,
        root / "scratch-clash", [], imported))
    check "a package is defined once" in msg
    check FedToolPackage in msg
    check FedRepoPackages in msg
    check "other-catalog" in msg

  test "a commit the remote does not serve is refused, naming the import":
    # PN7: the missing commit is fetched first; the fixture upstream does not
    # have it, so the fetch is refused and nothing else is read. A fresh root,
    # so the fetch does not change the pool the other cases read.
    discard freshClonesRoot()
    defer: restoreClonesRoot()
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & repeat('1', 40) & "\"")])
    let msg = withTransport(proc (): string =
      refusalOf(proc () = discard readHomeCatalogImports(profilePath)))
    check "fetching it failed" in msg
    check "did not serve commit " & repeat('1', 40) in msg
    check FedRepoPackages in msg

  test "artifacts that fail their checks are refused":
    let bad = initCatalogRepo(root / "bad", "bad-catalog",
      fedRemote("home", "bad-catalog"))
    discard git(["checkout", "-q", "-b", "main"], bad.upstream)
    createDir(bad.upstream / "published-interfaces")
    writeFile(bad.upstream / "published-interfaces" / "broken.rbsz",
      "this is not an interface artifact")
    discard git(["add", "-A"], bad.upstream)
    discard git(["commit", "-q", "-m", "publish garbage"], bad.upstream)
    let rev = git(["rev-parse", "HEAD"], bad.upstream).strip()
    discard bad.syncSharedClone(env.clonesRoot)
    declare(@[importTable("bad-catalog", bad.remote,
      "commit = \"" & rev & "\"")])
    let msg = refusalOf(proc () = discard readHomeCatalogImports(profilePath))
    check "bad-catalog" in msg
    check "broken.rbsz" in msg

  test "a contribution to a package no import defines is refused":
    # Catalog A alone: it contributes to federatedTool, whose canonical
    # interface the other catalog publishes.
    declare(@[importTable(FedRepoA, world.a.remote,
      "commit = \"" & world.revA1 & "\"")])
    let msg = refusalOf(proc () = discard readHomeCatalogImports(profilePath))
    check "targets a package no import of the profile defines" in msg
    check FedToolPackage in msg

suite "pn7_home_profile_fetches_pinned_catalog":
  test "an empty override root is filled with a full clone and read":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    standardDeclaration()
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    check FedToolPackage in imported.packages
    check imported.packages[FedToolPackage].coordinate.revision ==
      world.revPackages
    let bare = sharedCloneOf(clones, world.packages.remote)
    check gitAt(bare, "config", "--get-all", "remote.origin.url") ==
      world.packages.remote
    check gitAt(bare, "rev-parse", "--is-bare-repository") == "true"
    check not fileExists(bare / "shallow")       # never shallow
    check gitOk(bare, "cat-file", "-e", world.revPackages & "^{commit}")
    # The full refresh brought every advertised branch, not just the pin.
    check gitAt(bare, "rev-parse", "refs/heads/main") ==
      git(["rev-parse", "main"], world.packages.upstream).strip()

  test "the default clones root is used when no override is set":
    let xdg = root / "xdg-default"
    let saved = getEnv("REPRO_WORKSPACE_CLONES")
    let hadXdg = existsEnv("XDG_CACHE_HOME")
    let savedXdg = getEnv("XDG_CACHE_HOME")
    let savedProfile = getEnv("USERPROFILE")
    delEnv("REPRO_WORKSPACE_CLONES")
    putEnv("XDG_CACHE_HOME", xdg)
    # On Windows the default root follows the profile's drive when it is not
    # the user profile's (RA-5): put the user profile beside the fixture, so
    # the resolution under test is the XDG one on every host and never a
    # real shared root.
    when defined(windows): putEnv("USERPROFILE", root)
    defer:
      putEnv("REPRO_WORKSPACE_CLONES", saved)
      if hadXdg: putEnv("XDG_CACHE_HOME", savedXdg)
      else: delEnv("XDG_CACHE_HOME")
      when defined(windows): putEnv("USERPROFILE", savedProfile)
    standardDeclaration()
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    check FedToolPackage in imported.packages
    let bare = sharedCloneOf(xdg / "reprobuild" / "clones",
      world.packages.remote)
    check gitOk(bare, "cat-file", "-e", world.revPackages & "^{commit}")

  test "a pin no branch advertises is fetched by id":
    # A commit with the published tree that only a detached HEAD reached.
    let up = world.packages.upstream
    discard git(["checkout", "-q", "--detach", "main"], up)
    discard git(["commit", "-q", "--allow-empty", "-m", "unadvertised"], up)
    let pin = git(["rev-parse", "HEAD"], up).strip()
    discard git(["checkout", "-q", "main"], up)
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & pin & "\""), importTable(FedRepoA, world.a.remote,
      "commit = \"" & world.revA1 & "\"")])
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    check imported.packages[FedToolPackage].coordinate.revision == pin
    let bare = sharedCloneOf(clones, world.packages.remote)
    checkpoint("pin " & pin & "\nbare refs:\n" & gitAt(bare, "for-each-ref") &
      "\nupstream refs:\n" & git(["for-each-ref"], up) & "\nbare config:\n" &
      gitAt(bare, "config", "--list", "--local"))
    check gitOk(bare, "rev-parse", "--verify", "-q", CatalogPinRefPrefix & pin)
    check not fileExists(bare / "shallow")

  test "a filtered pool that lacks the pin's blobs is repaired":
    # `prepareSharedBare` makes `origin` a promisor, and many real pools also
    # carry `partialclonefilter=blob:none` from a filtered clone or a lazy
    # fetch (measured on home-pc, 2026-11-29: codetracer.git, blocktracer.git
    # and others). With such a pool, and a remote that honours the filter as
    # GitHub does, a refresh brings a new commit and its trees without its
    # blobs. The upstream allows filtering here; without that git ignores the
    # filter and this case would pass for the wrong reason.
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    standardDeclaration()
    discard withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))      # the pool, made by the edge
    let bare = sharedCloneOf(clones, world.a.remote)
    check gitAt(bare, "config", "remote.origin.promisor") == "true"
    discard gitAt(bare, "config", "remote.origin.partialclonefilter",
      "blob:none")
    discard git(["config", "uploadpack.allowFilter", "true"], world.a.upstream)
    defer: discard git(["config", "--unset", "uploadpack.allowFilter"],
      world.a.upstream)
    let a2 = world.a.publishRevision(fedCatalogSource("fedCatalogA",
      [fedContribution(FedContributorA, archiveB, world.toolFingerprint)]),
      "publish A2", branch = "a2")
    discard git(["checkout", "-q", "main"], world.a.upstream)
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & world.revPackages & "\""), importTable(FedRepoA,
      world.a.remote, "commit = \"" & a2.revision & "\"")])
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    check imported.packages[FedToolPackage].use.tarballProvisioning[0].url ==
      archiveB.url
    # The refresh alone left blobs behind; the by-id refetch completed it.
    check gitOk(bare, "rev-parse", "--verify", "-q",
      CatalogPinRefPrefix & a2.revision)

  test "a pool holding the pinned commit without its blobs is repaired":
    # The commit and its trees reached the pool through a filtered refresh
    # (as `repro ws sync` leaves a blob-filtered pool); its artifact blobs
    # did not. Discovery must treat that as absent, not as a damaged store.
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    standardDeclaration()
    discard withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    let bare = sharedCloneOf(clones, world.a.remote)
    discard gitAt(bare, "config", "remote.origin.partialclonefilter",
      "blob:none")
    discard git(["config", "uploadpack.allowFilter", "true"], world.a.upstream)
    defer: discard git(["config", "--unset", "uploadpack.allowFilter"],
      world.a.upstream)
    let a3 = world.a.publishRevision(fedCatalogSource("fedCatalogA",
      [fedContribution(FedContributorB, archiveA, world.toolFingerprint)]),
      "publish A3", branch = "a3")
    discard git(["checkout", "-q", "main"], world.a.upstream)
    let fetched = withTransport(proc (): int =
      execCmdEx("git --git-dir=" & quoteShell(bare) &
        " fetch -q --filter=blob:none origin +refs/heads/*:refs/heads/*").
        exitCode)
    check fetched == 0
    check gitOk(bare, "cat-file", "-e", a3.revision & "^{commit}")
    # Lazy fetch off for the probe, set in the shell command: an `env` table
    # would replace the whole environment (PATH included).
    let probe = execCmdEx("GIT_NO_LAZY_FETCH=1 git --git-dir=" &
      quoteShell(bare) & " rev-list --objects --no-walk --missing=print " &
      a3.revision)
    checkpoint("probe exit " & $probe.exitCode & ": " & probe.output)
    check probe.exitCode == 0
    check "\n?" in "\n" & probe.output   # the precondition: blobs absent
    declare(@[importTable(FedRepoPackages, world.packages.remote,
      "commit = \"" & world.revPackages & "\""), importTable(FedRepoA,
      world.a.remote, "commit = \"" & a3.revision & "\"")])
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath))
    check imported.packages[FedToolPackage].use.tarballProvisioning[0].url ==
      archiveA.url
    check imported.coordinates.len == 2
    check gitOk(bare, "rev-parse", "--verify", "-q",
      CatalogPinRefPrefix & a3.revision)

  test "a clone of another repository is refused and not fetched into":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    let bare = sharedCloneOf(clones, world.packages.remote)
    createDir(bare)
    discard git(["init", "-q", "--bare", bare])
    discard gitAt(bare, "config", "remote.origin.url",
      "https://example.invalid/home/somebody-else")
    standardDeclaration()
    let msg = withTransport(proc (): string =
      refusalOf(proc () = discard readHomeCatalogImports(profilePath)))
    check FedRepoPackages in msg
    check "somebody-else" in msg
    check not fileExists(bare / "FETCH_HEAD")
    check not gitOk(bare, "cat-file", "-e", world.revPackages & "^{commit}")

  test "a directory that is not a clone is refused and left alone":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    let bare = sharedCloneOf(clones, world.packages.remote)
    createDir(bare)
    writeFile(bare / "keep-me.txt", "not a repository")
    standardDeclaration()
    let msg = withTransport(proc (): string =
      refusalOf(proc () = discard readHomeCatalogImports(profilePath)))
    check FedRepoPackages in msg
    check "is not a git repository" in msg
    check readFile(bare / "keep-me.txt") == "not a repository"

  test "offline with the commit present: read, nothing fetched":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    let bare = world.packages.syncSharedClone(clones)
    discard world.a.syncSharedClone(clones)
    removeFile(bare / "FETCH_HEAD")
    standardDeclaration()
    let gone = root / "no-such-upstream"
    let imported = withTransport(proc (): ImportedCatalogs =
      readHomeCatalogImports(profilePath),
      @[(world.packages.remote, gone), (world.a.remote, gone)])
    check FedToolPackage in imported.packages
    check not fileExists(bare / "FETCH_HEAD")

suite "pn7_refresh_edge_pin_checks":
  # The edge driven directly, for the two checks discovery would otherwise
  # pre-empt (it refuses a foreign clone and serves a present commit before
  # the edge ever runs).
  proc runPinned(bare, remote, pin: string): ActionResult =
    let identity = resolveGitTool(tpmPathOnly, getEnv("PATH"))
    let scratch = createTempDir("pn7-edge-", "", root)
    var act = gitRefreshBareAction("pin", identity, remoteUrl = remote,
      barePath = bare, receiptPath = "receipt", pinnedRevision = pin)
    act.cwd = scratch
    var config = defaultBuildEngineConfig(scratch / "engine")
    config.suppressTrace = true
    config.fallbackToRunQuotaBypass = true
    runBuild(graph([act]), config).results[0]

  test "the edge refuses a foreign origin without fetching":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    let bare = sharedCloneOf(clones, world.packages.remote)
    createDir(bare)
    discard git(["init", "-q", "--bare", bare])
    discard gitAt(bare, "config", "remote.origin.url",
      "https://example.invalid/home/somebody-else")
    let r = withTransport(proc (): ActionResult =
      runPinned(bare, world.packages.remote, world.revPackages))
    check r.status == asFailed
    check r.reason == "refresh-bare-foreign-origin"
    check not fileExists(bare / "FETCH_HEAD")

  test "the edge serves a present commit with the remote unreachable":
    let clones = freshClonesRoot()
    defer: restoreClonesRoot()
    let bare = world.packages.syncSharedClone(clones)
    removeFile(bare / "FETCH_HEAD")
    let r = withTransport(proc (): ActionResult =
      runPinned(bare, world.packages.remote, world.revPackages),
      @[(world.packages.remote, root / "no-such-upstream")])
    checkpoint(r.reason & " " & r.stderr)
    check r.status == asSucceeded
    check not fileExists(bare / "FETCH_HEAD")
