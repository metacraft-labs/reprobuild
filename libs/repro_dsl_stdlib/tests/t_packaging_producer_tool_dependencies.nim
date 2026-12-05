## §6 rule 2: a project that depends on a producer transitively depends
## on the producer's TOOL — hermetically, with no host assumptions and
## no engine provisioning.
##
## Distribution-And-Packaging.md §6:
##
##   "A format producer (``dist.deb``, ``dist.rpm``, …) declares a
##   genuine build-graph dependency on the tool package it needs.
##   Therefore **a project that depends on a producer transitively
##   depends on the underlying tool** … Dependency-on-a-recipe ⇒
##   dependency-on-its-tools is the whole point."
##
## This is the milestone's central hermeticity claim, and it is the one
## most easily satisfied in appearance only: a producer that simply
## spelled ``dpkg-deb`` into an argv and hoped the host had one would
## look identical in the source and would work on the maintainer's
## machine.
##
## What makes it real in reprobuild is a specific pair of registrations,
## and each case below reads one of them back:
##
## * The EDGE names the tool (``BuildActionDef.toolIdentityRefs``),
##   which is what the engine's fork-time resolver walks to put the
##   tool's own bin directory on that action's PATH. Without it the
##   action inherits whatever PATH the build had.
## * The PACKAGE gains the tool as a native build dependency
##   (``registerPackageNativeTool``), which is what
##   ``PackageDef.allToolUses()`` folds into
##   ``ProjectInterface.toolUses`` and therefore what gets PROVISIONED.
##
## ``repro.nim``'s own ``uses:`` block states the same rule in prose:
## "A ``uses:`` entry is necessary but not sufficient: the edge also has
## to name them."

import std/[os, strutils, unittest]

import repro_project_dsl
import repro_dsl_stdlib/packaging
import repro_dsl_stdlib/packaging/producers/installed_prefix
import ./packaging_test_support

proc toolRefsFor(edgeId: string): seq[string] =
  ## Read the refs back off the REGISTRY entry, not off the local value
  ## the producer returned. ``buildActionRegistry.add`` stores a copy by
  ## value, so a producer that mutated only its local copy would leave
  ## the engine seeing nothing — the exact failure
  ## ``appendRegisteredActionToolIdentityRefs`` exists to prevent, and a
  ## test that read the local copy could not tell the two apart.
  for act in registeredBuildActions():
    if act.id == edgeId: return act.toolIdentityRefs
  @[]

proc nativeToolsOf(packageName: string): seq[string] =
  ## The selectors of ``packageName``'s ``nativeBuildDeps``, read back off
  ## the package REGISTRY -- the list ``PackageDef.allToolUses()`` folds
  ## into ``ProjectInterface.toolUses`` -- so a producer that named its
  ## tools only on its edges leaves this empty.
  for pkg in registeredPackages():
    if pkg.packageName == packageName:
      for use in pkg.nativeBuildDeps:
        result.add(use.packageSelector)

proc nativeBuildDepsBlock(recipe: string): string =
  ## The lines of ``recipe``'s package-level ``nativeBuildDeps:`` section,
  ## up to the next package-level section (two-space indent). Empty when
  ## the recipe has none, so a check against it fails rather than passing
  ## on a literal found elsewhere in the file.
  var inside = false
  for line in recipe.splitLines:
    if line.startsWith("  nativeBuildDeps:"):
      inside = true
    elif inside and line.len > 2 and line.startsWith("  ") and
        line[2] in {'a'..'z', 'A'..'Z'}:
      break
    elif inside:
      result.add(line & "\n")

proc prefixSpec(name: string): InstalledPrefixSpec =
  InstalledPrefixSpec(name: name, triple: "x86_64-unknown-linux-gnu",
    output: "/p/" & name, systemSonames: @GlibcSonames)

suite "packaging: producers declare a real dependency on their tool":

  test "the deb producer's artifact edge names dpkg-deb":
    resetBuildActionRegistry()
    let artifact = debPackage(sampleDistribution(toLinux))
    check artifact.format == "deb"
    check "dpkg-deb" in toolRefsFor(artifact.edge.id)

  test "the tarball producer's artifact edge names tar":
    resetBuildActionRegistry()
    let artifact = tarballPackage(sampleDistribution(toLinux))
    check "tar" in toolRefsFor(artifact.edge.id)

  test "the tarball producer's artifact edge also names gzip":
    # The tool a producer TYPES is not the whole dependency. ``tar -z``
    # forks a separate program called ``gzip``, and an action's PATH
    # holds only the tools its own edge named -- so an edge that names
    # tar alone gets gnutar's bin directory and nothing else, and the
    # action dies with ``gzip: command not found`` / ``Child returned
    # status 127``. That is how the first real Linux build of the
    # fixture failed, after every unit case here passed.
    #
    # It must be on the TAR edge. gzip is exec'd by tar, so a separate
    # edge naming it would put it on the PATH of an action that never
    # runs it.
    resetBuildActionRegistry()
    let artifact = tarballPackage(sampleDistribution(toLinux))
    check GzipSelector in toolRefsFor(artifact.edge.id)
    check GzipSelector in artifact.toolSelectors

  test "no other producer drags gzip in":
    # Over-declaring costs a project a fetch of a tool it never runs.
    # dpkg-deb compresses the payload itself (``-Z gzip`` is dpkg's own
    # flag, not a fork of /usr/bin/gzip), and the MSI path is Windows.
    resetBuildActionRegistry()
    let deb = debPackage(sampleDistribution(toLinux))
    check GzipSelector notin deb.toolSelectors
    resetBuildActionRegistry()
    let msi = msiPackage(sampleDistribution(toWindows))
    check GzipSelector notin msi.toolSelectors

  test "the MSI producer names both WiX tools, on their own edges":
    # candle and light are separate programs from one distribution, and
    # each runs in its own action. Naming both on the light edge would
    # put candle on the wrong action's PATH and leave the compile step
    # with none.
    resetBuildActionRegistry()
    let artifact = msiPackage(sampleDistribution(toWindows))
    check "wix-light" in toolRefsFor(artifact.edge.id)
    var candleRefs: seq[string] = @[]
    for act in edgesInvoking("wix-candle"):
      candleRefs.add(toolRefsFor(act.id))
    check "wix-candle" in candleRefs
    check "wix-light" notin candleRefs

  test "the §5 staging edges name their own tools too":
    # The patchelf and install edges are emitted by the SHARED staging
    # step, not by any producer, so the tool declaration has to happen
    # there — otherwise every producer would have to remember to declare
    # tools it never mentions, which is precisely the per-producer
    # hand-writing §5 forbids.
    resetBuildActionRegistry()
    discard debPackage(sampleDistribution(toLinux))
    for act in edgesInvoking("patchelf"):
      check "patchelf" in toolRefsFor(act.id)
    for act in edgesInvoking("install-file"):
      check "install-file" in toolRefsFor(act.id)

  test "a producer reports the tools it made the project depend on":
    # The returned list is the claim in a form a caller can read back,
    # rather than a side effect the recipe has to take on trust.
    resetBuildActionRegistry()
    let deb = debPackage(sampleDistribution(toLinux))
    check "dpkg-deb" in deb.toolSelectors
    check "patchelf" in deb.toolSelectors
    resetBuildActionRegistry()
    let msi = msiPackage(sampleDistribution(toWindows))
    check "wix-candle" in msi.toolSelectors
    check "wix-light" in msi.toolSelectors
    # The Windows staging path has no POSIX-mode tool, so it must not
    # claim one — a producer that over-declares makes a project fetch a
    # tool it never runs.
    check "patchelf" notin msi.toolSelectors
    check "install-file" notin msi.toolSelectors

  test "the fixture's uses: block matches the producers' own selectors":
    # The package-level half of the dependency has to be a literal in
    # the recipe (reprobuild collects a package's tool dependencies at
    # macro-expansion time, before any ``build:`` body runs). That
    # leaves one way for the two halves to drift: the recipe author
    # writing a name the producer does not actually use. Pinning the
    # fixture's literals against the producers' exported selector
    # constants closes it.
    let fixture = repoRootFromTest() &
      "/tests/fixtures/packaging/two-binary-dist/repro.nim"
    let text = readFile(fixture)
    for selector in [DpkgDebSelector, RpmbuildSelector, TarSelector,
                     GzipSelector, CandleSelector, LightSelector,
                     PatchelfSelector, InstallSelector, ShSelector,
                     ReadelfSelector]:
      check text.contains("\"" & selector & "\"")
    for selector in RpmScriptletSelectors:
      check text.contains("\"" & selector & "\"")

  test "the rpm producer declares its own tool and the staging set":
    resetBuildActionRegistry()
    let rpm = rpmPackage(sampleDistribution(toLinux))
    check RpmbuildSelector in rpm.toolSelectors
    check RpmbuildSelector in toolRefsFor(rpm.edge.id)
    # The tools rpmbuild EXECS, on the SAME edge -- an action's PATH
    # holds only what its own edge named, so a separate edge would put
    # them on the PATH of an action that never runs them.
    for selector in RpmScriptletSelectors:
      check selector in rpm.toolSelectors
      check selector in toolRefsFor(rpm.edge.id)
    # ...and not the OTHER Linux format's, which would make a project
    # that asked for an rpm fetch dpkg.
    check DpkgDebSelector notin rpm.toolSelectors
    check TarSelector notin rpm.toolSelectors

  test "readelf rides on the closure edge, not on an edge of its own":
    # The floor covers the VENDORED set, and the vendored set does not
    # exist until the walk has put it there. Same shape as gzip on the
    # tar edge: a tool named on the wrong edge is on the PATH of an
    # action that never runs it, and absent from the one that does.
    resetBuildActionRegistry()
    discard debPackage(sampleDistribution(toLinux))
    var closureId = ""
    for act in registeredBuildActions():
      if act.id.endsWith("runtime-closure"): closureId = act.id
    check closureId.len > 0
    check ReadelfSelector in toolRefsFor(closureId)
    for act in registeredBuildActions():
      if act.id != closureId:
        check ReadelfSelector notin toolRefsFor(act.id)

  test "no producer edge is marked uncacheable":
    # §6: "each producer is an ordinary reprobuild build edge
    # (content-addressed, cache-able, reproducible)". An edge opted out
    # of caching would still produce a correct package and would quietly
    # cost a full re-run of the packaging pipeline on every build.
    resetBuildActionRegistry()
    let deb = debPackage(sampleDistribution(toLinux))
    check deb.edge.cacheable
    for act in registeredBuildActions():
      check act.cacheable

  test "the AppImage producer names appimagetool AND the tools it execs":
    # Two invisible dependencies on one edge, both of the ``gzip``
    # class. appimagetool execs ``file`` by name and refuses to run
    # without it ("file command is missing but required"), and it reads
    # the PINNED runtime the staging edge copied out of its own
    # provisioned prefix.
    resetBuildActionRegistry()
    let img = appImagePackage(sampleDistribution(toLinux))
    check img.format == "AppImage"
    check AppImageToolSelector in toolRefsFor(img.edge.id)
    check AppImageFileSelector in toolRefsFor(img.edge.id)
    # The runtime rides on the STAGING edge, not on the image edge: it
    # is that edge's ``command -v`` that has to find it. A tool named on
    # the wrong edge is on the PATH of an action that never runs it.
    var runtimeEdgeId = ""
    for act in registeredBuildActions():
      if act.id.endsWith("stage-runtime"): runtimeEdgeId = act.id
    check runtimeEdgeId.len > 0
    check AppImageRuntimeSelector in toolRefsFor(runtimeEdgeId)
    check AppImageRuntimeSelector notin toolRefsFor(img.edge.id)

  test "no other producer drags appimagetool or the runtime in":
    # Over-declaring costs a project a 15 MB fetch of a tool it never
    # runs, and a second one of a runtime nothing reads.
    resetBuildActionRegistry()
    let deb = debPackage(sampleDistribution(toLinux))
    check AppImageToolSelector notin deb.toolSelectors
    check AppImageRuntimeSelector notin deb.toolSelectors
    resetBuildActionRegistry()
    let tarball = tarballPackage(sampleDistribution(toLinux))
    check AppImageToolSelector notin tarball.toolSelectors

  test "the Arch producer names bsdtar on the MTREE edge and nowhere else":
    # M1's N15. ``bsdtar`` is a SECOND archiver and it belongs to one
    # step: the mtree. Naming it on the ``tar`` edge would put it on the
    # PATH of the action that writes the package and leave the action
    # that writes the record without it.
    resetBuildActionRegistry()
    let arch = archPackage(sampleDistribution(toLinux))
    var mtreeEdgeId = ""
    for act in registeredBuildActions():
      if act.id.endsWith("mtree"): mtreeEdgeId = act.id
    check mtreeEdgeId.len > 0
    check ArchBsdtarSelector in toolRefsFor(mtreeEdgeId)
    check ArchGrepSelector in toolRefsFor(mtreeEdgeId)
    check ArchBsdtarSelector notin toolRefsFor(arch.edge.id)
    # ...and the deb/rpm/tarball producers acquire neither.
    resetBuildActionRegistry()
    check ArchBsdtarSelector notin
      debPackage(sampleDistribution(toLinux)).toolSelectors

  test "the dogfood fixture's uses: block matches the producers' selectors":
    # The same pinning the two-binary fixture gets, for the recipe that
    # produces every package in this milestone. It is the one that grew
    # two formats' worth of tools this session, and a ``uses:`` entry
    # missing here is not a warning -- it is an unresolvable tool on the
    # action's PATH at build time.
    let fixture = repoRootFromTest() &
      "/tests/fixtures/packaging/reprobuild-dist/repro.nim"
    let text = readFile(fixture)
    for selector in [DpkgDebSelector, RpmbuildSelector, TarSelector,
                     GzipSelector, PatchelfSelector, InstallSelector,
                     ShSelector, ReadelfSelector,
                     ArchBsdtarSelector, ArchGrepSelector,
                     ArchFindSelector,
                     AppImageToolSelector, AppImageRuntimeSelector,
                     AppImageFileSelector]:
      doAssert text.contains("\"" & selector & "\""),
        "the dogfood fixture's uses: block does not name '" & selector &
        "', which a producer it calls declares on an edge"

  test "the installed prefix's edges run exactly the tools its lists name":
    # The exported lists are what a recipe transcribes into its
    # ``nativeBuildDeps:``; a tool an edge names that no list carries is one
    # the recipe author has to rediscover by a failed build.
    resetBuildActionRegistry()
    let prefix = installedPrefix(prefixSpec("lists"), "/p")
    let archive = installedPrefixArchive(prefix, "/p/a.tar.gz", "lists-1",
      "/p")
    check toolRefsFor(prefix.assemble.id) ==
      @InstalledPrefixAssemblyTools & LlvmObjcopyTool
    check toolRefsFor(prefix.gate.id) == @InstalledPrefixGateTools
    check toolRefsFor(archive.id) == @InstalledPrefixArchiveTools
    for tool in toolRefsFor(prefix.assemble.id) & toolRefsFor(prefix.gate.id):
      check tool in InstalledPrefixTools or tool == LlvmObjcopyTool
    for tool in InstalledPrefixTools:
      check tool in toolRefsFor(prefix.assemble.id) or
        tool in toolRefsFor(prefix.gate.id)

  test "the installed prefix declares every tool it runs on the package":
    # §6 rule 2's package-level half, which the format producers make
    # through ``declareProducerTool`` and the installed prefix did not: its
    # edges named some twenty tools and the calling package's
    # ``nativeBuildDeps`` gained none of them.
    resetBuildActionRegistry()
    resetPackageRegistry()
    registerPackageDef(PackageDef(packageName: "prefixpkg",
      sourceFile: "prefixpkg/repro.nim", sourceLine: 1))
    var spec = prefixSpec("pkg")
    spec.extraTools = @["git"]
    spec.gateTools = @["bash"]
    let site = packagingSite("prefixpkg")
    let prefix = installedPrefix(spec, "/p", site)
    let archive = installedPrefixArchive(prefix, "/p/a.tar.gz", "pkg-1", "/p",
      site = site)
    let native = nativeToolsOf("prefixpkg")
    for tool in @InstalledPrefixTools & @InstalledPrefixArchiveTools &
        @[LlvmObjcopyTool, "git", "bash"]:
      check tool in native
    # ...and each edge still names its own tools, and only those.
    check "tar" in toolRefsFor(archive.id)
    check "tar" notin toolRefsFor(prefix.assemble.id)
    check "git" notin toolRefsFor(prefix.gate.id)
    check "bash" notin toolRefsFor(prefix.assemble.id)

  test "the installed prefix without a site declares no package's tools":
    # A unit test or a helper script calls it outside a ``package``: the
    # edges name their tools, and nothing is attached to any package.
    resetBuildActionRegistry()
    resetPackageRegistry()
    registerPackageDef(PackageDef(packageName: "bystander",
      sourceFile: "bystander/repro.nim", sourceLine: 1))
    let prefix = installedPrefix(prefixSpec("nosite"), "/p")
    discard installedPrefixArchive(prefix, "/p/a.tar.gz", "nosite-1", "/p")
    check nativeToolsOf("bystander").len == 0
    check "patchelf" in toolRefsFor(prefix.assemble.id)

  test "recipes that call installedPrefix list its tools":
    # The registration above happens inside ``build:``, after the tool set
    # is read, so a recipe still writes the literals: pin the two recipes
    # that call it against the exported lists.
    # Only the ``nativeBuildDeps:`` block is searched: ``"sh"``, ``"mkdir"``
    # and others also occur as argv literals elsewhere in repro.nim, and
    # those would satisfy a whole-file search with the declaration gone.
    let root = repoRootFromTest()
    let fixture = nativeBuildDepsBlock(readFile(root &
      "/tests/fixtures/cs_m8d_generated_packages/repro.nim"))
    for tool in @InstalledPrefixTools & LlvmObjcopyTool:
      doAssert fixture.contains("\"" & tool & "\""),
        "the cs_m8d fixture's nativeBuildDeps do not name '" & tool &
        "', which installedPrefix runs"
    # reprobuild's own `.#prefix` and `.#prefix-archive`.
    let recipe = nativeBuildDepsBlock(readFile(root & "/repro.nim"))
    for tool in @InstalledPrefixTools & @InstalledPrefixArchiveTools &
        LlvmObjcopyTool:
      doAssert recipe.contains("\"" & tool & "\""),
        "reprobuild's repro.nim does not name '" & tool &
        "', which its installed prefix runs"
