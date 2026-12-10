## DSL-port M9.R.2b — multi-artifact package result records.
##
## ``meson_package(...)`` / ``cmake_package(...)`` /
## ``autotools_package(...)`` run a configure + build + install
## pipeline once and return a multi-artifact result whose
## ``.executable(name)`` / ``.library(name)`` / ``.files(name)`` methods
## slice install components into individual artifact bindings — one
## tool invocation maps to many artifact bindings without re-running
## the upstream build.
##
## v1 component layout: the slicing methods consult a hard-coded
## standard-layout table (``"runtime" -> "usr/bin"``, ``"library" ->
## "usr/lib"``, etc.) populated by each constructor at result
## construction time. Recipes that need a non-standard layout pass a
## populated ``components`` table to the result's ``newXResult``
## convenience constructor (the constructors expose this via their
## ``components`` argument; v1's three production constructors use the
## standard layout).
##
## The slicing methods do NOT re-run the build. They synthesise a thin
## ``Library`` / ``Executable`` / ``BuildActionDef`` value pointing at
## the package's ``installEdge`` plus the matched component's relative
## path.
##
## See [[file:Reprobuild-Standard-Library.md][Reprobuild-Standard-Library]]
## §"Multi-artifact result types" for the cross-tool contract.

import std/[options, os, strutils, tables]

import repro_project_dsl
import repro_project_dsl/source_cache_identity
import repro_project_dsl/install_mirror_runtime
export install_mirror_runtime
import ./library
import ./executable
import ./install_mirror_resolver
export install_mirror_resolver

# DSL-port M9.R.2c — re-export the typed ``Library`` / ``Executable``
# records so the 79 from-source recipes that import
# ``repro_dsl_stdlib/types/package_result`` (for the
# ``MesonPackageResult`` / ``CmakePackageResult`` /
# ``AutotoolsPackageResult`` slicing surface) automatically pull the
# typed-value layer into scope. The package macro's M9.R.2c artifact
# slot injection (``var <n>: Library`` / ``var <n>: Executable``)
# references the types by bare ident; this re-export lets it resolve
# in every recipe without a second import line. The 5 outlier recipes
# without this import path get an explicit
# ``import repro_dsl_stdlib/types`` instead.
export library
export executable

type
  PackageResultBase = object of RootObj
    ## Shared fields across ``MesonPackageResult`` /
    ## ``CmakePackageResult`` / ``AutotoolsPackageResult``. v1 uses
    ## composition (rather than inheritance) for the three concrete
    ## result types so they can grow tool-specific fields
    ## independently; the base record documents the shared shape.

  MesonPackageResult* = object
    ## Returned by ``meson_package(...)``. Each of the three edges
    ## stamps one configure/build/install role; the slicing methods
    ## consult ``components`` to map a component name onto an
    ## install-tree relative path.
    buildEdge*: BuildActionDef
      ## The ``meson setup`` edge.
    compileEdge*: BuildActionDef
      ## The ``meson compile`` edge.
    installEdge*: BuildActionDef
      ## The ``meson install`` edge. ``.executable(name)`` and
      ## ``.library(name)`` return values whose ``install`` field
      ## points here.
    destdir*: string
      ## DESTDIR-style staging path (e.g. ``"out"``). Consumers
      ## prepend this to a component's relative path to land at the
      ## absolute file location.
    components*: Table[string, string]
      ## Component name → relative path within ``destdir``. v1 uses
      ## the standard meson install layout (``"runtime"``,
      ## ``"library"``, ``"share"``, ``"man"``, ``"include"``,
      ## ``"pkgconfig"``). Recipes that need a custom layout populate
      ## this directly.

  CmakePackageResult* = object
    ## Returned by ``cmake_package(...)``. Mirrors
    ## ``MesonPackageResult`` field-for-field; the difference is the
    ## installation driver (``cmake --install`` vs ``meson install``).
    buildEdge*: BuildActionDef
    compileEdge*: BuildActionDef
    installEdge*: BuildActionDef
    destdir*: string
    components*: Table[string, string]

  CargoPackageResult* = object
    ## Returned by ``cargo_package(...)``. Same three roles as its
    ## siblings, with one difference worth naming: ``buildEdge`` is the
    ## VENDOR step rather than a configure step.
    ##
    ## Cargo has no configure phase — but a from-source cargo recipe does
    ## have a preparation phase that must complete before a compile can
    ## start offline, and that is the one that materialises the locked
    ## dependency closure. Putting it in the ``buildEdge`` slot is what
    ## makes the ordering explicit to every consumer that walks these
    ## three edges, instead of leaving the compile to depend on a stamp
    ## nothing in the result mentions.
    buildEdge*: BuildActionDef
      ## The vendored-closure step: crates on disk plus the
      ## ``.cargo/config.toml`` that points cargo at them.
    compileEdge*: BuildActionDef
      ## ``cargo build --locked --offline``.
    installEdge*: BuildActionDef
      ## ``cargo install --root <destdir>/usr``, which lands binaries at
      ## the ``usr/bin`` the standard component layout already expects.
    destdir*: string
    components*: Table[string, string]

  NodePackageResult* = object
    ## Returned by `node_package(...)` — the from-source npm/bun build. Two
    ## roles: `compileEdge` is `npm ci --offline` + the project's bundle
    ## script; `installEdge` stages the built bundle under `usr/lib/<name>/`
    ## and writes a node launcher at `usr/bin/<name>`. The fetch and the
    ## offline-mirror vendor are emitted by the `from-source-npm` convention
    ## and depended on by the compile edge, not carried here.
    compileEdge*: BuildActionDef
    installEdge*: BuildActionDef
    destdir*: string
    components*: Table[string, string]

  CabalPackageResult* = object
    ## Returned by ``cabal_package(...)`` -- the from-source Haskell build.
    ## Same three roles as ``CargoPackageResult``, ``buildEdge`` likewise
    ## being the vendor step: the ``file+noindex`` repository of the pinned
    ## Hackage closure, and the private cabal configuration that names it.
    buildEdge*: BuildActionDef
      ## The vendored Hackage repository (``repro_project_dsl/hackage_vendor``).
    compileEdge*: BuildActionDef
      ## ``cabal build <target> --offline`` on a patched copy of the source.
    installEdge*: BuildActionDef
      ## Copies the built executable (``cabal list-bin``) to
      ## ``<destdir>/usr/bin``.
    destdir*: string
    components*: Table[string, string]

  GoPackageResult* = object
    ## Returned by ``go_package(...)``. Same three roles as its siblings,
    ## and the same reading of ``buildEdge`` as ``CargoPackageResult``:
    ## the preparation step a from-source build cannot start offline
    ## without.
    ##
    ## For Go that step is ``go mod download`` into a scratch module cache.
    ## Where the cargo shape pins its closure in a committed manifest this
    ## repository can read, Go's ``go.sum`` carries ``h1:`` dirhashes —
    ## SHA-256 over a sorted file listing, not over the module archive — so
    ## verifying them outside the toolchain would mean reimplementing Go's
    ## ``dirhash``. Letting ``go`` verify against the ``go.sum`` inside the
    ## fetched source is the same guarantee reached through the tool that
    ## defines it, and the asymmetry is recorded rather than papered over.
    buildEdge*: BuildActionDef
      ## ``go mod download`` — the module cache, verified against
      ## ``go.sum``.
    compileEdge*: BuildActionDef
      ## ``go build`` with the proxy off.
    installEdge*: BuildActionDef
      ## The same ``go build``: its ``-o`` writes straight into the staged
      ## tree, so there is no separate install step to model. Both fields
      ## name one action rather than inventing a second that would only
      ## copy a file onto itself.
    destdir*: string
    components*: Table[string, string]

  AutotoolsPackageResult* = object
    ## Returned by ``autotools_package(...)``. ``configureEdge`` is the
    ## ``./configure`` invocation; ``compileEdge`` is ``make``.
    ##
    ## ``installEdge`` is the TERMINAL install-stage edge that downstream
    ## stage-copy / mirror actions depend on for ordering. When the
    ## constructor emits the M9.R.15p.2.4 post-install ``.la``-cleanup
    ## edge (the standard distro practice of stripping libtool archives
    ## from staged installs), ``installEdge`` is that cleanup edge so
    ## stage-copy runs after the ``.la`` files are gone. The underlying
    ## ``make install DESTDIR=...`` action — the one that carries the
    ## M9.R.14c.1 parallel-make ``MAKEFLAGS=-jN`` hint and the
    ## ``DESTDIR`` var — is exposed separately as ``installMakeEdge``.
    ## Recipes that need a separate ``make check`` edge wire it through
    ## the low-level ``make.run`` Layer-3 surface.
    buildEdge*: BuildActionDef
    compileEdge*: BuildActionDef
    installEdge*: BuildActionDef
    installMakeEdge*: BuildActionDef
      ## The raw ``make install DESTDIR=...`` action. Distinct from
      ## ``installEdge`` whenever a post-install cleanup edge is the
      ## terminal node; identical to ``installEdge`` otherwise. Carries
      ## the ``MAKEFLAGS=-jN`` parallel-make hint + the ``DESTDIR`` var.
    destdir*: string
      ## DESTDIR-style staging path. Relative to ``buildDir`` for
      ## autotools recipes (``make install DESTDIR=out`` from a
      ## ``cwd = buildDir`` process lands at
      ## ``<recipeRoot>/<buildDir>/out``).
    buildDir*: string
      ## M9.R.14c.5 — the out-of-tree build directory the install
      ## action runs ``make install DESTDIR=...`` from. Stage-copy
      ## emission joins ``buildDir / destdir`` to locate the
      ## DESTDIR staging tree on disk. Empty string means the destdir
      ## value is interpreted relative to the recipe root directly.
    postInstallDependencyPolicy*: BuildActionDependencyPolicy
      ## Dependency evidence for mirror and stage actions, whose cwd is the
      ## recipe root rather than ``buildDir``.
    components*: Table[string, string]

# ---------------------------------------------------------------------------
# Standard component-layout helpers
# ---------------------------------------------------------------------------

proc standardComponents*(): Table[string, string] =
  ## v1 hard-coded layout shared across all three multi-artifact
  ## constructors. Mirrors the FHS-style tree ``meson install
  ## --destdir=<out>`` (and the matching ``cmake --install`` /
  ## ``make install DESTDIR=...``) writes by default.
  result = initTable[string, string]()
  result["runtime"] = "usr/bin"
  result["library"] = "usr/lib"
  result["share"] = "usr/share"
  result["man"] = "usr/share/man"
  result["include"] = "usr/include"
  result["pkgconfig"] = "usr/lib/pkgconfig"

# ---------------------------------------------------------------------------
# Slicing methods — MesonPackageResult
# ---------------------------------------------------------------------------

proc componentPath(components: Table[string, string]; name: string): string =
  ## Resolve a component name → relative path. Falls back to the bare
  ## component name when no explicit entry exists (recipes that want
  ## a custom name like ``"man3"`` get an unmangled path back rather
  ## than an empty string).
  if name in components:
    return components[name]
  name

proc stagedLinkDir*(destRoot, installPrefix, projectRoot: string): string =
  ## The directory a link searches for a library a staged install put at
  ## ``installPrefix`` under ``destRoot``, as seen from the link's working
  ## directory, the recipe root ``projectRoot`` (empty outside a provider).
  ##
  ## In a provider the meson and cmake constructors hand their tools an
  ## absolute destdir under the project root. Edges run at that root, so
  ## such a directory is given relative to it, as ``c_library`` gives its
  ## ``lib``: the link's argv, and with it the link's identity, then names
  ## no path of the host the recipe was evaluated on. A directory outside
  ## the root stays absolute.
  result = destRoot / installPrefix
  if projectRoot.len > 0 and result.isAbsolute:
    let rel = relativePath(result, projectRoot)
    if rel.len > 0 and rel != "." and not rel.startsWith(".."):
      result = rel

proc stagedLibrary(installEdge: BuildActionDef; destRoot: string;
                   components: Table[string, string]): Library =
  ## The ``Library`` a staged-install slice returns: produced by
  ## ``installEdge``, installed under the ``"library"`` component
  ## (``installPrefix``, relative to the destdir), and linked from that
  ## component under ``destRoot``, the directory the install edge stages
  ## into (``stagedLinkDir``).
  ##
  ## ``linkDir`` is what a per-compiler link passes as ``-L`` for a dep;
  ## ``installPrefix`` alone is relative to a destdir and names no
  ## directory the link can search, so without ``linkDir`` the link's
  ## ``-l`` would find nothing, or an unrelated library of the same name
  ## on the host's default search path.
  let installPrefix = componentPath(components, "library")
  result = newLibrary(install = installEdge, installPrefix = installPrefix)
  result.linkDir = stagedLinkDir(destRoot, installPrefix,
                                 activeProviderProjectRoot())

proc autotoolsDestRoot(r: AutotoolsPackageResult): string =
  ## ``make install DESTDIR=<destdir>`` runs from ``buildDir``, so the
  ## staged tree is ``<buildDir>/<destdir>`` from the recipe root (the
  ## same root the stage-copy and install-mirror actions read).
  if r.buildDir.len > 0: r.buildDir / r.destdir
  else: r.destdir

# Forward declarations — ``emitAutotoolsStageCopy`` /
# ``emitInstallTreeMirror`` are defined below in the stage-copy helpers
# section but are referenced by the meson slicing methods above.
# Forward-declaring (rather than reordering) keeps the related stage-
# copy logic in one block at the bottom of the module where the
# autotools slicing methods consume it too.
proc emitAutotoolsStageCopy(installEdge: BuildActionDef;
                            buildDir, destdir, packageName, kind, name: string;
                            dependencyPolicy = automaticMonitorPolicy();
                            sourceName = "")
proc emitInstallTreeMirror*(installEdge: BuildActionDef;
                            buildDir, destdir, packageName,
                            conventionTag: string;
                            dependencyPolicy = automaticMonitorPolicy())
proc emitStageCopyAlias(installEdge: BuildActionDef;
                        buildDir, destdir, packageName, aliasName,
                        sourceName: string;
                        dependencyPolicy = automaticMonitorPolicy())

proc executable*(r: MesonPackageResult; name: string): Executable =
  ## Slice the meson install edge into an executable artifact. The
  ## ``installPrefix`` is the resolved component path (typically
  ## ``"usr/bin"``); recipe authors join it with the package's
  ## destdir to get the on-disk binary location.
  ##
  ## M9.R.14d.7 — emit a stage-copy action that bridges the meson
  ## install tree (`<destdir>/usr/bin/<name>`) onto the canonical
  ## from-source resolver path (`.repro/output/<name>/<name>`).
  ## ``r.destdir`` is the absolute path the meson_package constructor
  ## resolved at provider-compile time (see M9.R.14d.7); we pass it
  ## with an EMPTY ``buildDir`` so ``emitAutotoolsStageCopy`` treats
  ## it as the install-root verbatim rather than prepending another
  ## relative segment.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  # M9.R.14e.2 — also emit the package's install-tree mirror so the
  # M9.R.14e.1 resolver's search-path probe finds the staged
  # ``.pc`` / ``include`` / ``lib`` tree at a layout-stable location.
  # Idempotent (one mirror per package) — see ``emitInstallTreeMirror``.
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "meson")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc library*(r: MesonPackageResult; name: string): Library =
  ## Slice the meson install edge into a library artifact.
  ##
  ## M9.R.14d.7 — emit a stage-copy action mirroring the executable
  ## slicing's pattern. Library-kind probing handles the wayland
  ## naming convention where the recipe declares ``library libwayland
  ## Client`` but meson installs ``libwayland-client.so`` — the probe
  ## walks the autotools naming taxonomy and matches the file the
  ## meson build actually emitted.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "library", name)
  # M9.R.14e.2 — install-tree mirror (see executable() above).
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "meson")
  stagedLibrary(r.installEdge, r.destdir, r.components)

proc executableAlias*(r: MesonPackageResult; aliasName, sourceName: string):
    Executable =
  ## M9.R.15g.1 — emit a stage-copy that copies the installed binary
  ## ``<destdir>/usr/bin/<sourceName>`` onto the canonical from-source
  ## resolver path ``.repro/output/<aliasName>/<aliasName>`` so a dep
  ## selector that doesn't match any of the package's own binary names
  ## resolves to one of them by alias.
  ##
  ## Motivating case: ``gobject-introspection`` (the upstream package +
  ## the dep selector consumers write) installs binaries ``g-ir-scanner``,
  ## ``g-ir-compiler``, ``g-ir-generate``, ... — none of which canonicalise
  ## to the package name. The M9.R.14d resolver's canonical-prefix tier
  ## therefore can't pick one. ``executableAlias("gobject-introspection",
  ## sourceName = "g-ir-scanner")`` stages ``g-ir-scanner`` at
  ## ``.repro/output/gobject-introspection/gobject-introspection`` so the
  ## resolver's tier-0 exact match fires.
  ##
  ## Same DESTDIR / destdir handling as ``executable()``. The
  ## ``Executable`` record returned points at the alias's stage-copy
  ## output so callers consuming the slice see the same shape as a
  ## regular ``pkg.executable(name)`` call.
  emitStageCopyAlias(r.installEdge, "", r.destdir,
    currentOwningPackage(), aliasName, sourceName)
  # The install-tree mirror is already emitted by the recipe's other
  # executable / library slices; no need to repeat it here. Aliases
  # never participate in the mirror because they're synthetic
  # rename-only artefacts.
  newExecutable(
    install = r.installEdge,
    executableName = aliasName,
    installPrefix = componentPath(r.components, "runtime"))

proc files*(r: MesonPackageResult; name: string): BuildActionDef =
  ## Return the install edge for ``name``-shaped files (man pages,
  ## docs, share data). The caller resolves the file paths via
  ## ``destdir`` + ``components[name]`` at consumption time.
  discard componentPath(r.components, name) # placeholder until typed PathRef
  r.installEdge

proc installTreeMirror*(r: MesonPackageResult) =
  ## DSL-port M9.R.29.13 — emit ``emitInstallTreeMirror`` for a recipe
  ## that produces NEITHER an executable NOR a library (data-only or
  ## pure-header packages). See the AutotoolsPackageResult variant for
  ## the rationale.
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "meson")

# ---------------------------------------------------------------------------
# Slicing methods — CmakePackageResult
# ---------------------------------------------------------------------------

proc executable*(r: CmakePackageResult; name: string): Executable =
  ## M9.R.14h.8 — emit per-artifact stage-copy + the package's
  ## install-tree mirror so the from-source resolver finds the staged
  ## install layout at the canonical
  ## ``<recipeRoot>/.repro/output/<name>`` and
  ## ``<recipeRoot>/.repro/output/install/usr`` paths.  Matches the
  ## meson_package + autotools_package slicing methods; without this
  ## a cmake-built sibling recipe (json-c, ...) could compile + install
  ## successfully yet leave its install tree invisible to consumers.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cmake")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc library*(r: CmakePackageResult; name: string): Library =
  ## M9.R.14h.8 — see ``executable`` above.  json-c is the motivating
  ## case: ``libjson-c.so`` was installed under
  ## ``build/out/usr/lib64/`` by the cmake_package install action but
  ## never staged into ``.repro/output/libJsonC/`` or mirrored into
  ## ``.repro/output/install/usr/`` because the slicing methods
  ## returned a bare ``Library`` value without emitting either glue
  ## action.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "library", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cmake")
  stagedLibrary(r.installEdge, r.destdir, r.components)

proc files*(r: CmakePackageResult; name: string): BuildActionDef =
  discard componentPath(r.components, name)
  r.installEdge

proc installTreeMirror*(r: CmakePackageResult) =
  ## Emit the complete install tree for CMake packages that produce no
  ## executable or library slice, such as module and header collections.
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cmake")

# ---------------------------------------------------------------------------
# Slicing methods — CargoPackageResult
# ---------------------------------------------------------------------------

proc executable*(r: CargoPackageResult; name: string): Executable =
  ## Stage the named binary and mirror the install tree, exactly as the
  ## cmake and meson slices do.
  ##
  ## The from-source resolver looks for a recipe's artefacts under
  ## ``<recipeRoot>/.repro/output/<name>/``; a slice that returned a bare
  ## ``Executable`` without emitting the glue would compile and install
  ## successfully and still leave the binary invisible to every consumer.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cargo")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc executable*(r: NodePackageResult; name: string): Executable =
  ## Stage the installed node launcher and mirror the install tree, exactly
  ## as the cargo slice does. The from-source resolver looks under
  ## `<recipeRoot>/.repro/output/<name>/`, so a bare `Executable` without the
  ## glue would install fine and still be invisible to consumers.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "npm")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc executable*(r: CabalPackageResult; name: string): Executable =
  ## Stage the installed executable and mirror the install tree, as the
  ## cargo slice does, so the from-source resolver finds it under
  ## ``<recipeRoot>/.repro/output/<name>/``.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cabal")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc library*(r: CargoPackageResult; name: string): Library =
  ## For a crate that ships a cdylib or staticlib.
  ##
  ## ``cargo install`` does not place libraries, so a recipe reaching for
  ## this is one whose ``build:`` block stages them itself; the slice still
  ## emits the same glue so the resolver can find what was staged.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "library", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cargo")
  newLibrary(
    install = r.installEdge,
    installPrefix = componentPath(r.components, "library"))

proc files*(r: CargoPackageResult; name: string): BuildActionDef =
  discard componentPath(r.components, name)
  r.installEdge

proc installTreeMirror*(r: CargoPackageResult) =
  ## For a cargo package with no executable or library slice — a crate
  ## installed for its data or its completions alone.
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "cargo")

# ---------------------------------------------------------------------------
# Slicing methods — GoPackageResult
# ---------------------------------------------------------------------------

proc executable*(r: GoPackageResult; name: string): Executable =
  ## Stage the named binary and mirror the install tree, as every other
  ## multi-artifact result does.
  emitAutotoolsStageCopy(r.installEdge, "", r.destdir,
    currentOwningPackage(), "executable", name)
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "go")
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc files*(r: GoPackageResult; name: string): BuildActionDef =
  discard componentPath(r.components, name)
  r.installEdge

proc installTreeMirror*(r: GoPackageResult) =
  emitInstallTreeMirror(r.installEdge, "", r.destdir,
    currentOwningPackage(), "go")

# ---------------------------------------------------------------------------
# Stage-copy emission (M9.R.14c.5)
# ---------------------------------------------------------------------------
#
# The from-source-* tool resolver looks for the recipe's artefacts at
# the canonical ``<recipeRoot>/.repro/output/<name>/<name>`` path
# (per ``fromSourceArtifactCandidate`` in repro_tool_profiles). The
# autotools_package install action writes to a DESTDIR-style tree
# under ``destdir/usr/bin/<name>`` / ``destdir/usr/lib/<lib>.so``,
# so we need a stage-copy action that bridges the two layouts.
#
# The from-source-custom convention already ships an equivalent
# ``emitStageCopyAction`` helper for shell-action recipes (per the
# DslShellAction surface). v1 of the slicing-method stage emission
# duplicates that pattern inline so the autotools_package /
# meson_package / cmake_package slicing surface gains the same
# install-glue without a cross-module refactor.

import std/sets

var stageCopyEmitted {.threadvar.}: HashSet[string]
  ## Per-artifact stage-copy emission guard (executable/library kind).
var installMirrorEmitted {.threadvar.}: HashSet[string]
  ## M9.R.14e.2 — per-package install-tree-mirror emission guard. A
  ## recipe may call ``pkg.executable(...)`` AND ``pkg.library(...)``
  ## multiple times; we want the install-tree mirror emitted exactly
  ## once per package so the action registry doesn't collide.

proc installMirrorPublishVersion(packageName: string): string =
  result = latestRegisteredPackageVersion(packageName)

proc stageCopyEmittedKey(packageName, kind, name: string): string =
  packageName & "." & kind & "." & name

proc sanitizeStageCopyName(value: string): string =
  for ch in value:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = "x"

proc m9r14fCollectDepMirrorLibDirs*(projectRoot, packageName: string): seq[string] =
  ## Preserve declaration order across native, build and runtime dependencies.
  installMirrorDepLibDirs(projectRoot,
    registeredNativeBuildDeps(packageName) & registeredBuildDeps(packageName) &
    registeredRuntimeDeps(packageName))

proc m9r30CollectDepPropagatedManifestPaths*(projectRoot, packageName: string):
    seq[string] =
  ## Each direct dependency's manifest carries its transitive runtime closure.
  installMirrorDepManifestPaths(projectRoot,
    registeredNativeBuildDeps(packageName) & registeredBuildDeps(packageName) &
    registeredRuntimeDeps(packageName))

proc m9r30ReadPropagatedLibDirs*(manifestPaths: openArray[string]):
    seq[string] =
  ## Read already-materialized propagated-library manifests for use by
  ## configure and link actions. Missing manifests are expected during a
  ## bottom-up bootstrap and contribute no entries. Preserve declaration and
  ## line order while removing blanks and duplicates.
  for manifestPath in manifestPaths:
    if manifestPath.len == 0 or not fileExists(manifestPath):
      continue
    for raw in readFile(manifestPath).splitLines():
      let libDir = raw.strip()
      if libDir.len > 0 and libDir notin result:
        result.add(libDir)

# ---------------------------------------------------------------------------
# M9.R.15i.1 — Qt6 component CMake-config dir threading.
# ---------------------------------------------------------------------------

proc m9r15iScanQt6CmakeDirs*(qt6DepRecipeDir: string;
                              dst: var seq[(string, string)]) =
  ## DSL-port M9.R.15i.1 — scan a qt6-* dep's install-mirror cmake/
  ## tree for ``Qt6*Config.cmake`` files and emit ``(Component, dir)``
  ## pairs. ``dir`` is the absolute path to the directory holding the
  ## config file (what CMake expects as ``<Component>_DIR``).
  ##
  ## Exported for unit-test introspection.
  let cmakeRoot = qt6DepRecipeDir / installMirrorSubpath() /
    "usr" / "lib" / "cmake"
  if not dirExists(cmakeRoot):
    return
  # Sort kinds + names so the output is deterministic across host file-
  # system enumeration order.
  var entries: seq[string] = @[]
  for kindPc, walked in walkDir(cmakeRoot):
    if kindPc != pcDir and kindPc != pcLinkToDir:
      continue
    var subdir = walked
    when defined(windows):
      if subdir.startsWith("\\\\?\\"):
        subdir = subdir[4 .. ^1]
    entries.add(subdir)
  # std/algorithm sort would pull a transitive import; the entries
  # collected from a single walkDir round are already deterministic
  # for a fixed filesystem state, but the M9.R.15i.1 unit test pins
  # a sorted contract so a future filesystem-order shift cannot
  # silently flip the emitted ``-D`` order. Manual insertion-sort
  # keeps the import surface narrow.
  for i in 1 ..< entries.len:
    let cur = entries[i]
    var j = i
    while j > 0 and entries[j - 1] > cur:
      entries[j] = entries[j - 1]
      dec j
    entries[j] = cur
  for subdir in entries:
    let component = lastPathPart(subdir)
    if not component.startsWith("Qt6"):
      continue
    let configFile = subdir / (component & "Config.cmake")
    if not fileExists(configFile):
      continue
    dst.add((component, subdir.replace("\\", "/")))

proc m9r15iCollectQt6ComponentDirs*(projectRoot, packageName: string):
    seq[(string, string)] =
  ## DSL-port M9.R.15i.1 — enumerate every ``Qt6*Config.cmake`` found
  ## in the install-mirror cmake/ trees of every declared ``qt6-*``
  ## dep of ``packageName``. Returns ``(Component, dir)`` pairs; the
  ## emitter wraps each as ``-DComponent_DIR=dir``.
  ##
  ## Qt6's CMake-config-package structure expects every dependent
  ## ``find_package(Qt6 ... LinguistTools REQUIRED)`` to resolve all
  ## requested components from a SINGLE install prefix. Because we
  ## build qt6-base + qt6-tools + future qt6-* as siblings each with
  ## its own ``.repro/output/install/`` prefix, KF6 / Plasma recipes'
  ## probes fail until each component's ``Qt6<X>_DIR`` is pre-pointed
  ## at the right sibling.
  ##
  ## Order: deterministic across runs. Each qt6-* dep is walked in
  ## (nativeBuildDeps, then buildDeps) declaration order; within a
  ## dep, component names are sorted.
  let recipeRoot = parentDir(projectRoot)
  if recipeRoot.len == 0:
    return
  proc visitDep(raw: string; sink: var seq[(string, string)]) =
    ## M9.R.76.2 — the ``depRecipeDir`` we hand to
    ## ``m9r15iScanQt6CmakeDirs`` is derived from
    ## ``packageInstallMirrorRoot`` so the cmake scan follows the
    ## mirror mode per spec R10. In legacy mode this is byte-identical
    ## to the previous inline join.
    let dep = m9r14fStripDepConstraint(raw)
    if not dep.startsWith("qt6-"):
      return
    let mirrorRoot = packageInstallMirrorRoot(recipeRoot, dep)
    if mirrorRoot.len == 0:
      return
    # ``m9r15iScanQt6CmakeDirs`` still expects the recipe-dir side of
    # the join (it appends ``.repro/output/install/usr/lib/cmake``);
    # in legacy mode the mirror root strips exactly that suffix off
    # the emitted recipe-dir shape.
    let depRecipeDir =
      if mirrorRoot.endsWith("/" & installMirrorSubpath()):
        mirrorRoot[0 ..< mirrorRoot.len - ("/" & installMirrorSubpath()).len]
      else:
        # Non-legacy mode: the mirror root is content-hashed and does
        # not carry the legacy suffix. Scan the cmake root directly by
        # feeding a synthetic "recipe dir" whose ``+ /.repro/output/install``
        # composes to the mirror root.
        mirrorRoot & "/__pseudo_recipe_dir"
    if mirrorRoot.endsWith("/" & installMirrorSubpath()):
      m9r15iScanQt6CmakeDirs(depRecipeDir, sink)
    else:
      # For non-legacy layouts, scan the mirror root's cmake tree
      # directly via a helper composed inline (avoids threading a new
      # exported symbol through the unit-test surface).
      let cmakeRoot = packageInstallMirrorCmakeRoot(recipeRoot, dep)
      if cmakeRoot.len == 0 or not dirExists(cmakeRoot):
        return
      var entries: seq[string] = @[]
      for kindPc, walked in walkDir(cmakeRoot):
        if kindPc != pcDir and kindPc != pcLinkToDir:
          continue
        var subdir = walked
        when defined(windows):
          if subdir.startsWith("\\\\?\\"):
            subdir = subdir[4 .. ^1]
        entries.add(subdir)
      for i in 1 ..< entries.len:
        let cur = entries[i]
        var j = i
        while j > 0 and entries[j - 1] > cur:
          entries[j] = entries[j - 1]
          dec j
        entries[j] = cur
      for subdir in entries:
        let component = lastPathPart(subdir)
        if not component.startsWith("Qt6"):
          continue
        let configFile = subdir / (component & "Config.cmake")
        if not fileExists(configFile):
          continue
        sink.add((component, subdir.replace("\\", "/")))
  for raw in registeredNativeBuildDeps(packageName):
    visitDep(raw, result)
  for raw in registeredBuildDeps(packageName):
    visitDep(raw, result)

# ---------------------------------------------------------------------------
# M9.R.15i.5 — Generic CMake-config dir threading for sibling install
# prefixes (KF6 modules + ECM + any future cmake-config-package dep).
# ---------------------------------------------------------------------------

proc scanCmakeConfigDirsAt(cmakeRoot: string;
                            dst: var seq[(string, string)]) =
  ## M9.R.76.3 — shared scanner core that accepts an already-resolved
  ## cmake root. Both the legacy ``depRecipeDir``-taking export and
  ## the resolver-aware collector use this helper so a future mirror
  ## mode change doesn't fork the scanner logic.
  if not dirExists(cmakeRoot):
    return
  var entries: seq[string] = @[]
  for kindPc, walked in walkDir(cmakeRoot):
    if kindPc != pcDir and kindPc != pcLinkToDir:
      continue
    var subdir = walked
    when defined(windows):
      if subdir.startsWith("\\\\?\\"):
        subdir = subdir[4 .. ^1]
    entries.add(subdir)
  for i in 1 ..< entries.len:
    let cur = entries[i]
    var j = i
    while j > 0 and entries[j - 1] > cur:
      entries[j] = entries[j - 1]
      dec j
    entries[j] = cur
  for subdir in entries:
    let component = lastPathPart(subdir)
    # Try the camelCase ``<Component>Config.cmake`` form first
    # (canonical for KF6 / Qt6 / most modern CMake-config packages).
    let configPascal = subdir / (component & "Config.cmake")
    if fileExists(configPascal):
      dst.add((component, subdir.replace("\\", "/")))
      continue
    # Fall back to lowercase ``<component>-config.cmake`` form
    # (autotools-style packages that ship one).
    let configKebab = subdir / (component.toLowerAscii & "-config.cmake")
    if fileExists(configKebab):
      dst.add((component, subdir.replace("\\", "/")))

proc m9r15iScanCmakeConfigDirs*(depRecipeDir: string;
                                 dst: var seq[(string, string)]) =
  ## DSL-port M9.R.15i.5 — scan a dep's install-mirror cmake/ tree for
  ## ``<Component>Config.cmake`` (and lowercase
  ## ``<component>-config.cmake``) files and emit ``(Component, dir)``
  ## pairs. Unlike ``m9r15iScanQt6CmakeDirs`` this helper does NOT
  ## filter on ``Component.startsWith("Qt6")`` — it surfaces every
  ## CMake-config package found in the dep's prefix.
  ##
  ## Legacy signature preserved for the existing unit tests; the
  ## resolver-aware collector calls the shared core directly.
  let cmakeRoot = depRecipeDir / installMirrorSubpath() /
    "usr" / "lib" / "cmake"
  scanCmakeConfigDirsAt(cmakeRoot, dst)

proc m9r15iCollectAllCmakeConfigDirs*(projectRoot, packageName: string):
    seq[(string, string)] =
  ## DSL-port M9.R.15i.5 — enumerate every CMake-config package
  ## available in EVERY declared dep's install-mirror cmake/ tree.
  ## Unlike ``m9r15iCollectQt6ComponentDirs`` this covers KF6 modules
  ## (kconfig, ki18n, kglobalaccel, ...), ECM-style cmake-only deps,
  ## and any future cmake-config-package dep — not just qt6-*.
  ##
  ## Without this fix, a KF6 module that declares ``kglobalaccel`` as
  ## a buildDep cannot resolve ``find_package(KF6GlobalAccel REQUIRED)``
  ## because the sibling install prefix isn't on CMAKE_PREFIX_PATH at
  ## configure time. The fix is to scan every dep's lib/cmake/ subdir
  ## and emit ``-D<Component>_DIR=...`` for each Config.cmake found.
  ##
  ## Order: deterministic across runs. Each dep is walked in
  ## (nativeBuildDeps, then buildDeps) declaration order; within a
  ## dep, component names are sorted alphabetically.
  let recipeRoot = parentDir(projectRoot)
  if recipeRoot.len == 0:
    return
  proc visitDep(raw: string; sink: var seq[(string, string)]) =
    ## M9.R.76.3 — resolve the dep's cmake root through the resolver
    ## so the scan follows the mirror mode per spec R10.
    let dep = m9r14fStripDepConstraint(raw)
    if dep.len == 0:
      return
    let cmakeRoot = packageInstallMirrorCmakeRoot(recipeRoot, dep)
    if cmakeRoot.len == 0:
      return
    scanCmakeConfigDirsAt(cmakeRoot, sink)
  for raw in registeredNativeBuildDeps(packageName):
    visitDep(raw, result)
  for raw in registeredBuildDeps(packageName):
    visitDep(raw, result)

proc m9r15iEmitQt6ComponentCacheVars*(componentDirs: seq[(string, string)]):
    seq[string] =
  ## DSL-port M9.R.15i.1 — emit ``Component_DIR=dir`` cache-var entries
  ## suitable for ``cmake.configure(cacheVars = ...)``. The configure
  ## CLI lowering prefixes each with ``-D``.
  ##
  ## Also used by M9.R.15i.5's generic config-dir emitter.
  for (component, dir) in componentDirs:
    result.add(component & "_DIR=" & dir)

# ---------------------------------------------------------------------------
# M9.R.15q.3.1 — Virtual KF6 umbrella config dispatcher.
# ---------------------------------------------------------------------------
#
# Per KDE upstream's KF6 packaging convention, a recipe that wants to
# pull in multiple KF6 modules writes:
#
#     find_package(KF6 REQUIRED COMPONENTS Config CoreAddons I18n WindowSystem)
#
# CMake looks for a top-level ``KF6Config.cmake`` (the umbrella
# dispatcher) on ``CMAKE_PREFIX_PATH`` (or via ``-DKF6_DIR=...``) which
# then routes each requested ``<X>`` to its sibling-installed
# ``KF6<X>Config.cmake``.
#
# Reprobuild's M9.R.15i.5 auto-threads per-module ``-DKF6<X>_DIR=...``
# cache vars but does NOT generate the umbrella ``KF6_DIR`` pointing at
# a synthesised dispatcher. Without the dispatcher the umbrella
# ``find_package(KF6 ... COMPONENTS ...)`` fails before the per-module
# threading has a chance to satisfy each component.
#
# M9.R.15q.3.1 closes the gap by:
#
#   1. Detecting whenever ``m9r15iCollectAllCmakeConfigDirs`` surfaces
#      one or more ``KF6<X>`` components (i.e. the sibling deps already
#      install KF6 module configs).
#   2. Writing a synthetic ``KF6Config.cmake`` at
#      ``<projectRoot>/.repro/build/cmake/KF6/KF6Config.cmake`` that
#      dispatches to each requested component using the per-component
#      ``KF6<X>_DIR`` cache vars the caller already threaded.
#   3. Returning the synthetic directory so the caller can emit
#      ``-DKF6_DIR=<dir>`` alongside the per-module entries.

proc m9r15q31KF6UmbrellaDir*(projectRoot: string): string =
  ## DSL-port M9.R.15q.3.1 — canonical path of the synthesized KF6
  ## umbrella config directory under ``projectRoot``.
  ##
  ## Exported so the cmake_package constructor can pass
  ## ``-DKF6_DIR=<this>`` and so unit tests can introspect the
  ## generated layout without re-deriving the path.
  ##
  ## Returns POSIX-style forward slashes so the path is safe to embed
  ## directly inside the cmake ``-D...`` cache var (cmake accepts
  ## forward slashes on every host; backslashes need escaping).
  if projectRoot.len == 0:
    return ""
  let raw = projectRoot / ".repro" / "build" / "cmake" / "KF6"
  raw.replace("\\", "/")

proc m9r15q31KF6Components*(componentDirs: seq[(string, string)]):
    seq[string] =
  ## DSL-port M9.R.15q.3.1 — filter a generic
  ## ``m9r15iCollectAllCmakeConfigDirs`` result to the KF6 component
  ## names alone (``KF6Config``, ``KF6CoreAddons``, ...). The umbrella
  ## dispatcher iterates these names so a request like
  ## ``COMPONENTS Config CoreAddons`` resolves against the synthesized
  ## umbrella even when the actual cmake find_package call only names
  ## a subset.
  ##
  ## Order: matches input order (which the upstream collector already
  ## sorts deterministically).
  for (comp, _) in componentDirs:
    if not comp.startsWith("KF6"):
      continue
    if comp == "KF6":
      # Never emit ``KF6`` itself (would re-enter the umbrella).
      continue
    if comp in result:
      continue
    result.add(comp)

proc m9r15q31SynthesizeKF6UmbrellaConfig*(projectRoot: string;
                                          kf6Components: seq[string]):
    string =
  ## DSL-port M9.R.15q.3.1 — synthesize a virtual ``KF6Config.cmake``
  ## umbrella dispatcher at ``<projectRoot>/.repro/build/cmake/KF6/``
  ## and return the path of the directory it lives in (suitable for
  ## ``-DKF6_DIR=<this>``).
  ##
  ## The synthesized umbrella:
  ##   * sets ``KF6_FOUND TRUE``.
  ##   * iterates ``KF6_FIND_COMPONENTS`` (the list cmake builds from
  ##     the upstream ``COMPONENTS`` clause).
  ##   * for each component, dispatches via
  ##     ``find_package(KF6<comp> CONFIG REQUIRED)`` — the
  ##     M9.R.15i.5-threaded per-module ``-DKF6<X>_DIR=...`` cache vars
  ##     supply the hint cmake needs to locate each sibling config.
  ##   * if a requested component is unknown (not in the threaded set),
  ##     defers to cmake's default search so existing behaviour is
  ##     preserved as long as ``CMAKE_PREFIX_PATH`` carries the prefix.
  ##
  ## Idempotent: the file content depends only on ``kf6Components``;
  ## two invocations with the same input produce byte-identical output.
  ## Inert in unit-test mode when ``projectRoot`` is empty (returns "").
  if projectRoot.len == 0:
    return ""
  if kf6Components.len == 0:
    return ""
  let umbrellaDir = m9r15q31KF6UmbrellaDir(projectRoot)
  createDir(umbrellaDir)
  let umbrellaFile = umbrellaDir / "KF6Config.cmake"
  var script = ""
  script.add("# Generated by reprobuild M9.R.15q.3.1 — virtual KF6\n")
  script.add("# umbrella dispatcher. Routes each requested KF6 component\n")
  script.add("# to its sibling-threaded ``KF6<X>_DIR`` cache var.\n")
  script.add("set(KF6_FOUND TRUE)\n")
  script.add("set(KF6_VERSION \"6.0.0\")\n")
  script.add("set(KF6_VERSION_STRING \"${KF6_VERSION}\")\n")
  script.add("set(_kf6_known_components\n")
  for comp in kf6Components:
    # ``comp`` is the full ``KF6<X>`` component name; the umbrella
    # exposes ``<X>`` to the caller.
    let stripped = comp[3 .. ^1]
    if stripped.len == 0:
      continue
    script.add("  \"" & stripped & "\"\n")
  script.add(")\n")
  script.add("foreach(_kf6_comp ${KF6_FIND_COMPONENTS})\n")
  script.add("  set(_kf6_target \"KF6${_kf6_comp}\")\n")
  script.add("  find_package(${_kf6_target} CONFIG QUIET)\n")
  script.add("  if(${_kf6_target}_FOUND)\n")
  script.add("    set(KF6_${_kf6_comp}_FOUND TRUE)\n")
  script.add("  else()\n")
  script.add("    set(KF6_${_kf6_comp}_FOUND FALSE)\n")
  script.add("    if(KF6_FIND_REQUIRED_${_kf6_comp})\n")
  script.add("      message(FATAL_ERROR \"KF6 umbrella: required component ${_kf6_comp} not found (looked for ${_kf6_target})\")\n")
  script.add("    endif()\n")
  script.add("  endif()\n")
  script.add("endforeach()\n")
  writeFile(umbrellaFile, script)
  umbrellaDir.replace("\\", "/")

# ---------------------------------------------------------------------------
# M9.R.15o.1 — Auto-thread Qt6Gui transitive find_dependency targets
# (libxkbcommon + mesa) for every qt6-* consumer.
# ---------------------------------------------------------------------------

const m9r15oQt6GuiTransitiveDeps* = [
  ## DSL-port M9.R.15o.1 — recipes Qt6Gui's CMake config calls
    ## ``find_dependency(...)`` for that are NOT shipped by any qt6-* dep
    ## itself. Without these on CMAKE_PREFIX_PATH + threaded as tool refs,
    ## every Qt6Gui consumer (KF6 modules / Plasma / KWin / ...) fails
    ## ``find_package(Qt6Gui REQUIRED)``.
    ##
    ## Diagnosed M9.R.15n.3 (kcrash) → M9.R.15n.5 (kded): every Qt6Gui
    ## consumer needed an identical per-recipe ``libxkbcommon`` + ``mesa``
    ## buildDeps annotation. M9.R.15o.1 moves that to the constructor.
    ##
    ## ``libxkbcommon`` supplies ``XKB`` (Qt6 GUI text-input dependency);
    ## ``mesa`` supplies ``GLESv2`` + ``EGL`` + ``gbm`` (Qt6 GUI OpenGL
    ## backend). Both are pinned at the same constraint floors the M9.R.15n
    ## hand-patched recipes used (``libxkbcommon >=1.5``, ``mesa >=23.3``).
  "libxkbcommon",
  "mesa",
]

proc m9r15oCollectQt6TransitiveCmakeDeps*(projectRoot, packageName: string):
    seq[string] =
  ## DSL-port M9.R.15o.1 — when any ``qt6-*`` dep is present in
  ## ``packageName``'s nativeBuildDeps + buildDeps AND the corresponding
  ## sibling install-mirror directory exists, return the recipe-dep
  ## names from ``m9r15oQt6GuiTransitiveDeps`` whose install-mirror
  ## ``usr/`` tree is on disk. The caller virtually injects them as
  ## additional tool-identity refs (so the from-source search-path
  ## channels reach the action env) and re-runs the generic CMake-config
  ## dir scan against them.
  ##
  ## ``projectRoot`` is the active recipe's project-root directory;
  ## ``parentDir(projectRoot)`` is the sibling-recipe directory
  ## (``recipes/packages/source/``) — matches the convention in
  ## ``m9r14fCollectDepMirrorLibDirs`` + ``m9r15iCollectQt6ComponentDirs``.
  ##
  ## Inert in unit-test mode when ``projectRoot`` is empty, and inert
  ## when no qt6-* dep is declared. Order: matches the declaration order
  ## in ``m9r15oQt6GuiTransitiveDeps``; idempotent across runs.
  if projectRoot.len == 0:
    return
  var hasQt6 = false
  for raw in registeredNativeBuildDeps(packageName):
    if m9r14fStripDepConstraint(raw).startsWith("qt6-"):
      hasQt6 = true
      break
  if not hasQt6:
    for raw in registeredBuildDeps(packageName):
      if m9r14fStripDepConstraint(raw).startsWith("qt6-"):
        hasQt6 = true
        break
  if not hasQt6:
    return
  # Don't double-inject a dep the recipe already declared by hand —
  # the M9.R.15n hand-patched recipes (kcrash / kglobalaccel / kded)
  # still carry the explicit annotations; injecting again would
  # duplicate the entry on every search-path channel + dep-ref list.
  var declared: seq[string] = @[]
  for raw in registeredNativeBuildDeps(packageName):
    declared.add(m9r14fStripDepConstraint(raw))
  for raw in registeredBuildDeps(packageName):
    declared.add(m9r14fStripDepConstraint(raw))
  let siblingsRoot = parentDir(projectRoot)
  if siblingsRoot.len == 0:
    return
  for dep in m9r15oQt6GuiTransitiveDeps:
    if dep in declared:
      continue
    # Only inject when the sibling install-mirror exists on disk so
    # the helper is inert in unit-test fixtures + host-orchestration
    # mode that builds the action graph without populating mirrors.
    let mirrorUsr = siblingsRoot / dep / installMirrorSubpath() / "usr"
    if not dirExists(mirrorUsr):
      continue
    result.add(dep)

proc m9r15oCollectQt6TransitiveCmakeConfigDirs*(projectRoot,
    packageName: string):
    seq[(string, string)] =
  ## DSL-port M9.R.15o.1 — for every virtually-injected transitive
  ## Qt6Gui dep returned by ``m9r15oCollectQt6TransitiveCmakeDeps``,
  ## scan its install-mirror ``cmake/`` tree (same shape
  ## ``m9r15iScanCmakeConfigDirs`` walks) and return the ``(Component,
  ## dir)`` pairs so the cmake_package constructor can thread
  ## ``-D<Component>_DIR=...`` cache vars without the recipe author
  ## listing the dep manually.
  ##
  ## ``mesa`` ships no CMake config files (it's pkg-config / raw
  ## ``find_library`` consumed) so the scan returns 0 entries for it —
  ## the value of the injection is the search-path channel side (which
  ## is what reaches Qt6Gui's ``find_dependency(GLESv2)`` probe).
  ## ``libxkbcommon`` similarly is pkg-config consumed. Returning an
  ## empty seq is the expected shape today; the helper exists so
  ## future cmake-config-bearing transitive deps slot in without a
  ## constructor edit.
  let extraDeps = m9r15oCollectQt6TransitiveCmakeDeps(projectRoot, packageName)
  if extraDeps.len == 0:
    return
  let siblingsRoot = parentDir(projectRoot)
  if siblingsRoot.len == 0:
    return
  for dep in extraDeps:
    m9r15iScanCmakeConfigDirs(siblingsRoot / dep, result)

# ---------------------------------------------------------------------------
# M9.R.33.2 — Auto-thread Qt6 FindXxx.cmake modules into CMAKE_MODULE_PATH
# and GLESv2 hints into recipe cacheVars for fresh-configure correctness.
# ---------------------------------------------------------------------------
#
# Without this fix a fresh ``rm -rf .repro/build && repro build
# plasma-workspace`` (or any Qt6Gui consumer) fails at configure time
# with:
#
#   By not providing "FindPlatformGraphics.cmake" in CMAKE_MODULE_PATH
#   this project has asked CMake to find a package configuration file
#   provided by "PlatformGraphics", but CMake did not find one.
#
# and:
#
#   Could NOT find GLESv2 (missing: GLESv2_LIBRARY GLESv2_INCLUDE_DIR
#   HAVE_GLESv2)
#
# The Qt6 cmake-config layer ships ``FindGLESv2.cmake`` +
# ``FindPlatformGraphics.cmake`` at
# ``<qt6-base>/usr/lib/cmake/Qt6/`` and
# ``<qt6-base>/usr/lib/cmake/Qt6/platforms/``.  Those dirs need to be on
# ``CMAKE_MODULE_PATH`` for cmake's ``find_package`` /
# ``find_dependency`` walks to discover them.  Qt6's own
# ``Qt6GuiConfig.cmake`` adds them to ``CMAKE_MODULE_PATH`` once
# Qt6Gui's config-package machinery loads, but downstream packages
# whose ``find_package(Qt6 ...)`` umbrella runs BEFORE Qt6Gui's per-
# module config loads (because the umbrella resolution order walks
# ``COMPONENTS`` in source order) trip on ``find_dependency(GLESv2)``
# inside ``Qt6Gui`` itself.
#
# Prior M9.R.31 builds dodged this trip by inheriting a stale-but-
# working ``CMakeCache.txt`` from before the M9.R.15i.5 walker existed;
# a fresh build dir loses those entries.  The M9.R.32.1.2 recipe-local
# fallback in plasma-workspace/repro.nim threads the same dirs via a
# recipe-author-visible ``CMAKE_MODULE_PATH=`` + ``GLESv2_*=`` cache
# var block; M9.R.33.2 lifts that to the constructor layer so every
# qt6-* consumer (plasma-workspace + every KF6 module + every Plasma
# component + every future Qt6Gui consumer) gets the fix automatically.

proc m9r33Collect2Qt6CmakeModulePathDirs*(projectRoot, packageName: string):
    seq[string] =
  ## DSL-port M9.R.33.2 — enumerate the Qt6-shipped FindXxx.cmake
  ## module dirs from every declared ``qt6-*`` dep's install-mirror.
  ## Returns an ordered list of absolute dirs (POSIX-style forward
  ## slashes) suitable for splatting into ``CMAKE_MODULE_PATH`` via a
  ## semicolon-joined cache var.
  ##
  ## Per-qt6-dep, the two interesting dirs are:
  ##
  ##   * ``<dep>/.repro/output/install/usr/lib/cmake/Qt6/`` —
  ##     ships ``FindGLESv2.cmake``, ``FindEGL.cmake``, ``FindGLib2.cmake``,
  ##     ``FindGSSAPI.cmake``, ``FindLibproxy.cmake``, ``FindXKB.cmake``,
  ##     and ~30 other find-module shims.
  ##   * ``<dep>/.repro/output/install/usr/lib/cmake/Qt6/platforms/`` —
  ##     ships ``FindPlatformGraphics.cmake`` +
  ##     ``FindIntegrityPlatformGraphics.cmake`` +
  ##     ``FindVxWorksPlatformGraphics.cmake``.
  ##
  ## Inert in unit-test mode when ``projectRoot`` is empty; inert
  ## when no qt6-* dep is declared.  Order: deterministic, matches the
  ## ``(nativeBuildDeps, then buildDeps)`` declaration order; within
  ## a dep, the root Qt6 dir precedes the platforms sub-dir.
  if projectRoot.len == 0:
    return
  let recipeRoot = parentDir(projectRoot)
  if recipeRoot.len == 0:
    return
  proc visit(raw: string; sink: var seq[string]) =
    let dep = m9r14fStripDepConstraint(raw)
    if not dep.startsWith("qt6-"):
      return
    let qt6CmakeRoot = recipeRoot / dep / installMirrorSubpath() / "usr" /
      "lib" / "cmake" / "Qt6"
    if not dirExists(qt6CmakeRoot):
      return
    sink.add(qt6CmakeRoot.replace("\\", "/"))
    let platformsDir = qt6CmakeRoot / "platforms"
    if dirExists(platformsDir):
      sink.add(platformsDir.replace("\\", "/"))
  # A `nativeBuildDeps:` entry runs on the build host: its native mirror,
  # whatever `--target` says (CLI/build.md §"Cross Targets: `--target`").
  withInstallMirrorTarget(""):
    for raw in registeredNativeBuildDeps(packageName):
      visit(raw, result)
  for raw in registeredBuildDeps(packageName):
    visit(raw, result)

proc m9r33Emit2CmakeModulePathCacheVar*(modulePathDirs: seq[string]): string =
  ## DSL-port M9.R.33.2 — format the ``CMAKE_MODULE_PATH=<dir1>;<dir2>``
  ## cache var the constructor splices into ``cacheVars``.  Uses
  ## cmake's standard semicolon-list separator; an empty input returns
  ## the empty string so the caller can avoid double-flagging.
  if modulePathDirs.len == 0:
    return ""
  var s = "CMAKE_MODULE_PATH="
  for i, d in modulePathDirs:
    if i > 0: s.add(";")
    s.add(d)
  return s

proc m9r33Emit2MesaGlesv2CacheVars*(projectRoot, packageName: string):
    seq[string] =
  ## DSL-port M9.R.33.2 — emit ``GLESv2_INCLUDE_DIR=`` +
  ## ``GLESv2_LIBRARY=`` cache var hints pointing at the mesa sibling's
  ## install-mirror when:
  ##
  ##   1. Any ``qt6-*`` dep is declared on ``packageName`` (transitively
  ##      a Qt6Gui consumer).
  ##   2. The mesa sibling install-mirror exists at
  ##      ``<recipesRoot>/mesa/.repro/output/install/usr/`` with the
  ##      ``include/GLES2/`` headers + the ``lib64/libGLESv2.so``
  ##      shared object.
  ##
  ## Qt6Gui's CMake config calls ``find_dependency(GLESv2)`` which loads
  ## ``FindGLESv2.cmake`` which runs ``find_library(GLESv2_LIBRARY NAMES
  ## GLESv2 OpenGLES)`` + ``find_path(GLESv2_INCLUDE_DIR NAMES
  ## GLES2/gl2.h)``.  Those normally walk ``CMAKE_PREFIX_PATH``; the
  ## M9.R.14e.* search-path channels DO populate CMAKE_PREFIX_PATH with
  ## mesa's prefix when mesa is on the consumer's tool-identity-ref list
  ## (via M9.R.15o.1's virtual injection).  Empirically the walk is
  ## fragile across fresh-configure semantics — providing explicit hints
  ## via cache vars takes a layer of timing/order sensitivity off the
  ## table.
  ##
  ## Inert when no qt6-* dep is declared, when projectRoot is empty
  ## (unit-test mode), or when the mesa install-mirror is absent.
  if projectRoot.len == 0:
    return
  var hasQt6 = false
  for raw in registeredNativeBuildDeps(packageName):
    if m9r14fStripDepConstraint(raw).startsWith("qt6-"):
      hasQt6 = true
      break
  if not hasQt6:
    for raw in registeredBuildDeps(packageName):
      if m9r14fStripDepConstraint(raw).startsWith("qt6-"):
        hasQt6 = true
        break
  if not hasQt6:
    return
  let recipeRoot = parentDir(projectRoot)
  if recipeRoot.len == 0:
    return
  let mesaInstall = recipeRoot / "mesa" / installMirrorSubpath() / "usr"
  let glesHeader = mesaInstall / "include" / "GLES2" / "gl2.h"
  let glesLib = mesaInstall / "lib64" / "libGLESv2.so"
  if not fileExists(glesHeader) or not fileExists(glesLib):
    return
  result.add("GLESv2_INCLUDE_DIR=" &
    (mesaInstall / "include").replace("\\", "/"))
  result.add("GLESv2_LIBRARY=" & glesLib.replace("\\", "/"))


proc m9r14e2ResetBareFhsMirrorScript*(dstRoot: string): string =
  ## Remove bare FHS trees before replacing them from a staged install.
  ## This is required for overlay-backed mirrors where protected files in
  ## the lower layer cannot be overwritten in place.
  for bareSubdir in ["etc", "sbin", "bin"]:
    let escapedDst = (dstRoot / bareSubdir).
      replace("\\", "/").replace("\"", "\\\"")
    result.add("rm -rf \"" & escapedDst & "\"; ")

proc m9r14e2NormalizeGlibcMirrorScript*(dstUsr: string): string =
  ## Glibc installs runtime libraries under bare /lib64 and emits linker
  ## scripts with absolute /lib64 and /usr/lib64 references. The canonical
  ## mirror folds those files into usr/lib64, so make its symlinks and linker
  ## scripts relative to that final directory.
  let escapedLib64 = (dstUsr / "lib64").
    replace("\\", "/").replace("\"", "\\\"")
  result.add("if [ -d \"" & escapedLib64 & "\" ]; then ")
  result.add("for link in \"" & escapedLib64 & "\"/*; do ")
  result.add("if [ -L \"$link\" ]; then ")
  result.add("target=\"$(readlink \"$link\")\"; ")
  result.add("case \"$target\" in ../../lib64/*) ")
  result.add("ln -sfn \"$(basename \"$target\")\" \"$link\" ;; esac; ")
  result.add("fi; done; ")
  result.add("for linker_script in libc.so libm.so libm.a; do ")
  result.add("linker_script_path=\"" & escapedLib64 &
    "/$linker_script\"; ")
  result.add("if [ -f \"$linker_script_path\" ]; then ")
  result.add("sed -i -e 's|/usr/lib64/||g' -e 's|/lib64/||g' " &
    "\"$linker_script_path\"; ")
  result.add("fi; done; fi; ")

proc emitInstallTreeMirror*(installEdge: BuildActionDef;
                            buildDir, destdir, packageName,
                            conventionTag: string;
                            dependencyPolicy: BuildActionDependencyPolicy) =
  ## DSL-port M9.R.14e.2 — mirror the recipe's DESTDIR install tree
  ## (``<recipeRoot>/<buildDir>/<destdir>/usr/``) to the canonical
  ## stable location at ``<recipeRoot>/.repro/output/install/usr/`` so
  ## consumer recipes have a layout-stable on-disk install tree to
  ## point ``PKG_CONFIG_PATH`` / ``CMAKE_PREFIX_PATH`` / ``CPATH`` /
  ## ``LIBRARY_PATH`` at — independent of which ``buildDir`` /
  ## ``destdir`` parameters the upstream recipe configured.
  ##
  ## Why: M9.R.14e.1's resolver already probes ``build/out/usr/``
  ## directly, but two recipes may configure different ``buildDir``
  ## values (e.g. ``meson_package(buildDir = "build")`` vs
  ## ``cmake_package(buildDir = "_build")``). The mirror at
  ## ``.repro/output/install/usr/`` is the single canonical location the
  ## resolver enumerates first, so the threaded env vars stay stable
  ## across constructor variants and across upstream layout drift.
  ##
  ## The action runs ``cp -a`` to preserve symlinks (load-bearing for
  ## ``.so`` SONAME chains: ``libwayland-client.so.0.25.0`` is the real
  ## file; ``libwayland-client.so.0`` and ``libwayland-client.so`` are
  ## symlinks the linker / loader resolve at run time).
  ##
  ## Idempotent: gated by ``installMirrorEmitted`` so a recipe that
  ## calls ``pkg.executable(...)`` AND ``pkg.library(...)`` emits the
  ## mirror once. Inert in unit-test mode (empty ``projectRoot``).
  let projectRoot = activeProviderProjectRoot()
  if projectRoot.len == 0:
    return
  if installMirrorEmitted.len == 0:
    installMirrorEmitted = initHashSet[string]()
  if packageName in installMirrorEmitted:
    return
  installMirrorEmitted.incl(packageName)
  let effectiveDestRoot =
    if buildDir.len > 0: buildDir & "/" & destdir
    else: destdir
  let srcUsr = effectiveDestRoot & "/usr"
  let escapedSrcUsr = srcUsr.replace("\\", "/").replace("\"", "\\\"")
  # The install mirror is keyed by the target the build compiles for
  # (`installMirrorSubpath`, ReproOS-Add-On-Mode A15): a cross build's
  # mirror is `.repro/output/install@<triple>`, beside the native one.
  let dstUsrRoot = projectRoot / installMirrorSubpath()
  let dstUsr = dstUsrRoot / "usr"
  createDir(dstUsrRoot)
  let escapedDstUsrRoot = dstUsrRoot.replace("\\", "/").replace("\"", "\\\"")
  let escapedDstUsr = dstUsr.replace("\\", "/").replace("\"", "\\\"")
  # Output stamp: a touch file so the engine has a concrete artefact to
  # key the action on without enumerating every nested file (recipes
  # routinely install hundreds of headers).
  let stampPath = dstUsrRoot / ".m9r14e_2_install_mirror.stamp"
  let escapedStamp = stampPath.replace("\\", "/").replace("\"", "\\\"")
  let recipesRoot = parentDir(projectRoot)
  let recipeName = projectRoot.extractFilename
  let publishVersion = installMirrorPublishVersion(packageName)
  var script = "set -e; "
  # Remove the previous mirror to avoid stale artefacts. ``rm -rf`` is
  # safe here because ``dstUsr`` is a deterministic per-recipe path that
  # we own; no user data lives under ``.repro/output/install/usr``.
  # In hashed mode the previous build left the mirror read-only (see the
  # enforcement step below); clear it so this rebuild can lay out a new
  # one. Empty in legacy mode.
  script.add(emitInstallMirrorClearPrevious(dstUsrRoot))
  script.add("rm -rf \"" & escapedDstUsr & "\"; ")
  script.add("mkdir -p \"" & escapedDstUsrRoot & "\"; ")
  script.add(m9r14e2ResetBareFhsMirrorScript(dstUsrRoot))
  # ``cp -a`` preserves symlinks, modes, timestamps. The ``--`` guards
  # against a future ``destdir`` whose value starts with ``-`` from
  # being interpreted as a flag.
  script.add("if [ -d \"" & escapedSrcUsr & "\" ]; then ")
  script.add("cp -a -- \"" & escapedSrcUsr & "\" \"" & escapedDstUsrRoot & "/\"; ")
  script.add("fi; ")
  # M9.R.15e.11 — some autotools projects (Linux-PAM, glibc) hardcode
  # libdir=/lib64 in their configure.ac regardless of --prefix, so the
  # .so files install to ``<destdir>/lib64/`` (no ``/usr/`` segment).
  # Merge ``<destdir>/lib`` and ``<destdir>/lib64`` into the mirrored
  # ``usr/lib`` and ``usr/lib64`` so consumers' resolver search paths
  # (anchored at ``<recipeDir>/.repro/output/install/usr``) find them.
  #
  # M9.R.40.3 — same problem for bare ``bin/``.  util-linux's configure
  # detects the legacy non-merged-usr layout (separate ``/bin`` +
  # ``/usr/bin``) and installs ``lsblk`` / ``mount`` / ``umount`` /
  # ``findmnt`` / ``dmesg`` / ``kill`` / ``lsfd`` / ``mountpoint`` /
  # ``pipesz`` / ``wdctl`` to ``<destdir>/bin/`` (NOT
  # ``<destdir>/usr/bin/``).  Without mirroring bare ``bin/`` into the
  # canonical ``.repro/output/install/`` tree, downstream consumers
  # (e.g. the reproos-iso ``link_base_recipe_binaries`` shadow-link
  # loop) never see those binaries and the live ISO falls back to
  # apt-installed lsblk -- which then fails opaquely when the
  # hardware-probe shells out to it.  Mirror bare ``bin/`` the same
  # way as bare ``sbin/`` so the ``/bin/lsblk`` etc. land at
  # ``<install>/bin/<name>``.
  for bareSubdir in ["lib", "lib64", "etc", "sbin", "bin"]:
    let srcBare = effectiveDestRoot & "/" & bareSubdir
    let escapedSrcBare = srcBare.replace("\\", "/").replace("\"", "\\\"")
    let usrTarget = "usr/" & bareSubdir
    if bareSubdir in ["etc", "sbin", "bin"]:
      # ``etc`` + ``sbin`` + ``bin`` are not nested under ``usr/`` in
      # the FHS; mirror them at the dstUsrRoot directly so the
      # canonical install tree carries them at ``<install>/etc`` /
      # ``<install>/sbin`` / ``<install>/bin``.
      script.add("if [ -d \"" & escapedSrcBare & "\" ]; then ")
      script.add("cp -a -- \"" & escapedSrcBare & "\" \"" & escapedDstUsrRoot & "/\"; ")
      script.add("fi; ")
    else:
      # ``lib`` + ``lib64`` are FOLDED into ``usr/lib`` + ``usr/lib64``.
      let dstBare = dstUsr / bareSubdir
      let escapedDstBare = dstBare.replace("\\", "/").replace("\"", "\\\"")
      script.add("if [ -d \"" & escapedSrcBare & "\" ]; then ")
      script.add("mkdir -p \"" & escapedDstBare & "\"; ")
      script.add("cp -a -- \"" & escapedSrcBare & "\"/. \"" & escapedDstBare & "/\"; ")
      script.add("fi; ")
  if packageName == "glibcSource":
    script.add(m9r14e2NormalizeGlibcMirrorScript(dstUsr))
  # M9.R.14e.8 — rewrite the .pc files' ``prefix=`` line to point at the
  # absolute path of the mirrored ``usr/`` tree so consumers that consult
  # ``pkg-config --variable=...`` or ``pkg-config --cflags`` see real
  # on-disk paths instead of the upstream-baked ``/usr``. Without this,
  # meson's ``Program /usr/bin/wayland-scanner found: NO`` trip
  # surfaces every time a downstream recipe asks pkg-config where the
  # producer's binaries / headers live.
  #
  # The rewrite uses ``sed -i`` against every ``.pc`` file under
  # ``lib/pkgconfig``, ``lib64/pkgconfig``, ``share/pkgconfig``. The
  # pattern matches an exact ``prefix=/usr`` line at the top of the pc
  # file (the standard autotools/meson layout). pc files that ship a
  # non-``/usr`` prefix (e.g. ``prefix=/opt/foo``) get one extra sed
  # invocation looking for ``prefix=`` at line start with any value —
  # the second pass is idempotent and inert when the first already
  # matched.
  script.add("for pcdir in \"" & escapedDstUsr & "/lib/pkgconfig\" \"" &
    escapedDstUsr & "/lib64/pkgconfig\" \"" & escapedDstUsr &
    "/share/pkgconfig\"; do ")
  script.add("if [ -d \"$pcdir\" ]; then ")
  script.add("for pc in \"$pcdir\"/*.pc; do ")
  script.add("if [ -f \"$pc\" ]; then ")
  # M9.R.14f.8 — rewrite ALL of prefix / exec_prefix / libdir /
  # includedir / datadir / sharedstatedir lines that point at an
  # absolute ``/usr...`` path baked in at build time. Some
  # autotools-generated pc files (e.g. freetype's freetype2.pc)
  # expand ``${prefix}/include`` to ``/usr/include`` at install
  # time, so the M9.R.14e.8 prefix-only rewrite leaves consumers
  # pointed at the host's /usr/include (or a non-existent dir
  # under the install mirror) instead of the mirror's own include
  # tree. Rewrite each of the standard variable lines that begins
  # with ``/usr`` to start with the mirror's ``<dstUsr>`` instead.
  script.add("sed -i ")
  script.add("'1,/^prefix=/{ s|^prefix=.*$|prefix=" & escapedDstUsr & "|; } ")
  script.add("; s|^exec_prefix=/usr|exec_prefix=" & escapedDstUsr & "| ")
  script.add("; s|^libdir=/usr/lib64|libdir=" & escapedDstUsr & "/lib64| ")
  script.add("; s|^libdir=/usr/lib|libdir=" & escapedDstUsr & "/lib| ")
  script.add("; s|^includedir=/usr/include|includedir=" & escapedDstUsr & "/include| ")
  script.add("; s|^datadir=/usr/share|datadir=" & escapedDstUsr & "/share| ")
  script.add("; s|^datarootdir=/usr/share|datarootdir=" & escapedDstUsr & "/share| ")
  script.add("; s|^sharedstatedir=/usr/com|sharedstatedir=" & escapedDstUsr & "/com|' ")
  script.add("\"$pc\"; ")
  script.add("fi; ")
  script.add("done; fi; done; ")
  # M9.R.14f.2 — patch RPATH on every ELF under the mirror's lib/lib64/bin
  # dirs so the resulting binaries can find their transitive deps without
  # relying on LD_LIBRARY_PATH at runtime.
  #
  # M9.R.30.2 — additionally walk each direct dep's propagated-libdirs
  # manifest (Nix ``propagatedBuildInputs`` semantics) AND write the
  # consumer's own manifest so downstream consumers transitively inherit.
  let depMirrorLibDirs = m9r14fCollectDepMirrorLibDirs(projectRoot, packageName)
  let depManifestPaths = m9r30CollectDepPropagatedManifestPaths(
    projectRoot, packageName)
  let ownManifestPath = (dstUsrRoot / m9r30PropagatedManifestName)
    .replace("\\", "/").replace("\"", "\\\"")
  # Not on Windows: there is no ELF to patch, and the snippet's runtime
  # `command -v patchelf` guard is itself an ambient-PATH lookup — whether
  # some `patchelf` happened to be on the user's PATH decided what the
  # mirror did, which made every Windows install mirror host-dependent.
  when not defined(windows):
    script.add(m9r14fEmitRpathPatchScript(escapedDstUsr, depMirrorLibDirs,
      depManifestPaths = depManifestPaths,
      ownManifestPath = ownManifestPath,
      packageName = packageName,
      recipesRoot = recipesRoot))
  script.add("touch \"" & escapedStamp & "\"; ")
  script.add(emitInstallMirrorStorePublish(recipesRoot, recipeName,
    publishVersion, dstUsrRoot))
  # M9.R.76.4 — spec R10 read-only enforcement. In legacy mode this
  # returns the empty string (the mutable stable path stays writable
  # so the next rebuild's ``rm -rf`` can clobber it). In hashed mode
  # (opt-in via ``$REPRO_INSTALL_MIRROR_MODE``) the snippet runs
  # ``chmod -R a-w`` on the mirror root so any downstream write
  # attempt fails with EACCES / EROFS per R7 (double-write is an
  # error).
  script.add(emitInstallMirrorReadOnlyEnforcement(dstUsrRoot))
  let argv = @["sh", "-c", script]
  let stageId = "install-mirror-" & sanitizeStageCopyName(packageName)
  let packageVersion = block:
    let versions = registeredVersions(packageName)
    if versions.len > 0: versions[^1].version else: ""
  let cacheIdentity = sourceCacheEntryIdentity(
    projectRoot, packageName, packageVersion, conventionTag)
  # M9.R.15q.5.1 — thread every declared dep onto the install-mirror's
  # tool-identity-ref list so the engine populates ``LD_LIBRARY_PATH``
  # (and the rest of the auxiliary search-path channels) from each
  # dep's ``libraryPathList`` at fork time. The RPATH patch script
  # (``m9r14fEmitRpathPatchScript``) consumes ``$LD_LIBRARY_PATH`` and
  # folds every existing dir into the embedded RPATH so nix-stub-resolved
  # deps (libltdl, hwdata, libxdmcp, ...) reach the patched ELF without
  # the install-mirror having to enumerate ``/nix/store`` paths itself.
  let mirrorToolRefs = installMirrorToolIdentityRefs(packageName,
    registeredNativeBuildDeps(packageName) & registeredBuildDeps(packageName) &
    registeredRuntimeDeps(packageName))
  var mirrorOutputs = @[stampPath]
  if publishVersion.len > 0:
    mirrorOutputs.add(realizationInfoPath(recipesRoot, recipeName))
  discard buildAction(
    id = stageId,
    call = inlineExecCall(argv),
    deps = @[installEdge.id],
    inputs = installEdge.outputs,
    outputs = mirrorOutputs,
    pool = "compile",
    dependencyPolicy = dependencyPolicy,
    commandStatsId = "autotools_package.install_mirror",
    toolIdentityRefs = mirrorToolRefs,
    publishToBinaryCache = true,
    cacheEntryIdentity = some(cacheIdentity),
    declaredOutputs = @[dstUsrRoot])

proc m9r14dPascalToKebab*(value: string): string =
  ## DSL-port M9.R.14d.7c — convert ``libwaylandClient`` → ``libwayland-client``.
  ## meson packages name their shared libraries in kebab-case
  ## (``libwayland-client.so``) while recipes commonly declare them
  ## in PascalCase (``library libwaylandClient:``). The probe order
  ## consumes both forms.
  result = ""
  for i, ch in value:
    if ch in {'A' .. 'Z'} and i > 0 and value[i - 1] notin {'-', '_'}:
      result.add('-')
      result.add(chr(ord(ch) - ord('A') + ord('a')))
    elif ch in {'A' .. 'Z'}:
      result.add(chr(ord(ch) - ord('A') + ord('a')))
    else:
      result.add(ch)

proc m9r14fPascalToSnake*(value: string): string =
  ## DSL-port M9.R.14f.9 — convert ``libdrmAmdgpu`` → ``libdrm_amdgpu``.
  ## libdrm / mesa-style libraries use snake_case for the SONAME suffix
  ## (``libdrm_amdgpu.so`` / ``libdrm_nouveau.so``) while recipes
  ## commonly declare them in PascalCase. Mirrors
  ## ``m9r14dPascalToKebab`` but inserts ``_`` instead of ``-``.
  result = ""
  for i, ch in value:
    if ch in {'A' .. 'Z'} and i > 0 and value[i - 1] notin {'-', '_'}:
      result.add('_')
      result.add(chr(ord(ch) - ord('A') + ord('a')))
    elif ch in {'A' .. 'Z'}:
      result.add(chr(ord(ch) - ord('A') + ord('a')))
    else:
      result.add(ch)

proc m9r14dPascalToKebabWithDigits*(value: string): string =
  ## DSL-port M9.R.14d.7d — extension of `m9r14dPascalToKebab` that
  ## also inserts ``-`` at letter-↔-digit transitions. Pixman names its
  ## SONAME ``libpixman-1.so`` while the recipe declares ``libpixman1``
  ## (the trailing digit is the SOVERSION). Used as a fallback probe so
  ## the existing kebab form (e.g. ``libwayland-client``) keeps its
  ## priority.
  result = ""
  for i, ch in value:
    if i > 0:
      let prev = value[i - 1]
      let prevAlpha = prev in {'a' .. 'z', 'A' .. 'Z'}
      let prevDigit = prev in {'0' .. '9'}
      let curUpper = ch in {'A' .. 'Z'}
      let curDigit = ch in {'0' .. '9'}
      if (curUpper and prevAlpha and prev notin {'-', '_'}) or
         (curDigit and prevAlpha) or
         (curUpper and prevDigit):
        result.add('-')
    if ch in {'A' .. 'Z'}:
      result.add(chr(ord(ch) - ord('A') + ord('a')))
    else:
      result.add(ch)

proc emitAutotoolsStageCopy(installEdge: BuildActionDef;
                            buildDir, destdir, packageName, kind, name: string;
                            dependencyPolicy: BuildActionDependencyPolicy;
                            sourceName: string) =
  ## Emit a single stage-copy action that copies the installed
  ## artefact at ``destdir/usr/{bin,lib}/<name>`` into the canonical
  ## ``<projectRoot>/.repro/output/<name>/<name>`` location so the
  ## from-source resolver can find it. Idempotent — guarded by the
  ## ``autotoolsStageCopyEmitted`` flag so a recipe that calls
  ## ``pkg.executable("autoconf")`` multiple times only emits the
  ## stage-copy once.
  let projectRoot = activeProviderProjectRoot()
  if projectRoot.len == 0:
    # Unit-test mode: no provider project root means no on-disk path
    # to stage into. Defer to the legacy "thin handle only" behaviour.
    return
  let flagKey = stageCopyEmittedKey(packageName, kind, name)
  if stageCopyEmitted.len == 0:
    stageCopyEmitted = initHashSet[string]()
  if flagKey in stageCopyEmitted:
    return
  stageCopyEmitted.incl(flagKey)
  let outputDir = projectRoot / ".repro" / "output" /
    targetKeyedOutputName(name)
  createDir(outputDir)
  let outputPath = outputDir / name
  let escapedOut = outputPath.replace("\\", "/").replace("\"", "\\\"")
  let escapedOutDir = outputDir.replace("\\", "/").replace("\"", "\\\"")
  let effectiveDestRoot =
    if buildDir.len > 0: buildDir & "/" & destdir
    else: destdir
  let installPrefix = effectiveDestRoot & "/usr/" & (if kind ==
      "library": "lib" else: "bin")
  let escapedSrcDir = installPrefix.replace("\\", "/").replace("\"", "\\\"")
  let effectiveSourceName =
    if sourceName.len > 0: sourceName
    else: name
  let escapedName = effectiveSourceName.replace("\"", "\\\"")
  # Probe order: <prefix>/<name>, <prefix>/<name>.exe (cross-build
  # safety), <prefix>/lib<name>.so (library shape).
  var script = "set -e; mkdir -p \"" & escapedOutDir & "\"; "
  if kind == "library":
    # Library: probe several common autotools / meson naming patterns.
    # The DSL allows the recipe author to declare ``library libExpat:``
    # while the actual file is ``libexpat.so`` (autotools lowercases +
    # prefixes ``lib``); meson uses kebab-case so ``library
    # libwaylandClient:`` maps to ``libwayland-client.so``. The probe
    # order:
    #   1. lib<name>.so          (exact-case)
    #   2. lib<lowerName>.so     (autotools convention — case-folded)
    #   3. <kebabName>.so        (meson kebab-case, with `lib` prefix
    #                             collapsed when the recipe already wrote
    #                             it — `libwaylandClient` → `libwayland-client`)
    #   4. <name>.so             (no lib- prefix, exact-case)
    #   5. <lowerName>.so        (no lib- prefix, case-folded)
    #   6. lib<name>.a / lib<lowerName>.a (static archive fallbacks)
    const isMac = defined(macosx)
    const isWindows = defined(windows)
    const libExt =
      when isMac: ".dylib"
      elif isWindows: ".dll"
      else: ".so"

    proc dashGlob(dir, stem: string): string =
      dir & "/lib" & stem & "\"-*" & libExt

    proc bareDashGlob(dir, stem: string): string =
      dir & "/" & stem & "\"-*" & libExt

    proc dotGlob(dir, stem: string): string =
      if isMac:
        dir & "/lib" & stem & ".\"*\"" & libExt & "\""
      else:
        dir & "/lib" & stem & ".so.\"*"

    let escapedLowerName = effectiveSourceName.toLowerAscii.replace("\"", "\\\"")
    let kebabName = m9r14dPascalToKebab(effectiveSourceName).replace("\"", "\\\"")
    let kebabDigitsName =
      m9r14dPascalToKebabWithDigits(effectiveSourceName).replace("\"", "\\\"")
    # M9.R.14f.9 — snake_case probe for libdrm / mesa-style naming
    # where ``libdrmAmdgpu`` maps to ``libdrm_amdgpu.so``.
    let snakeName = m9r14fPascalToSnake(effectiveSourceName).replace("\"", "\\\"")
    # M9.R.14g.7 — strip a leading ``lib`` prefix from the DSL name so
    # recipes that already wrote ``library libGModule:`` (the DSL
    # convention) probe the same file shapes recipes using bare
    # ``library glib2:`` shapes do. Without this strip, the lib<name>
    # probe becomes ``liblibGModule.so`` (double-lib) and misses the
    # upstream ``libgmodule-2.0.so``.
    proc stripLibPrefix(value: string): string =
      if value.len > 3 and value[0 .. 2].toLowerAscii == "lib":
        value[3 ..< value.len]
      else:
        value
    let strippedName = stripLibPrefix(effectiveSourceName).replace("\"", "\\\"")
    let strippedLowerName = strippedName.toLowerAscii
    let strippedKebab = m9r14dPascalToKebab(
      stripLibPrefix(effectiveSourceName)).replace("\"", "\\\"")
    let strippedKebabDigits = m9r14dPascalToKebabWithDigits(
      stripLibPrefix(effectiveSourceName)).replace("\"", "\\\"")
    let strippedSnake = m9r14fPascalToSnake(
      stripLibPrefix(effectiveSourceName)).replace("\"", "\\\"")
    when isWindows:
      # PE/COFF runtime libraries install under bindir; their import
      # libraries remain under libdir. Prefer the runtime DLL and retain the
      # import library as a fallback for packages that intentionally omit it.
      let windowsBinDir =
        (effectiveDestRoot & "/usr/bin").replace("\\", "/").replace("\"", "\\\"")
      script.add("for candidate in ")
      script.add("\"" & windowsBinDir & "/" & escapedName & libExt & "\" ")
      script.add("\"" & windowsBinDir & "/" & escapedLowerName & libExt & "\" ")
      script.add("\"" & windowsBinDir & "/" & kebabName & libExt & "\" ")
      script.add("\"" & windowsBinDir & "/" & snakeName & libExt & "\" ")
      if strippedName != effectiveSourceName:
        script.add("\"" & windowsBinDir & "/lib" & strippedName & libExt & "\" ")
        script.add("\"" & windowsBinDir & "/lib" & strippedLowerName & libExt & "\" ")
        if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
          script.add("\"" & windowsBinDir & "/lib" & strippedKebab & libExt & "\" ")
        if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
            strippedSnake != strippedKebab:
          script.add("\"" & windowsBinDir & "/lib" & strippedSnake & libExt & "\" ")
      script.add("; do if [ -f \"$candidate\" ]; then cp -fL \"$candidate\" \"" &
          escapedOut & "\"; exit 0; fi; done; ")
      script.add("first=$(ls -1 \"" & dashGlob(windowsBinDir,
          strippedLowerName) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); ")
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            windowsBinDir, strippedKebab) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); fi; ")
      script.add("if [ -n \"$first\" ]; then cp -fL \"$first\" \"" &
          escapedOut & "\"; exit 0; fi; ")
      script.add("for candidate in ")
      script.add("\"" & escapedSrcDir & "/lib" & strippedName & ".dll.a\" ")
      script.add("\"" & escapedSrcDir & "/lib" & strippedLowerName & ".dll.a\" ")
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("\"" & escapedSrcDir & "/lib" & strippedKebab & ".dll.a\" ")
      if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
          strippedSnake != strippedKebab:
        script.add("\"" & escapedSrcDir & "/lib" & strippedSnake & ".dll.a\" ")
      script.add("; do if [ -f \"$candidate\" ]; then cp -fL \"$candidate\" \"" &
          escapedOut & "\"; exit 0; fi; done; ")
    script.add("for candidate in ")
    script.add("\"" & escapedSrcDir & "/lib" & escapedName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/lib" & escapedLowerName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/" & kebabName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/" & kebabDigitsName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/" & snakeName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/" & escapedName & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/" & escapedLowerName & libExt & "\" ")
    # M9.R.14g.7 — stripped-prefix variants for ``library libFoo:`` shapes.
    if strippedName != effectiveSourceName:
      script.add("\"" & escapedSrcDir & "/lib" & strippedName & libExt & "\" ")
      script.add("\"" & escapedSrcDir & "/lib" & strippedLowerName & libExt & "\" ")
      # M9.R.14h.8 — kebab + snake variants on the stripped form so
      # ``libJsonC`` -> ``lib<json-c>.so`` and ``libGdkPixbuf`` ->
      # ``lib<gdk_pixbuf>.so`` resolve as plain ``.so`` shapes (the
      # version-suffix glob below handles the ``-N.M.so`` variants).
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("\"" & escapedSrcDir & "/lib" & strippedKebab & libExt & "\" ")
      # M9.R.15e.2 — kebab-with-digits stripped variant so PascalCase
      # names with trailing digits resolve to the upstream SONAME shape.
      # ``libGtk4`` -> stripped ``Gtk4`` -> kebabDigits ``gtk-4`` ->
      # probe ``libgtk-4.so`` (matches gtk4's upstream layout).
      if strippedKebabDigits.len > 0 and
          strippedKebabDigits != strippedLowerName and
          strippedKebabDigits != strippedKebab:
        script.add("\"" & escapedSrcDir & "/lib" & strippedKebabDigits &
            libExt & "\" ")
      if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
          strippedSnake != strippedKebab:
        script.add("\"" & escapedSrcDir & "/lib" & strippedSnake & libExt & "\" ")
    script.add("\"" & escapedSrcDir & "/lib" & escapedName & ".a\" ")
    script.add("\"" & escapedSrcDir & "/lib" & escapedLowerName & ".a\" ")
    script.add("\"" & escapedSrcDir & "/" & kebabName & ".a\" ")
    script.add("\"" & escapedSrcDir & "/" & kebabDigitsName & ".a\" ")
    # The static shapes a DSL name that already carries the ``lib`` prefix
    # maps to -- ``library libCrypto:`` is ``libcrypto.a`` -- mirroring the
    # stripped shared-object probes above. Without these a static-only
    # build (a cross build for a static-musl target, ReproOS-Add-On-Mode
    # A15) probed ``liblibcrypto.a`` and nothing else, and the stage copy
    # reported "no library candidate" for a library that was there.
    if strippedName != effectiveSourceName:
      script.add("\"" & escapedSrcDir & "/lib" & strippedName & ".a\" ")
      script.add("\"" & escapedSrcDir & "/lib" & strippedLowerName & ".a\" ")
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("\"" & escapedSrcDir & "/lib" & strippedKebab & ".a\" ")
      if strippedKebabDigits.len > 0 and
          strippedKebabDigits != strippedLowerName and
          strippedKebabDigits != strippedKebab:
        script.add("\"" & escapedSrcDir & "/lib" & strippedKebabDigits & ".a\" ")
      if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
          strippedSnake != strippedKebab:
        script.add("\"" & escapedSrcDir & "/lib" & strippedSnake & ".a\" ")
    script.add("; do if [ -f \"$candidate\" ]; then cp -fL \"$candidate\" \"" &
        escapedOut & "\"; exit 0; fi; done; ")
    # M9.R.14g.3 — version-suffix glob fallback for libraries that meson
    # builds with `soversion = '0.19'` and similar (wlroots, gtk-3,
    # libfoo-2.0, ...). The literal probe above only matches
    # `lib<name>.so` shapes; this glob covers `lib<name>-<version>.so`
    # where the version is baked into the SONAME stem rather than as a
    # `.so.<X>` suffix. We sort `LC_ALL=C` and take the FIRST match to
    # stay deterministic; multiple matches in the same directory would
    # be a packaging anomaly we'd surface in the upstream recipe.
    script.add("first=$(ls -1 \"" & dashGlob(escapedSrcDir, escapedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); ")
    script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
        escapedSrcDir, escapedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & bareDashGlob(
        escapedSrcDir, kebabName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    # M9.R.15q.11.5 — dot-versioned SONAME fallback. The DASH-version
    # globs above match ``lib<name>-2.0.so`` (meson soversion +
    # libfoo-2.0 family) but the canonical Linux SONAME convention is
    # ``lib<name>.so.<X>[.Y[.Z]]`` (e.g. libKGlobalAccelD.so.6.2.5,
    # libwayland-client.so.0.25.0). Many KDE/Plasma upstreams install
    # ONLY the dot-versioned ``lib<name>.so.<X>`` symlink + the real
    # ``lib<name>.so.<X>.<Y>.<Z>`` file WITHOUT a bare ``lib<name>.so``
    # — so the literal probe AND the dash-version glob both miss it.
    # Prefer the shortest (typically the major-version symlink, e.g.
    # ``libKGlobalAccelD.so.6``) for the staged copy. We use ``-V`` for
    # version-sort so ``so.10`` doesn't sort before ``so.2``.
    script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dotGlob(
        escapedSrcDir, escapedName) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); fi; ")
    script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dotGlob(
        escapedSrcDir, escapedLowerName) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); fi; ")
    # M9.R.15q.11.6 — dot-versioned strippedName variant. The recipe
    # spells the artifact ``libKGlobalAccelD`` (with the ``lib`` prefix)
    # which combined with the literal ``lib`` prefix in
    # ``escapedSrcDir/lib<escapedName>.so.*`` produces
    # ``liblibKGlobalAccelD.so.*`` -- the DOUBLE-lib-prefix isn't what
    # upstream installs.  The strippedName drops one of the two libs
    # so the glob becomes ``libKGlobalAccelD.so.*`` and matches the
    # real install.
    if strippedName != effectiveSourceName:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dotGlob(
          escapedSrcDir, strippedName) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); fi; ")
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dotGlob(
          escapedSrcDir, strippedLowerName) & " 2>/dev/null | LC_ALL=C sort -V | head -n1); fi; ")
    # M9.R.14g.7 — stripped-prefix glob variants (libgmodule-2.0.so etc.)
    if strippedName != effectiveSourceName:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, strippedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, strippedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    # M9.R.14g.8 — letters-only glob. ``libGlib2`` -> ``glib`` (strip
    # ``lib`` + drop trailing digits) -> glob ``libglib-*.so`` matches
    # upstream ``libglib-2.0.so`` where the soversion ``2.0`` contains a
    # ``.`` that simple kebab-digit conversion can't represent.
    proc lettersOnlyLower(value: string): string =
      for ch in value:
        if ch in {'a' .. 'z'}:
          result.add(ch)
        elif ch in {'A' .. 'Z'}:
          result.add(chr(ord(ch) - ord('A') + ord('a')))
    let lettersOnly = lettersOnlyLower(stripLibPrefix(effectiveSourceName))
    if lettersOnly.len > 0 and lettersOnly != strippedLowerName:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, lettersOnly) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    # M9.R.14h.7 — snake-case version-suffix glob for libraries like
    # ``libgdk_pixbuf-2.0.so`` whose upstream SONAME uses an underscore
    # between the project segments while the DSL writes the artifact as
    # ``libgdkPixbuf``.  Without this probe the version-suffix walk
    # only tries ``libgdkPixbuf-*.so`` / ``libgdkpixbuf-*.so`` and
    # misses ``libgdk_pixbuf-2.0.so`` outright.
    if strippedSnake.len > 0 and strippedSnake != strippedLowerName:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, strippedSnake) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    # M9.R.14h.8 — kebab stripped version-suffix glob for libraries like
    # ``libjson-c.so`` where the recipe writes ``libJsonC`` -> stripped
    # ``JsonC`` -> kebab ``json-c`` -> glob ``libjson-c-*.so``.
    if strippedKebab.len > 0 and strippedKebab != strippedLowerName and
        strippedKebab != strippedSnake:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, strippedKebab) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    # M9.R.15e.2 — kebab-with-digits stripped version-suffix glob for
    # PascalCase names whose digit suffix is the SOVERSION separator.
    # ``libGtk4`` -> stripped ``Gtk4`` -> kebabDigits ``gtk-4`` ->
    # glob ``libgtk-4-*.so`` (gtk-4 ships ``libgtk-4.so`` AND
    # ``libgtk-4.so.<X>`` — the plain-name probe handles the former; the
    # glob handles version-suffix variants like ``libgtk-4-extras.so``).
    if strippedKebabDigits.len > 0 and
        strippedKebabDigits != strippedLowerName and
        strippedKebabDigits != strippedKebab and
        strippedKebabDigits != strippedSnake:
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          escapedSrcDir, strippedKebabDigits) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
    script.add("if [ -n \"$first\" ]; then cp -fL \"$first\" \"" & escapedOut & "\"; exit 0; fi; ")
    # M9.R.14g.7 — many recipes write ``library libGModule:`` but the
    # upstream library lives under ``lib/x86_64-linux-gnu/`` or
    # ``lib64/`` instead of ``lib/``. Probe both common multi-arch
    # subdirs as a last-resort fallback so x86_64 cmake recipes
    # publishing under ``lib64/`` (e.g. json-c, gobject-introspection)
    # don't fail stage-copy.
    let lib64Dir = escapedSrcDir.replace("/usr/lib", "/usr/lib64")
    if lib64Dir != escapedSrcDir:
      script.add("for candidate in ")
      script.add("\"" & lib64Dir & "/lib" & escapedName & libExt & "\" ")
      script.add("\"" & lib64Dir & "/lib" & escapedLowerName & libExt & "\" ")
      # M9.R.14h.8 — kebab+snake stripped variants on lib64 too.
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("\"" & lib64Dir & "/lib" & strippedKebab & libExt & "\" ")
      # M9.R.15e.2 — kebab-with-digits stripped variant on lib64 (gtk4).
      if strippedKebabDigits.len > 0 and
          strippedKebabDigits != strippedLowerName and
          strippedKebabDigits != strippedKebab:
        script.add("\"" & lib64Dir & "/lib" & strippedKebabDigits & libExt & "\" ")
      if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
          strippedSnake != strippedKebab:
        script.add("\"" & lib64Dir & "/lib" & strippedSnake & libExt & "\" ")
      if strippedName != effectiveSourceName:
        script.add("\"" & lib64Dir & "/lib" & strippedName & libExt & "\" ")
        script.add("\"" & lib64Dir & "/lib" & strippedLowerName & libExt & "\"; ")
      else:
        script.add("\"" & lib64Dir & "/lib" & escapedLowerName & libExt & "\"; ")
      script.add("do if [ -f \"$candidate\" ]; then cp -fL \"$candidate\" \"" &
          escapedOut & "\"; exit 0; fi; done; ")
      script.add("first=$(ls -1 \"" & dashGlob(lib64Dir, escapedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); ")
      script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
          lib64Dir, escapedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      if strippedName != effectiveSourceName:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, strippedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, strippedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      # M9.R.14h.8 — kebab + snake stripped version-suffix globs on lib64.
      if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, strippedKebab) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      # M9.R.15e.2 — kebab-with-digits stripped version-suffix glob on lib64.
      if strippedKebabDigits.len > 0 and
          strippedKebabDigits != strippedLowerName and
          strippedKebabDigits != strippedKebab and
          strippedKebabDigits != strippedSnake:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, strippedKebabDigits) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
          strippedSnake != strippedKebab:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, strippedSnake) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      if lettersOnly.len > 0 and lettersOnly != strippedLowerName:
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            lib64Dir, lettersOnly) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
      script.add("if [ -n \"$first\" ]; then cp -fL \"$first\" \"" &
          escapedOut & "\"; exit 0; fi; ")
    # M9.R.15e.9 — some autotools projects (Linux-PAM, glibc, util-linux's
    # libuuid path) hardcode ``libdir=/lib64`` in their configure.ac
    # regardless of ``--prefix``, so the .so files install to
    # ``<destdir>/lib64/`` (no ``/usr/`` segment).  Walk both bare
    # ``<destdir>/lib`` and ``<destdir>/lib64`` as a last-resort probe
    # AFTER the ``usr/lib`` + ``usr/lib64`` checks have failed.
    #
    # We re-use the install root above ``/usr`` by stripping ``/usr/lib``
    # off escapedSrcDir; this gives the destdir root which we then walk
    # for ``/lib`` + ``/lib64`` directly.
    var destdirRoot = ""
    if escapedSrcDir.endsWith("/usr/lib"):
      destdirRoot = escapedSrcDir[0 ..< (escapedSrcDir.len - "/usr/lib".len)]
    if destdirRoot.len > 0:
      for bareDir in ["/lib64", "/lib"]:
        let dirPath = destdirRoot & bareDir
        # Plain candidates.
        script.add("for candidate in ")
        script.add("\"" & dirPath & "/lib" & escapedName & libExt & "\" ")
        script.add("\"" & dirPath & "/lib" & escapedLowerName & libExt & "\" ")
        if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
          script.add("\"" & dirPath & "/lib" & strippedKebab & libExt & "\" ")
        if strippedKebabDigits.len > 0 and
            strippedKebabDigits != strippedLowerName and
            strippedKebabDigits != strippedKebab:
          script.add("\"" & dirPath & "/lib" & strippedKebabDigits & libExt & "\" ")
        if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
            strippedSnake != strippedKebab:
          script.add("\"" & dirPath & "/lib" & strippedSnake & libExt & "\" ")
        if strippedName != effectiveSourceName:
          script.add("\"" & dirPath & "/lib" & strippedName & libExt & "\" ")
          script.add("\"" & dirPath & "/lib" & strippedLowerName & libExt & "\"; ")
        else:
          script.add("\"" & dirPath & "/lib" & escapedLowerName & libExt & "\"; ")
        script.add("do if [ -f \"$candidate\" ]; then cp -fL \"$candidate\" \"" &
            escapedOut & "\"; exit 0; fi; done; ")
        # Version-suffix glob.
        script.add("first=$(ls -1 \"" & dashGlob(dirPath, escapedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); ")
        script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
            dirPath, escapedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        if strippedName != effectiveSourceName:
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, strippedName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, strippedLowerName) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        if strippedKebab.len > 0 and strippedKebab != strippedLowerName:
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, strippedKebab) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        if strippedKebabDigits.len > 0 and
            strippedKebabDigits != strippedLowerName and
            strippedKebabDigits != strippedKebab and
            strippedKebabDigits != strippedSnake:
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, strippedKebabDigits) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        if strippedSnake.len > 0 and strippedSnake != strippedLowerName and
            strippedSnake != strippedKebab:
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, strippedSnake) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        if lettersOnly.len > 0 and lettersOnly != strippedLowerName:
          script.add("if [ -z \"$first\" ]; then first=$(ls -1 \"" & dashGlob(
              dirPath, lettersOnly) & " 2>/dev/null | LC_ALL=C sort | head -n1); fi; ")
        script.add("if [ -n \"$first\" ]; then cp -fL \"$first\" \"" &
            escapedOut & "\"; exit 0; fi; ")
    script.add("echo \"autotools_package stage-copy: no library candidate for " &
        escapedName & " under " & escapedSrcDir & "\" >&2; exit 1")
  else:
    # Executable: probe bare name; also try .exe for cross-builds and
    # kebab-case (meson convention — recipe declares
    # ``executable waylandScanner`` while meson installs
    # ``wayland-scanner``).
    let kebabName = m9r14dPascalToKebab(name).replace("\"", "\\\"")
    # M9.R.14f.11 — recipes sometimes append a disambiguating suffix
    # like ``Bin`` / ``CLI`` / ``Cmd`` / ``Tool`` to the DSL artifact
    # identifier so the slot doesn't collide with the recipe's library
    # of the same upstream name (e.g. libinput recipe has
    # ``library libinput`` + ``executable libinputBin`` but upstream
    # installs the CLI as bare ``libinput``). Probe the suffix-
    # stripped form as a fallback.
    var strippedName = name
    # M9.R.15q.12.4 — also strip ``Init`` so ``systemdInit`` (the
    # systemd recipe's renamed slot for the bare-``systemd`` upstream
    # init binary) probes for ``systemd`` under the candidate dirs.
    # The recipe renames the slot to avoid colliding with the
    # ``systemd`` package-name prefix (per the sddm / sddmGreeter
    # disambiguation convention).
    # M9.R.15q.12.5 — also strip ``Daemon`` so ``pipewireDaemon``
    # probes for the bare ``pipewire`` binary name (same renaming
    # convention as systemdInit).
    for suffix in ["Bin", "CLI", "Cli", "Cmd", "Tool", "Exe", "Init", "Daemon"]:
      if strippedName.endsWith(suffix) and strippedName.len > suffix.len:
        strippedName = strippedName[0 ..< (strippedName.len - suffix.len)]
        break
    let strippedEscaped = strippedName.replace("\"", "\\\"")
    let strippedKebab =
      m9r14dPascalToKebab(strippedName).replace("\"", "\\\"")
    # M9.R.15m.6 — system daemons (udevd, sshd, kmodd, etc.) install
    # to ``usr/sbin`` rather than ``usr/bin``. Build the candidate dir
    # list as ``usr/bin`` first (canonical), then fall back to
    # ``usr/sbin`` so recipes don't need to special-case the install
    # path. The destdir-relative install root is ``effectiveDestRoot``;
    # we already used ``installPrefix = effectiveDestRoot & "/usr/bin"``
    # above, so derive ``sbinSrcDir`` parallel to it here.
    let sbinSrcDir = (effectiveDestRoot & "/usr/sbin").replace("\\",
        "/").replace("\"", "\\\"")
    # Some upstream autotools projects deliberately install essential
    # boot utilities into DESTDIR /bin and /sbin even with --prefix=/usr.
    # util-linux is the canonical example.
    let rootBinSrcDir = (effectiveDestRoot & "/bin").replace("\\", "/").replace(
        "\"", "\\\"")
    let rootSbinSrcDir = (effectiveDestRoot & "/sbin").replace("\\",
        "/").replace("\"", "\\\"")
    # M9.R.15q.11.4 — KDE Plasma daemons (kglobalacceld, kactivitymanagerd,
    # etc.) install under ``$libdir/libexec/`` per Qt6's INSTALL_LIBEXECDIR
    # convention; some upstreams use ``$prefix/libexec/`` directly. Probe
    # both shapes after the canonical $bindir + $sbindir.
    let libexecSrcDir = (effectiveDestRoot & "/usr/libexec").replace("\\",
        "/").replace("\"", "\\\"")
    let libLibexecSrcDir = (effectiveDestRoot & "/usr/lib/libexec").replace(
        "\\", "/").replace("\"", "\\\"")
    # M9.R.15q.12.4 — systemd's daemons (``systemd``, ``systemd-logind``,
    # ``systemd-journald``, ``systemd-udevd``) install under
    # ``$libdir/systemd/`` (the systemd-private libexec convention).
    # Without this entry, the autotools_package executable stage-copy
    # for systemdInit/systemdLogind fails with "no executable candidate"
    # even though the binary IS in the install tree. Probe this AFTER
    # the canonical $bindir + $sbindir + $libexec dirs so non-systemd
    # recipes that happen to ship a same-named file under $libdir/X/
    # don't get mis-routed.
    let libSystemdSrcDir = (effectiveDestRoot & "/usr/lib/systemd").replace(
        "\\", "/").replace("\"", "\\\"")
    # M9.R.27.2 — polkit installs its daemon + helper binaries under
    # ``$libdir/polkit-1/`` (the polkit-private libexec convention).
    # Without this entry, the autotools_package executable stage-copy
    # for polkitd / polkit-agent-helper-1 fails with "no executable
    # candidate" even though the binaries ARE in the install tree at
    # /usr/lib/polkit-1/polkitd + /usr/lib/polkit-1/polkit-agent-helper-1.
    # Probe this AFTER the canonical $bindir + $sbindir + $libexec dirs.
    let libPolkit1SrcDir = (effectiveDestRoot & "/usr/lib/polkit-1").replace(
        "\\", "/").replace("\"", "\\\"")
    let candidateDirs = @[escapedSrcDir, sbinSrcDir, rootBinSrcDir,
      rootSbinSrcDir, libexecSrcDir, libLibexecSrcDir, libSystemdSrcDir,
      libPolkit1SrcDir]
    # M9.R.15q.7.9 — also probe snake_case form. The kebab probe
    # covers ``kwinWayland`` → ``kwin-wayland`` but kwin upstream
    # installs ``kwin_wayland`` (snake_case underscore). The library
    # case at line ~1361 already probes m9r14fPascalToSnake; mirror
    # that here for executables.
    let snakeName = m9r14fPascalToSnake(name).replace("\"", "\\\"")
    let strippedSnake = m9r14fPascalToSnake(strippedName).replace("\"", "\\\"")
    # Start from an empty destination. Under MSYS a copy whose source
    # resolved to `<n>.exe` writes `<out>.exe` even when a literal `<out>`
    # from an earlier run is present, and the listing below then sees
    # `<out>` and leaves it -- the declared output would keep the
    # previous build's bytes. Removing both names first makes every run
    # write the declared output afresh.
    script.add("rm -f \"" & escapedOut & "\" \"" & escapedOut & ".exe\"; ")
    var first = true
    for dir in candidateDirs:
      let leader = (if first: "if" else: "elif")
      script.add(leader & " [ -f \"" & dir & "/" & escapedName & "\" ]; then ")
      script.add("cp -fL \"" & dir & "/" & escapedName & "\" \"" & escapedOut &
          "\"; chmod +x \"" & escapedOut & "\"; ")
      script.add("elif [ -f \"" & dir & "/" & kebabName & "\" ]; then ")
      script.add("cp -fL \"" & dir & "/" & kebabName & "\" \"" & escapedOut &
          "\"; chmod +x \"" & escapedOut & "\"; ")
      if snakeName != kebabName and snakeName != name:
        script.add("elif [ -f \"" & dir & "/" & snakeName & "\" ]; then ")
        script.add("cp -fL \"" & dir & "/" & snakeName & "\" \"" & escapedOut &
            "\"; chmod +x \"" & escapedOut & "\"; ")
      if strippedName != effectiveSourceName:
        script.add("elif [ -f \"" & dir & "/" & strippedEscaped & "\" ]; then ")
        script.add("cp -fL \"" & dir & "/" & strippedEscaped & "\" \"" &
            escapedOut & "\"; chmod +x \"" & escapedOut & "\"; ")
        script.add("elif [ -f \"" & dir & "/" & strippedKebab & "\" ]; then ")
        script.add("cp -fL \"" & dir & "/" & strippedKebab & "\" \"" &
            escapedOut & "\"; chmod +x \"" & escapedOut & "\"; ")
        if strippedSnake != strippedKebab and strippedSnake != strippedName:
          script.add("elif [ -f \"" & dir & "/" & strippedSnake & "\" ]; then ")
          script.add("cp -fL \"" & dir & "/" & strippedSnake & "\" \"" &
              escapedOut & "\"; chmod +x \"" & escapedOut & "\"; ")
      # A Windows build installs `<name>.exe`. It is staged under the native
      # name AND under the declared output `<name>`: the engine fails a
      # cacheable action that exits 0 without producing a declared output
      # (Build-Engine-And-Scheduler.md §"A declared output is an
      # obligation"), and this branch used to write only `<name>.exe`.
      script.add("elif [ -f \"" & dir & "/" & escapedName & ".exe\" ]; then ")
      script.add("cp -fL \"" & dir & "/" & escapedName & ".exe\" \"" &
          escapedOut & ".exe\"; ")
      script.add("cp -fL \"" & dir & "/" & escapedName & ".exe\" \"" &
          escapedOut & "\"; ")
      first = false
    script.add("else echo \"autotools_package stage-copy: no executable candidate for " &
        escapedName & " under " & escapedSrcDir & " or " & sbinSrcDir & " or " &
        rootBinSrcDir & " or " & rootSbinSrcDir & " or " & libexecSrcDir &
        " or " & libLibexecSrcDir & " or " & libSystemdSrcDir & " or " &
        libPolkit1SrcDir & "\" >&2; exit 1; fi")
    # MSYS/Cygwin (the `sh` of a Windows build) resolves a bare `<dir>/<n>`
    # to `<dir>/<n>.exe`: the first probe above matches an installed
    # `<n>.exe`, and `cp` then appends the suffix to the destination too,
    # writing `<out>.exe` and never the declared `<out>` -- so the `.exe`
    # branch above is unreachable there (measured with MINGW64 3.6 bash and
    # GNU cp 8.32). The engine fails a cacheable action that exits 0
    # without a declared output (Build-Engine-And-Scheduler.md §"A declared
    # output is an obligation"). Existence tests cannot tell the two names
    # apart under MSYS, so the directory listing (a glob, which yields the
    # real names) decides; the literal name is written through a temporary
    # file, because copying `<out>.exe` onto `<out>` is a copy onto itself.
    # On POSIX `<out>` always exists here and this is a no-op.
    let escapedBase = name.replace("\"", "\\\"")
    script.add("; lit=0; exe=0; for f in \"" & escapedOutDir & "\"/*; do " &
      "case \"${f##*/}\" in \"" & escapedBase & "\") lit=1;; \"" &
      escapedBase & ".exe\") exe=1;; esac; done; " &
      "if [ \"$exe\" = 1 ] && [ \"$lit\" = 0 ]; then " &
      "cp -fL \"" & escapedOut & ".exe\" \"" & escapedOut & ".repro-tmp\" && " &
      "mv -f \"" & escapedOut & ".repro-tmp\" \"" & escapedOut & "\" && " &
      "chmod +x \"" & escapedOut & "\"; fi")
  let argv = @["sh", "-c", script]
  let stageId = "autotools-stage-" & kind & "-" & sanitizeStageCopyName(
      packageName) &
    "-" & sanitizeStageCopyName(name)
  let stageToolRefs =
    if kind == "library": @[
      "sh", "mkdir", "cp", "ls", "sort", "head"]
    else: @["sh", "mkdir", "rm", "cp", "chmod", "mv"]
  discard buildAction(
    id = stageId,
    call = inlineExecCall(argv),
    deps = @[installEdge.id],
    inputs = installEdge.outputs,
    outputs = @[outputPath],
    pool = "compile",
    dependencyPolicy = dependencyPolicy,
    commandStatsId = "autotools_package.stage." & kind,
    # Part of the package's PUBLIC output: a consumer resolves this
    # package's staged artifact through `.repro/output/<name>`. Tagged so its bytes
    # are published with its portable record; untagged, another checkout
    # resolved the whole chain and then executed it anyway, because this
    # sink's outputs could not be put in place (Cache-Scope P3.4).
    publishToBinaryCache = true,
    toolIdentityRefs = stageToolRefs)

proc emitStageCopyAlias(installEdge: BuildActionDef;
                        buildDir, destdir, packageName, aliasName,
                        sourceName: string;
                        dependencyPolicy: BuildActionDependencyPolicy) =
  ## M9.R.15g.1 — emit a stage-copy that copies the installed binary
  ## ``<destdir>/usr/bin/<sourceName>`` into the canonical from-source
  ## resolver path ``.repro/output/<aliasName>/<aliasName>`` so a dep
  ## selector that doesn't match any of the package's own binary names
  ## resolves to one of them by alias.
  ##
  ## Mirrors ``emitAutotoolsStageCopy`` for the executable kind but
  ## uses ``sourceName`` for the probe source and ``aliasName`` for the
  ## destination so the same upstream binary can be staged under
  ## multiple names. Idempotent — keyed by ``(packageName, "executable",
  ## aliasName)`` so repeated declarations only emit one action.
  ## Windows aliases copy and declare the native ``.exe`` directly;
  ## POSIX aliases remain shell launchers into the install-tree mirror.
  let projectRoot = activeProviderProjectRoot()
  if projectRoot.len == 0:
    return
  let flagKey = stageCopyEmittedKey(packageName, "executable", aliasName)
  if stageCopyEmitted.len == 0:
    stageCopyEmitted = initHashSet[string]()
  if flagKey in stageCopyEmitted:
    return
  stageCopyEmitted.incl(flagKey)
  let outputDir = projectRoot / ".repro" / "output" /
    targetKeyedOutputName(aliasName)
  createDir(outputDir)
  let outputPath = outputDir / aliasName
  let escapedOut = outputPath.replace("\\", "/").replace("\"", "\\\"")
  let escapedOutDir = outputDir.replace("\\", "/").replace("\"", "\\\"")
  let effectiveDestRoot =
    if buildDir.len > 0: buildDir & "/" & destdir
    else: destdir
  let escapedSrc = sourceName.replace("\"", "\\\"")
  # M9.R.28.4 — probe usr/bin THEN usr/sbin THEN usr/libexec THEN
  # usr/lib/libexec for the alias source. Filesystem-utility recipes
  # (dosfstools, e2fsprogs, util-linux) install most binaries under
  # /usr/sbin/, not /usr/bin/, so the historical bin-only probe missed
  # them and forced recipes to over-specify install paths.
  let bin = (effectiveDestRoot & "/usr/bin").replace("\\", "/").replace("\"", "\\\"")
  let sbin = (effectiveDestRoot & "/usr/sbin").replace("\\", "/").replace("\"", "\\\"")
  let rootBin = (effectiveDestRoot & "/bin").replace("\\", "/").replace("\"", "\\\"")
  let rootSbin = (effectiveDestRoot & "/sbin").replace("\\", "/").replace("\"", "\\\"")
  let libexec = (effectiveDestRoot & "/usr/libexec").replace("\\", "/").replace(
      "\"", "\\\"")
  let libLibexec = (effectiveDestRoot & "/usr/lib/libexec").replace("\\",
      "/").replace("\"", "\\\"")
  let candidateDirs = [bin, sbin, rootBin, rootSbin, libexec, libLibexec]
  var script = "set -e; mkdir -p \"" & escapedOutDir & "\"; "
  var firstClause = true
  var aliasOutputs: seq[string] = @[]
  when defined(windows):
    let outputExe = outputPath & ".exe"
    let escapedOutputExe = outputExe.replace("\\", "/").replace("\"", "\\\"")
    aliasOutputs.add(outputExe)
    var escapedSourceOutputExe = ""
    if sourceName != aliasName:
      let sourceOutputExe = outputDir / (sourceName & ".exe")
      escapedSourceOutputExe = sourceOutputExe.replace("\\", "/").replace(
        "\"", "\\\"")
      aliasOutputs.add(sourceOutputExe)
    for dir in candidateDirs:
      let leader = (if firstClause: "if" else: "elif")
      script.add(leader & " [ -f \"" & dir & "/" & escapedSrc &
        ".exe\" ]; then ")
      script.add("cp -fL \"" & dir & "/" & escapedSrc & ".exe\" \"" &
        escapedOutputExe & "\"; ")
      if sourceName != aliasName:
        script.add("cp -fL \"" & escapedOutputExe & "\" \"" &
          escapedSourceOutputExe & "\"; ")
      firstClause = false
  else:
    let launchPrefix =
      if sourceName == "g-ir-scanner": "exec env -u PYTHONPATH "
      else: "exec "
    aliasOutputs.add(outputPath)
    for index, dir in candidateDirs:
      let leader = (if firstClause: "if" else: "elif")
      script.add(leader & " [ -f \"" & dir & "/" & escapedSrc &
        "\" ]; then ")
      let installSubdir = ["usr/bin", "usr/sbin", "bin", "sbin",
        "usr/libexec", "usr/lib/libexec"][index]
      script.add("printf '%s\\n' '#!/bin/sh' '" & launchPrefix &
        "\"$(dirname \"$0\")/../install/" & installSubdir & "/" &
        escapedSrc & "\" \"$@\"' > \"" & escapedOut &
        "\"; chmod +x \"" & escapedOut & "\"; ")
      firstClause = false
  script.add("else echo \"executableAlias stage-copy: no source binary " &
      escapedSrc & " under " & bin & " or " & sbin & " or " & rootBin & " or " &
      rootSbin & " or " & libexec & " or " & libLibexec & "\" >&2; exit 1; fi")
  when not defined(windows):
    if sourceName != aliasName:
      let sourceOutput = outputDir / sourceName
      let escapedSourceOutput = sourceOutput.replace("\\", "/").replace(
        "\"", "\\\"")
      script.add("; ln -sfn \"" & aliasName & "\" \"" &
        escapedSourceOutput & "\"")
      aliasOutputs.add(sourceOutput)
  let argv = @["sh", "-c", script]
  let stageId = "autotools-stage-alias-" & sanitizeStageCopyName(packageName) &
    "-" & sanitizeStageCopyName(aliasName)
  let aliasToolRefs =
    when defined(windows): @["sh", "mkdir", "cp"]
    else: @["sh", "mkdir", "cp", "chmod", "ln"]
  discard buildAction(
    id = stageId,
    call = inlineExecCall(argv),
    deps = @[installEdge.id],
    inputs = installEdge.outputs,
    outputs = aliasOutputs,
    pool = "compile",
    dependencyPolicy = dependencyPolicy,
    commandStatsId = "autotools_package.stage.executable_alias",
    # Part of the package's PUBLIC output: a consumer resolves this
    # package's executable alias through `.repro/output/<name>`. Tagged so its bytes
    # are published with its portable record; untagged, another checkout
    # resolved the whole chain and then executed it anyway, because this
    # sink's outputs could not be put in place (Cache-Scope P3.4).
    publishToBinaryCache = true,
    toolIdentityRefs = aliasToolRefs)

# ---------------------------------------------------------------------------
# Slicing methods — AutotoolsPackageResult
# ---------------------------------------------------------------------------

proc executable*(r: AutotoolsPackageResult; name: string): Executable =
  # M9.R.14c.5 — emit a stage-copy action that bridges the autotools
  # DESTDIR install tree (``<buildDir>/<destdir>/usr/bin/<name>``)
  # onto the canonical from-source resolver path
  # (``.repro/output/<name>/<name>``) so consumers of the recipe can
  # resolve the artefact at the location the resolver looks for it.
  emitAutotoolsStageCopy(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "executable", name,
    r.postInstallDependencyPolicy)
  # M9.R.14e.2 — install-tree mirror at the canonical layout-stable
  # location ``.repro/output/install/usr/`` (see ``emitInstallTreeMirror``).
  emitInstallTreeMirror(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "autotools", r.postInstallDependencyPolicy)
  newExecutable(
    install = r.installEdge,
    executableName = name,
    installPrefix = componentPath(r.components, "runtime"))

proc executableAlias*(r: AutotoolsPackageResult; aliasName, sourceName: string):
    Executable =
  ## M9.R.28.4 — autotools-side mirror of ``MesonPackageResult.executableAlias``.
  ## Some autotools projects install binaries whose on-disk names
  ## include characters the PascalToKebab transformer cannot represent
  ## (e.g. ``mkfs.fat``, ``fsck.fat`` — period between the verb and
  ## the filesystem name) so the stock probe shape misses them.
  ## ``executableAlias`` stages the binary at
  ## ``<destdir>/usr/{bin,sbin}/<sourceName>`` under the canonical
  ## ``.repro/output/<aliasName>/<aliasName>`` resolver path, letting
  ## the recipe author bridge the DSL-side name to the upstream
  ## on-disk basename verbatim.
  emitStageCopyAlias(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), aliasName, sourceName,
    r.postInstallDependencyPolicy)
  emitInstallTreeMirror(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "autotools", r.postInstallDependencyPolicy)
  newExecutable(
    install = r.installEdge,
    executableName = aliasName,
    installPrefix = componentPath(r.components, "runtime"))

proc library*(r: AutotoolsPackageResult; name: string): Library =
  emitAutotoolsStageCopy(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "library", name,
    r.postInstallDependencyPolicy)
  emitInstallTreeMirror(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "autotools", r.postInstallDependencyPolicy)
  stagedLibrary(r.installEdge, autotoolsDestRoot(r), r.components)

proc libraryAlias*(r: AutotoolsPackageResult; aliasName, sourceName: string):
    Library =
  ## Stage an upstream library whose installed basename differs from the
  ## package interface name. The install-tree mirror keeps the upstream ABI
  ## filename, while the resolver-facing output uses ``aliasName``.
  emitAutotoolsStageCopy(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "library", aliasName,
    r.postInstallDependencyPolicy, sourceName = sourceName)
  emitInstallTreeMirror(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "autotools", r.postInstallDependencyPolicy)
  stagedLibrary(r.installEdge, autotoolsDestRoot(r), r.components)

proc files*(r: AutotoolsPackageResult; name: string): BuildActionDef =
  discard componentPath(r.components, name)
  r.installEdge

proc installTreeMirror*(r: AutotoolsPackageResult) =
  ## DSL-port M9.R.29.13 — emit ``emitInstallTreeMirror`` for a recipe
  ## that produces NEITHER an executable NOR a library (data-only
  ## packages like ``iana-tzdata``, pure-header packages like
  ## ``xorgproto`` / ``xtrans``). Without an explicit mirror call the
  ## ``build/out/usr`` install tree never lands under
  ## ``.repro/output/install/usr/`` and consumer recipes' M9.R.28.4
  ## pkgconfig-only-package fast-path can't see the .pc / .h files.
  emitInstallTreeMirror(r.installEdge, r.buildDir, r.destdir,
    currentOwningPackage(), "autotools", r.postInstallDependencyPolicy)
