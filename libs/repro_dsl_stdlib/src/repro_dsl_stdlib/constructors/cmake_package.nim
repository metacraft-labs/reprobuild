## DSL-port M9.R.2b — Layer-1 ``cmake_package`` multi-artifact
## constructor.
##
## Internally drives ``cmake.configure`` + ``cmake.build`` +
## ``cmake.install`` and returns a ``CmakePackageResult``.
##
## ## M9.R.12.4 — auto-emit fetch action when recipe declared one
##
## See ``autotools_package`` / ``meson_package`` for the canonical
## rationale. Per-project providers don't dispatch through the
## standard-provider's convention layer, so the fetch action has to be
## emitted from the constructor body for recipes with an explicit
## ``build:`` block.

{.experimental: "callOperator".}

import std/[options, os, strutils]

import repro_project_dsl

import ../types/package_result
import ../packages/cmake as cmake_module
import ../packages/sh as sh_module
import ../active_context
import ../adapters/cross_zig
import ../operations/zig_c

# ---------------------------------------------------------------------------
# Fetch action (M9.R.12.4) — shared shape with ``autotools_package`` /
# ``meson_package``.
# ---------------------------------------------------------------------------

const FetchScratchSubdir = ".repro/fetch"

proc cmakeRuntimeLibraryDirs*(libraryDirs: openArray[string]): seq[string] =
  ## Profiles can propagate libc or Python runtimes through otherwise
  ## unrelated dependencies. Keep those directories in CMake's link-time
  ## search, but do not interpose them on CMake, Ninja, or helper processes.
  ##
  ## The same holds for the line-editing libraries a dynamically linked
  ## /bin/sh loads: Ninja and make run every command through it, and on
  ## NixOS that is a bash linked against its own readline. A source-built
  ## readline older than that one (8.2 against 8.3) made every command fail
  ## with "undefined symbol: rl_completion_rewrite_hook". Build helpers do
  ## not need readline or ncurses, so neither is exported.
  proc isShellRuntime(name: string): bool =
    for lib in ["readline", "ncurses"]:
      if name == lib or name.startsWith(lib & "-"):
        return true
  const storePrefix = "/nix/store/"
  for path in libraryDirs:
    var isCoreRuntime = fileExists(path / "libc.so.6")
    let normalized = path.replace('\\', '/')
    const sourceMarker = "/packages/source/"
    let sourceIndex = normalized.find(sourceMarker)
    if sourceIndex >= 0:
      let packageStart = sourceIndex + sourceMarker.len
      let packageEnd = normalized.find('/', packageStart)
      let packageName =
        if packageEnd < 0: normalized[packageStart .. ^1]
        else: normalized[packageStart ..< packageEnd]
      isCoreRuntime = isCoreRuntime or packageName == "glibc" or
        packageName == "python3" or packageName.startsWith("python3-") or
        isShellRuntime(packageName)
    if path.startsWith(storePrefix):
      let relative = path[storePrefix.len .. ^1]
      let slash = relative.find('/')
      if slash > 0:
        let storeEntry = relative[0 ..< slash]
        let hashSeparator = storeEntry.find('-')
        if hashSeparator >= 0 and hashSeparator + 1 < storeEntry.len:
          let packageName = storeEntry[hashSeparator + 1 .. ^1]
          isCoreRuntime = isCoreRuntime or packageName == "glibc" or
            packageName.startsWith("glibc-") or packageName == "python3" or
            packageName.startsWith("python3-") or
            isShellRuntime(packageName)
    if not isCoreRuntime:
      result.add(path)

proc cmakeFetchActionId(packageName: string): string =
  var sanitized = ""
  for ch in packageName:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      sanitized.add(ch)
    else:
      sanitized.add('_')
  if sanitized.len == 0:
    sanitized = "x"
  "cmake-fetch-" & sanitized

proc maybeEmitFetchAction(packageName, projectRoot, extractedRel: string):
    Option[BuildActionDef] =
  if packageName.len == 0 or projectRoot.len == 0:
    return none(BuildActionDef)
  let spec = registeredFetchSpec(packageName)
  if spec.url.len == 0 or spec.hashHex.len == 0:
    return none(BuildActionDef)
  let scratch = projectRoot / FetchScratchSubdir
  createDir(scratch)
  let stamp = scratch / (spec.hashHex & ".stamp")
  let tarball = scratch / (spec.hashHex & ".tar")
  let extracted = projectRoot / extractedRel
  createDir(parentDir(extracted))
  let hashAlgTag =
    case spec.hashAlg
    of dshaSha256: "sha256"
    of dshaBlake3: "blake3"
  let hashTools = @[sourceFetchHashTool(spec.hashAlg)]
  # M9.R.15q.5.4 — support relative ``file:./vendor/...`` URL form so
  # recipes that vendor a tarball can reference it without baking the
  # host's absolute path into the recipe (mirrors the equivalent
  # autotools_package / meson_package helpers).
  var fetchToolRefs = shellFetchToolIdentityRefs(hashTools,
    copiesDataFile = spec.kind == dfkDataFile,
    archiveUrl = spec.url)
  if vendoredFileRelPath(spec.url).len > 0:
    fetchToolRefs.add("cp")
  let staged = extracted & ".repro-extract-" & spec.hashHex
  var script = "set -e; "
  # SEC-866: no symbolic link on any path this edge changes.
  script.appendNoLinkGuard(projectRoot, [tarball, staged, extracted, stamp])
  script.add("rm -rf " & shellQuotePath(staged) & "; ")
  script.add("mkdir -p " & shellQuotePath(staged) & "; ")
  # SEC-866: the source arrives verified at `tarball` or the edge fails (a
  # vendored file:./ copy, or a download verified under a temporary name).
  script.appendSourceAcquisition(spec, projectRoot, tarball)
  # M9.R.13b.4 — ``--force-local`` so Windows tar (MSYS2 / Git-for-
  # Windows) doesn't interpret ``D:/...`` as a ``host:`` rsh path. See
  # the matching fix in ``autotools_package.nim`` for the full rationale.
  if spec.kind == dfkDataFile:
    script.add("cp -- " & shellQuotePath(tarball) & " " &
      shellQuotePath(staged / "source") & "; ")
  else:
    script.appendTarExtraction(tarball, staged, spec.extractStrip)
  script.add("rm -rf " & shellQuotePath(extracted) & "; ")
  script.add("mv " & shellQuotePath(staged) & " " & shellQuotePath(extracted) & "; ")
  script.appendVerifiedFetchStamp(stamp)
  let argv = @["sh", "-c", script]
  let act = buildAction(
    id = cmakeFetchActionId(packageName),
    call = inlineExecCall(argv),
    inputs = @[],
    outputs = @[stamp],
    pool = "fetch",
    cacheable = false,
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "cmake_package.fetch." & hashAlgTag,
    env = shellFetchRuntimeEnv(),
    networkEscapeHatch = sourceFetchNetworkEscapeHatch(spec),
    stdlibFetchHatch = true,
    toolIdentityRefs = fetchToolRefs)
  some(act)

proc cmakeBuildScript*(libraryDirs, buildArgv: openArray[string];
                       buildStamp: string;
                       exportLibraryPath = true): string =
  ## The ``sh -c`` body of the cmake build and install edges: optionally export
  ## ``libraryDirs`` as ``LD_LIBRARY_PATH`` (see ``exportBuildLibraryPath``
  ## on ``cmake_package``), run ``buildArgv``, then touch the stamp.
  result = "set -e; "
  if exportLibraryPath and libraryDirs.len > 0:
    result.add("export LD_LIBRARY_PATH=\"")
    for i, d in libraryDirs:
      if i > 0: result.add(":")
      result.add(d.replace("\\", "/").replace("\"", "\\\""))
    result.add(":${LD_LIBRARY_PATH:-}\"; ")
  var quoted: seq[string] = @[]
  for a in buildArgv:
    quoted.add("\"" & a.replace("\"", "\\\"") & "\"")
  result.add(quoted.join(" ") & "; ")
  result.add(": > \"" & buildStamp.replace("\\", "/") & "\"")

proc cmakeEffectiveGenerator*(generator: string;
                              nativeRefs: openArray[string]): string =
  ## With no generator named, CMake picks Unix Makefiles and needs a make
  ## the action PATH does not carry when the recipe declared ninja instead.
  if generator.len == 0 and "ninja" in nativeRefs:
    "Ninja"
  else:
    generator

proc cmakeTransitiveLinkerFlags*(zigTarget: bool;
                                 linkLibraryDirs: openArray[string]): string =
  ## The linker flags `cmake_package` appends to `CMAKE_EXE_LINKER_FLAGS` /
  ## `CMAKE_SHARED_LINKER_FLAGS`: binutils' `--copy-dt-needed-entries` plus
  ## an `-rpath-link` per sibling library directory, for transitive
  ## DT_NEEDED resolution (the M9.R.15j.3 note in `cmake_package`). Empty
  ## under a zig target: zig's driver links with lld, which refuses the
  ## first and needs neither (Reprobuild-Standard-Library.md, `cross_zig`).
  if zigTarget:
    return ""
  result = "-Wl,--copy-dt-needed-entries"
  for libDir in linkLibraryDirs:
    result.add(" -Wl,-rpath-link," & libDir)

proc cmake_package*(srcDir: string;
                    buildDir = "build";
                    destdir = "out";
                    prefix = "/usr";
                    generator = "";
                    cacheVars: seq[string] = @[];
                    target = "";
                    extraEnv: seq[(string, string)] = @[];
                    allowSourceWrites = false;
                    srcPatches: seq[string] = @[];
                    freshConfigure = false;
                    exportBuildLibraryPath = true): CmakePackageResult =
  ## Configure → build → install pipeline for an upstream cmake
  ## project. v1 leaves component selection up to the recipe
  ## (``component`` field on the install call); the standard layout
  ## table populated on the result mirrors meson's.
  ##
  ## ``extraEnv`` (M9.R.15q.6.3): per-edge env-var overrides applied
  ## to ALL THREE edges (configure / build / install). The engine
  ## extends the action's spawned-process env with each ``(NAME,
  ## VALUE)`` pair AFTER the M9.R.14e.3 search-path channels are
  ## threaded. Use this when a recipe needs to thread an env var that
  ## the from-source resolver's auto-channel detection misses (e.g.
  ## kwin's PKG_CONFIG_PATH_FOR_TARGET for the libdisplay-info /
  ## wayland-protocols / wayland-scanner trio that pkg_check_modules
  ## probes via the nix-wrapped pkg-config — the wrapper only consults
  ## PKG_CONFIG_PATH_FOR_TARGET, not the bare PKG_CONFIG_PATH, and the
  ## auto-channel doesn't compose for graphs with 70+ deps).
  ##
  ## ``exportBuildLibraryPath`` (default on) bakes every dependency library
  ## directory into the build script's ``LD_LIBRARY_PATH`` for helper
  ## binaries whose RUNPATH cannot find them (see M9.R.15q.13 below).
  ## Ninja and make run each command through ``/bin/sh``, which then loads
  ## those libraries too; where /bin/sh is a dynamically linked bash (NixOS)
  ## a source-built readline older than its own breaks every command with
  ## ``undefined symbol: rl_completion_rewrite_hook``. A recipe whose build
  ## helpers find their libraries through CMake's build RPATH turns it off.
  ##
  ## ``allowSourceWrites`` is an explicit exception for upstream CMake
  ## projects that generate configuration inputs inside their extracted
  ## source tree. The default keeps the source root read-only.
  ##
  ## ``freshConfigure`` discards CMake's cached probes whenever the configure
  ## action executes, including retries after a failed dependency probe. It
  ## does not force an otherwise up-to-date action to run. Recipes enabling
  ## it must require CMake >=3.24; older CMake remains supported by default.
  ##
  ## ## M9.R.14g.6 — inline-exec build + install
  ##
  ## The legacy ``cmake.build(buildDir = ...)`` + ``cmake.install(...)``
  ## paths lowered through the DSL CLI surface with a leading subcommand
  ## literal (``cmake build --build <dir>`` / ``cmake install --install
  ## <dir>``). cmake does NOT accept ``build`` / ``install`` as
  ## subcommand names — its build/install modes are selected by the
  ## ``--build`` / ``--install`` flag itself. The legacy emission failed
  ## with ``CMake Error: Unknown argument --build`` because cmake
  ## consumed ``build`` as a positional source-dir path and then the
  ## ``--build`` flag was unexpected.
  ##
  ## Route both actions through ``inlineExecCall`` so the literal argv
  ## is what cmake actually accepts. Configure stays on the DSL CLI
  ## path because cmake silently tolerates the bogus ``configure``
  ## positional (with a warning), and reworking the configure shape
  ## would require fixing the broader cmake.nim subcommand surface
  ## (cross-cutting + outside this milestone's scope).
  ## ``srcPatches`` (M9.R.15q.10.5): list of ``sed -i`` expressions to
  ## apply to files inside the extracted source tree BEFORE cmake
  ## configure runs. Each entry is a self-contained ``sed -i`` argv
  ## (e.g. ``"sed -i 's/old/new/' src/CMakeLists.txt"``). Use this when
  ## a recipe needs to disable an upstream-required feature that pulls
  ## in a dep we don't ship from-source (the plasma-workspace v1 trip
  ## drops the ``TextEditor`` component from the umbrella
  ## ``find_package(KF6 ... REQUIRED COMPONENTS ...)`` probe + the
  ## ``add_subdirectory(interactiveconsole)`` glue to sidestep
  ## ktexteditor → qt6-speech → qt6-multimedia recipe inflation).
  ##
  ## The patch action runs in the recipe's project root (NOT inside
  ## srcDir), depends on the fetch action's stamp, and writes its own
  ## stamp under ``.repro/build/cmake-patch.stamp`` so the engine's
  ## action-cache fingerprint stays stable across rebuilds.
  # A zig target is threaded through a CMake toolchain file
  # (`adapters/cross_zig`); any other non-native target still refuses.
  let zigTarget = activeZigCrossTarget()
  if zigTarget != nil:
    requireZigDeclared("cmake_package")
  else:
    requireCrossTargetConsulted("cmake_package")
  # A target build's build tree (and the staging tree inside it) is keyed by
  # the target, so a native and a target configure of one recipe never
  # share (and wipe) one tree (CLI/build.md §"Cross Targets: `--target`").
  let buildDir = targetKeyedDir(buildDir)
  let pkgName = currentOwningPackage()
  let projectRoot = activeProviderProjectRoot()
  let effectiveDestRoot =
    if projectRoot.len > 0: projectRoot / buildDir / destdir
    else: destdir
  let effectiveInstallPrefix = effectiveDestRoot & prefix
  let extractedRel = block:
    let raw = registeredFetchSpec(pkgName).extractedRoot
    if raw.len > 0: raw else: "src"
  let fetchActOpt = maybeEmitFetchAction(pkgName, projectRoot, extractedRel)
  var configureAfter: seq[BuildActionDef] = @[]
  var zigToolchainFile = ""
  if zigTarget != nil:
    let wrappers = emitZigCrossWrappersAction(projectRoot, pkgName,
      zigTarget.triple)
    configureAfter.add(wrappers)
    zigToolchainFile = zigCrossWrapperDir(projectRoot, zigTarget.triple) /
      ZigCrossCmakeToolchainName
  var patchActionId = ""
  if fetchActOpt.isSome:
    configureAfter.add(fetchActOpt.get())
  # M9.R.15q.10.5 — when ``srcPatches`` is non-empty, emit a per-recipe
  # source-patch action that runs every ``sed -i`` expression against
  # the extracted source tree, ordered AFTER the fetch action +
  # BEFORE the configure action.
  if srcPatches.len > 0 and projectRoot.len > 0:
    let patchStamp = projectRoot / ".repro" / "build" / "cmake-patch.stamp"
    createDir(parentDir(patchStamp))
    let escapedStamp = patchStamp.replace("\\", "/").replace("\"", "\\\"")
    var script = "set -e; "
    for sedExpr in srcPatches:
      # ``sedExpr`` is a complete ``sh -c`` argv body (e.g.
      # ``sed -i 's/X/Y/' src/foo.txt``). Append in declaration order
      # so subsequent patches see prior edits.
      script.add(sedExpr & "; ")
    script.add(": > \"" & escapedStamp & "\"")
    var patchDeps: seq[string] = @[]
    var patchInputs: seq[string] = @[]
    if fetchActOpt.isSome:
      patchDeps.add(fetchActOpt.get().id)
      for out0 in fetchActOpt.get().outputs:
        patchInputs.add(out0)
    let patchEdge = buildAction(
      id = "cmake-patch-" & pkgName,
      call = inlineExecCall(@["sh", "-c", script]),
      deps = patchDeps,
      inputs = patchInputs,
      outputs = @[patchStamp],
      pool = "fetch",
      dependencyPolicy = automaticMonitorPolicy(),
      commandStatsId = "cmake_package.patch",
      toolIdentityRefs = @["sh"])
    patchActionId = patchEdge.id
    configureAfter.add(patchEdge)
  # M9.R.15i.1 — auto-thread Qt6 component cmake-config dirs from every
  # ``qt6-*`` dep's install-mirror so KF6 / Plasma recipes consuming
  # qt6-tools transitively can resolve ``find_package(Qt6 ...
  # LinguistTools REQUIRED)`` even though qt6-base + qt6-tools install
  # to separate sibling prefixes. Without this, Qt6's CMake-config-
  # package expects every requested component to live at the same
  # install prefix as Qt6Core and the probe fails. Inert in unit-test
  # mode (empty ``projectRoot``) and for non-Qt6 deps.
  #
  # M9.R.15i.5 — also auto-thread CMake-config dirs for EVERY declared
  # dep's install-mirror (not just qt6-*). KF6 modules consume each
  # other (kxmlgui declares find_package(KF6GlobalAccel REQUIRED);
  # kpackage declares find_package(KF6KArchive REQUIRED); etc.) and
  # each sibling installs to its own ``.repro/output/install/``
  # prefix.  Without per-Config_DIR threading, cmake's find_package
  # walks CMAKE_PREFIX_PATH alone and CMAKE_PREFIX_PATH (populated
  # via M9.R.14e.* resolver work) is not always honoured because Qt6/KF6
  # CMake-config packages frequently rely on a sibling-relative
  # convention assumption that breaks under sibling install prefixes.
  # Threading each ``<Component>_DIR`` explicitly is the surgical fix.
  var effectiveCacheVars = cacheVars
  if zigToolchainFile.len > 0:
    effectiveCacheVars.add("CMAKE_TOOLCHAIN_FILE=" & zigToolchainFile)
  var linkLibraryDirs: seq[string] = @[]
  # ECM's KDEClangFormat module generates .clang-format in the source tree
  # whenever clang-format is discoverable. Its platform check also opens the
  # source-tree metainfo.yaml through CMake's file API, which the I/O monitor
  # classifies as a write-capable access. Disable both optional developer-time
  # behaviors so configure edges remain read-only.
  for raw in registeredNativeBuildDeps(pkgName) & registeredBuildDeps(pkgName):
    if raw == "extra-cmake-modules" or raw.startsWith("extra-cmake-modules "):
      var hasKdeClangFormatExecutable = false
      var hasKfIgnorePlatformCheck = false
      for entry in effectiveCacheVars:
        if entry.startsWith("KDE_CLANG_FORMAT_EXECUTABLE="):
          hasKdeClangFormatExecutable = true
        if entry.startsWith("KF_IGNORE_PLATFORM_CHECK="):
          hasKfIgnorePlatformCheck = true
      if not hasKdeClangFormatExecutable:
        effectiveCacheVars.add("KDE_CLANG_FORMAT_EXECUTABLE=")
      if not hasKfIgnorePlatformCheck:
        effectiveCacheVars.add("KF_IGNORE_PLATFORM_CHECK=ON")
      break
  if projectRoot.len > 0:
    var hasInstallPrefix = false
    for entry in effectiveCacheVars:
      if entry.startsWith("CMAKE_INSTALL_PREFIX="):
        hasInstallPrefix = true
        break
    if not hasInstallPrefix:
      effectiveCacheVars.add("CMAKE_INSTALL_PREFIX=" & effectiveInstallPrefix)
  if projectRoot.len > 0:
    proc appendExistingLinkDir(candidate: string) =
      if candidate.len > 0 and dirExists(candidate) and
          candidate notin linkLibraryDirs:
        linkLibraryDirs.add(candidate)

    let recipesRoot = parentDir(projectRoot)
    for candidate in m9r14fCollectDepMirrorLibDirs(projectRoot, pkgName):
      appendExistingLinkDir(candidate)
    for candidate in m9r30ReadPropagatedLibDirs(
        m9r30CollectDepPropagatedManifestPaths(projectRoot, pkgName)):
      appendExistingLinkDir(candidate)

    # Qt6Gui's virtual Mesa dependency is not part of the recipe's declared
    # dependency list. Include both its own library directories and its
    # propagated closure (notably Wayland) in the build-time link search.
    for dep in m9r15oCollectQt6TransitiveCmakeDeps(projectRoot, pkgName):
      for candidate in packageInstallMirrorLibDirs(recipesRoot, dep):
        appendExistingLinkDir(candidate)
      let manifestPath = packageInstallMirrorPropagatedManifestPath(
        recipesRoot, dep, m9r30PropagatedManifestName)
      for candidate in m9r30ReadPropagatedLibDirs(@[manifestPath]):
        appendExistingLinkDir(candidate)

    let qt6CompDirs = m9r15iCollectQt6ComponentDirs(projectRoot, pkgName)
    for entry in m9r15iEmitQt6ComponentCacheVars(qt6CompDirs):
      effectiveCacheVars.add(entry)
    let allCmakeDirs = m9r15iCollectAllCmakeConfigDirs(projectRoot, pkgName)
    # Dedup against qt6CompDirs (which we already emitted) to avoid
    # double ``-D<Component>_DIR=`` flags. Use a per-component set.
    var seen: seq[string] = @[]
    for (comp, _) in qt6CompDirs:
      seen.add(comp)
    for entry in m9r15iEmitQt6ComponentCacheVars(allCmakeDirs):
      let dEq = entry.find('=')
      if dEq <= 0:
        continue
      let suffix = "_DIR"
      if dEq < suffix.len:
        continue
      let component = entry[0 ..< dEq - suffix.len]
      if component in seen:
        continue
      seen.add(component)
      effectiveCacheVars.add(entry)
    # M9.R.15q.3.1 — synthesize a virtual KF6 umbrella config when one
    # or more KF6 module configs are visible across the dep's install-
    # mirror cmake/ trees. cmake's ``find_package(KF6 REQUIRED COMPONENTS
    # Config CoreAddons I18n ...)`` umbrella form needs a top-level
    # ``KF6Config.cmake`` dispatcher; the per-module ``-DKF6<X>_DIR=...``
    # threading alone does not satisfy the umbrella probe. Emit the
    # dispatcher under ``.repro/build/cmake/KF6/`` and add
    # ``-DKF6_DIR=...`` so cmake routes the umbrella through our synth.
    let kf6Components = m9r15q31KF6Components(allCmakeDirs)
    if kf6Components.len > 0:
      let umbrellaDir = m9r15q31SynthesizeKF6UmbrellaConfig(projectRoot,
        kf6Components)
      if umbrellaDir.len > 0:
        # Don't double-emit if a recipe already pinned KF6_DIR.
        var hasKf6Dir = false
        for v in effectiveCacheVars:
          if v.startsWith("KF6_DIR="):
            hasKf6Dir = true
            break
        if not hasKf6Dir:
          effectiveCacheVars.add("KF6_DIR=" & umbrellaDir)
    # M9.R.15o.1 — auto-thread Qt6Gui transitive find_dependency targets
    # (libxkbcommon + mesa) into the CMake-config dir scan when any
    # qt6-* dep is present. M9.R.15n.3..5 hand-patched per-recipe
    # buildDeps for kcrash / kglobalaccel / kded; this constructor-
    # level fix obviates that boilerplate for every future Qt6Gui
    # consumer (ksvg / kio / plasma-framework / kwin / ...).
    let qt6XtraDirs = m9r15oCollectQt6TransitiveCmakeConfigDirs(
      projectRoot, pkgName)
    for entry in m9r15iEmitQt6ComponentCacheVars(qt6XtraDirs):
      let dEq = entry.find('=')
      if dEq <= 0:
        continue
      let suffix = "_DIR"
      if dEq < suffix.len:
        continue
      let component = entry[0 ..< dEq - suffix.len]
      if component in seen:
        continue
      seen.add(component)
      effectiveCacheVars.add(entry)
    # M9.R.15j.3 — inject ``-Wl,--copy-dt-needed-entries`` into the
    # default linker-flag cache vars so transitive DT_NEEDED dependencies
    # of sibling KF6 / Qt6 libraries resolve correctly.
    #
    # Symptom: kpackage's link line for ``bin/kpackagetool6`` references
    # ``-lKF6Archive`` (from the karchive sibling install-mirror). gcc's
    # default ``ld --as-needed`` walks libKF6Archive.so's DT_NEEDED
    # entries (libzstd.so.1, ...) but DROPS them from the resulting
    # binary's NEEDED set unless ``--copy-dt-needed-entries`` is set.
    # The drop causes ld to then complain that ZSTD_* symbols are
    # undefined references when libKF6Archive.so itself USES those
    # symbols transitively at link time.
    #
    # ``--copy-dt-needed-entries`` is the binutils-ld flag (the
    # historical default before ld changed to ``--no-copy-dt-needed-
    # entries`` in 2010). Re-enabling it via CMAKE_EXE_LINKER_FLAGS +
    # CMAKE_SHARED_LINKER_FLAGS_INIT lets ld pull the indirect zstd
    # SONAME entries into the final binary's NEEDED.
    #
    # We append to the cache var list (not _INIT) so this flag persists
    # across re-configures. Recipes that need different link flags can
    # still override via their own cacheVars entries — CMake honours
    # the LAST -D<var>=<value> wins.
    #
    # Not under a zig target: zig's driver links with lld, refuses
    # ``--copy-dt-needed-entries`` outright ("unsupported linker arg"), and
    # -- like any lld link -- resolves a library's own DT_NEEDED symbols
    # without needing them copied or found through ``-rpath-link``. The
    # flag set is empty there, so nothing is appended.
    let transitiveLinkerFlags = cmakeTransitiveLinkerFlags(
      zigTarget != nil, linkLibraryDirs)
    proc appendLinkerFlags(cacheKey: string) =
      if transitiveLinkerFlags.len == 0:
        return
      var lastMatch = -1
      for i, value in effectiveCacheVars:
        if value.startsWith(cacheKey & "="):
          lastMatch = i
      if lastMatch >= 0:
        effectiveCacheVars[lastMatch].add(" " & transitiveLinkerFlags)
      else:
        effectiveCacheVars.add(cacheKey & "=" & transitiveLinkerFlags)
    appendLinkerFlags("CMAKE_EXE_LINKER_FLAGS")
    appendLinkerFlags("CMAKE_SHARED_LINKER_FLAGS")
    # M9.R.33.2 — auto-thread Qt6 FindXxx.cmake module dirs into
    # CMAKE_MODULE_PATH and GLESv2 hints into cacheVars whenever any
    # qt6-* dep is declared on the recipe.  Without this, a fresh
    # ``rm -rf .repro/build && repro build <qt6-consumer>`` trips with
    # "FindPlatformGraphics.cmake not in CMAKE_MODULE_PATH" + "Could
    # NOT find GLESv2".  The M9.R.32.1.2 recipe-local fallback in
    # plasma-workspace/repro.nim threaded the same dirs by hand; this
    # constructor-level fix lifts the work so every qt6-* consumer
    # gets it automatically.  Recipes that already set
    # ``CMAKE_MODULE_PATH=...`` via cacheVars take precedence (last
    # ``-D<var>=<value>`` wins under cmake; the explicit recipe-author
    # entry stays last).
    let qt6ModulePathDirs = m9r33Collect2Qt6CmakeModulePathDirs(
      projectRoot, pkgName)
    if qt6ModulePathDirs.len > 0:
      var hasModulePath = false
      for v in effectiveCacheVars:
        if v.startsWith("CMAKE_MODULE_PATH="):
          hasModulePath = true
          break
      if not hasModulePath:
        let entry = m9r33Emit2CmakeModulePathCacheVar(qt6ModulePathDirs)
        if entry.len > 0:
          effectiveCacheVars.add(entry)
    var hasGlesIncludeDir = false
    var hasGlesLibrary = false
    for v in effectiveCacheVars:
      if v.startsWith("GLESv2_INCLUDE_DIR="):
        hasGlesIncludeDir = true
      if v.startsWith("GLESv2_LIBRARY="):
        hasGlesLibrary = true
    if not hasGlesIncludeDir or not hasGlesLibrary:
      for entry in m9r33Emit2MesaGlesv2CacheVars(projectRoot, pkgName):
        let dEq = entry.find('=')
        if dEq <= 0:
          continue
        let key = entry[0 ..< dEq]
        if key == "GLESv2_INCLUDE_DIR" and hasGlesIncludeDir:
          continue
        if key == "GLESv2_LIBRARY" and hasGlesLibrary:
          continue
        effectiveCacheVars.add(entry)
  # Fold package dependencies into every CMake pipeline action. The typed
  # configure wrapper registers immediately, while build/install are only
  # registered after this constructor returns, so the latter must carry the
  # refs on their values instead of relying on a registry mutation.
  proc stripCmakeDepConstraint(value: string): string =
    for i, ch in value:
      if ch == ' ' or ch == '>' or ch == '<' or ch == '=' or
          ch == '~' or ch == '^':
        return value[0 ..< i]
    return value
  var cmakeNativeRefs: seq[string] = @[]
  for raw in registeredNativeBuildDeps(pkgName):
    cmakeNativeRefs.add(stripCmakeDepConstraint(raw))
  var cmakeBuildRefs: seq[string] = @[]
  for raw in registeredBuildDeps(pkgName):
    cmakeBuildRefs.add(stripCmakeDepConstraint(raw))
  if projectRoot.len > 0:
    for extra in m9r15oCollectQt6TransitiveCmakeDeps(projectRoot, pkgName):
      if extra notin cmakeBuildRefs:
        cmakeBuildRefs.add(extra)
  let cmakeDepRefs = cmakeNativeRefs & cmakeBuildRefs
  let generator = cmakeEffectiveGenerator(generator, cmakeNativeRefs)
  if patchActionId.len > 0:
    appendRegisteredActionToolIdentityRefs(patchActionId, cmakeDepRefs)
    classifyRegisteredActionToolIdentityRefs(patchActionId, cmakeBuildRefs)

  # CMake records its generator and toolchain in the build tree. Reusing a
  # directory configured by another generator makes a fresh source build fail
  # before it can update any cache entries. Key cleanup on the complete
  # configure identity so a changed configuration starts clean while an
  # identical warm build preserves the configured tree.
  if projectRoot.len > 0:
    let cleanStamp = projectRoot / ".repro" / "build" / "cmake-clean.stamp"
    let buildDirAbs = projectRoot / buildDir
    var cleanIdentityParts = @[
      "reprobuild.cmake-clean.v1",
      srcDir,
      buildDir,
      generator,
    ]
    cleanIdentityParts.add(effectiveCacheVars)
    for entry in extraEnv:
      cleanIdentityParts.add(entry[0] & "=" & entry[1])
    let cleanIdentity = cleanIdentityParts.join("\x1e")
    let cleanScript = "set -e; rm -rf \"" &
      buildDirAbs.replace("\"", "\\\"") & "\"; mkdir -p \"" &
      parentDir(cleanStamp).replace("\"", "\\\"") & "\"; : > \"" &
      cleanStamp.replace("\"", "\\\"") & "\""
    var cleanDeps: seq[string] = @[]
    var cleanInputs: seq[string] = @[]
    for predecessor in configureAfter:
      cleanDeps.add(predecessor.id)
      for output in predecessor.outputs:
        cleanInputs.add(output)
    let cleanEdge = buildAction(
      id = "cmake-clean-build-dir-" & pkgName,
      call = inlineExecCall(@[
        "sh", "-c", cleanScript, "reprobuild-cmake-clean", cleanIdentity]),
      deps = cleanDeps,
      inputs = cleanInputs,
      outputs = @[cleanStamp],
      # The existing build tree is intentionally discarded state, not an
      # input. Monitoring it would make the downstream configure/build writes
      # invalidate this cleanup edge on every warm build.
      dependencyPolicy = automaticMonitorPolicy(@[buildDirAbs]),
      commandStatsId = "cmake_package.clean_build_dir",
      toolIdentityRefs = @["sh", "rm", "mkdir"])
    configureAfter = @[cleanEdge]

  var configureIdentityInputs: seq[string] = @[]
  for predecessor in configureAfter:
    configureIdentityInputs.add(predecessor.outputs)

  let configureEdge = cmake.configure(
    srcDir = srcDir,
    buildDir = buildDir,
    generator = generator,
    cacheVars = effectiveCacheVars,
    fresh = freshConfigure,
    after = configureAfter,
    extraEnv = extraEnv)
  # M9.R.79.4 — declare the write scope + read-only source scope for
  # spec R7 (double-write reject) + R6 (source-write reject).  Configure
  # writes cmake's build-system artifacts into ``<buildDir>``; the
  # upstream source at ``<srcDir>`` MUST NOT be written to by configure.
  # Sequential configure/build/install edges share the buildDir scope
  # through the dep chain, which the R7 pass exempts (M9.R.75.3.1
  # dep-chain relaxation).
  let m9r79CmBuildDirAbs =
    if projectRoot.len > 0: projectRoot / buildDir
    else: buildDir
  let m9r79CmSrcDirAbs =
    if projectRoot.len > 0: projectRoot / srcDir
    else: srcDir
  let m9r79CmReadOnly =
    if allowSourceWrites: newSeq[string]()
    else: @[m9r79CmSrcDirAbs]
  setRegisteredActionDeclaredOutputs(configureEdge.id, @[m9r79CmBuildDirAbs])
  setRegisteredActionReadOnlyRoots(configureEdge.id, m9r79CmReadOnly)
  setRegisteredActionDependencyPolicy(configureEdge.id,
    automaticMonitorPolicy(@[m9r79CmBuildDirAbs]))
  # M9.R.14g.6 — inline-exec build action. cmake's real "build" mode is
  # selected by the ``--build`` flag, NOT by a ``build`` subcommand
  # literal.
  #
  # M9.R.15f.3 — add ``--parallel`` so cmake auto-detects job count
  # and runs the underlying generator (typically make / ninja) with
  # full host parallelism. Without this flag cmake falls back to
  # the generator's default which for ``make`` is ``-j1``; qt6-base
  # is hundreds of compile units, so the serial default turns a
  # ~5 minute compile into an hour. cmake's ``--parallel`` without a
  # number reads CMAKE_BUILD_PARALLEL_LEVEL only when the underlying
  # generator (ninja/make) honors it; in practice ninja still ignores
  # CMAKE_BUILD_PARALLEL_LEVEL and falls back to nproc on a vanilla
  # cmake-4 build (verified M9.R.15q.7.1 on Linux: kwin spawned 343
  # cc1plus on a 32-core host even with extraEnv CMAKE_BUILD_PARALLEL_LEVEL=8).
  #
  # M9.R.15q.7.3 — opt-in numeric cap. When the recipe's extraEnv
  # carries an explicit ``CMAKE_BUILD_PARALLEL_LEVEL`` entry, we bake
  # ``--parallel <N>`` into the action argv. This keeps the action
  # fingerprint stable for recipes that DO NOT opt in (no env entry =
  # bare ``--parallel`` as before), and lets memory-bound recipes
  # (kwin / plasma-workspace / sddm) hard-cap parallelism without
  # changing the cmake_package signature. The argv mutation IS picked
  # up by the action-cache fingerprint, which is exactly the
  # invalidation we want for the opt-in recipes (the recipe's own
  # change already invalidates its cache, so the additional argv
  # mutation is free).
  var explicitParallel = ""
  for entry in extraEnv:
    if entry[0] == "CMAKE_BUILD_PARALLEL_LEVEL":
      explicitParallel = entry[1]
      break
  var buildArgv = @["cmake", "--build", buildDir, "--parallel"]
  if explicitParallel.len > 0:
    buildArgv.add(explicitParallel)
  if target.len > 0:
    buildArgv.add("--target")
    buildArgv.add(target)
  let buildStamp = projectRoot / ".repro" / "build" / "cmake-build.stamp"
  createDir(parentDir(buildStamp))
  # M9.R.15q.13 — explicitly bake LD_LIBRARY_PATH into the build script
  # so sibling-recipe helper binaries the cmake-spawned build invokes
  # at compile time (e.g. kcmutils' ``kcmdesktopfilegenerator`` from
  # plasma-workspace's KCM codegen) can dlopen their own transitive
  # Qt6/KF6 runtime deps even when those binaries' RUNPATH points at
  # the legacy ``/usr/local/lib`` install prefix.
  #
  # The build engine's action-env resolver populates LD_LIBRARY_PATH
  # from ``toolIdentityRefs`` via the M9.R.14e.* search-path channels,
  # but that env reaches the cmake-build sh process only — when ninja /
  # make spawn a sibling helper binary, the child inherits LD_LIBRARY_
  # PATH from the parent shell.  Empirically that propagation drops the
  # sibling install-mirror lib dirs on KDE recipes (the helper binaries
  # exit 127 with ``libQt6Core.so.6 not found``).  Baking the same set
  # of paths into the build script via ``export LD_LIBRARY_PATH`` makes
  # the channel bulletproof.  Inert in unit-test mode (empty
  # ``projectRoot``).
  let buildScript = cmakeBuildScript(cmakeRuntimeLibraryDirs(linkLibraryDirs),
    buildArgv, buildStamp, exportBuildLibraryPath)
  let buildEdge = buildAction(
    id = "cmake-build-" & pkgName,
    call = inlineExecCall(@["sh", "-c", buildScript]),
    deps = @[configureEdge.id],
    # The configured tree is both consumed and mutated by this phase. Its
    # immutable cleanup/configuration identity is the declared input; sources
    # and tools remain dynamically discovered outside the ignored build tree.
    inputs = configureIdentityInputs,
    outputs = @[buildStamp],
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(@[m9r79CmBuildDirAbs]),
    commandStatsId = "cmake_package.build",
    toolIdentityRefs = @["cmake", "sh"] & cmakeDepRefs,
    env = extraEnv,
    # M9.R.79.4 — build continues writing to buildDir; source stays
    # read-only.  Sequential edge via ``deps = @[configureEdge.id]`` —
    # R7 dep-chain relaxation permits the shared write root.
    declaredOutputs = @[m9r79CmBuildDirAbs],
    readOnlyRoots = m9r79CmReadOnly)
  # M9.R.14g.6 — inline-exec install action. cmake's real install mode
  # is selected by ``--install``, NOT by ``install`` subcommand.
  #
  # M9.R.14h.8 — match meson_package's destdir treatment: cmake's
  # ``--prefix`` argument is resolved relative to the action's cwd, NOT
  # to ``buildDir``, so the legacy ``destdir & prefix = "out/usr"``
  # form lands files at ``<cwd>/out/usr/...`` instead of the expected
  # ``<recipeRoot>/<buildDir>/<destdir>/usr/...``.  Stage-copy +
  # install-mirror both probe under the ``build/out/usr`` layout, so
  # files installed at the cwd-relative path go un-staged.  In provider
  # mode pass an absolute path; in unit-test mode keep the relative
  # form so existing tests stay green.
  #
  # ``effectiveDestRoot`` is the install-root WITHOUT the ``/usr``
  # suffix (mirrors meson_package's ``effectiveDestdir``); it's what
  # the per-artifact stage-copy + install-mirror actions consult to
  # find the upstream-installed files at ``<destRoot>/usr/lib*/``.
  # ``installArgv``'s ``--prefix`` is the same root WITH ``/usr``
  # appended so cmake itself stages under the canonical FHS layout.
  let installArgv = @["cmake", "--install", buildDir, "--prefix", effectiveInstallPrefix]
  let installStamp = projectRoot / ".repro" / "build" / "cmake-install.stamp"
  createDir(parentDir(installStamp))
  # M9.R.15q.13.1 — same LD_LIBRARY_PATH baking as the build script,
  # so cmake --install's helper binaries (e.g. plugin-registration
  # binaries, ELF strippers from sibling toolchain recipes) inherit
  # the sibling install-mirror lib dirs.
  let installScript = cmakeBuildScript(
    cmakeRuntimeLibraryDirs(linkLibraryDirs), installArgv, installStamp,
    exportBuildLibraryPath)
  let installEdge = buildAction(
    id = "cmake-install-" & pkgName,
    call = inlineExecCall(@["sh", "-c", installScript]),
    deps = @[buildEdge.id],
    inputs = buildEdge.outputs,
    outputs = @[installStamp],
    pool = "compile",
    # CMake's install driver both reads and mutates its configured build tree
    # (notably InstallScripts.json and install_manifest.txt), and probes files
    # already present below the destination before replacing them. Treating
    # either mutable tree as a discovered input makes the install edge depend
    # on its own previous writes and miss on every warm build. The build stamp
    # is the immutable declared identity for the configured tree; source and
    # tool reads outside these write scopes remain monitored.
    dependencyPolicy = automaticMonitorPolicy(
      @[m9r79CmBuildDirAbs, effectiveDestRoot]),
    commandStatsId = "cmake_package.install",
    toolIdentityRefs = @["cmake", "sh"] & cmakeDepRefs,
    env = extraEnv,
    # M9.R.79.4 — install writes the ``--prefix``-staged tree at
    # ``effectiveDestRoot``; source stays read-only.  The install-mirror
    # emit stage that runs downstream (see
    # ``types/package_result.emitInstallTreeMirror``) declares its own
    # scope; here we cover the cmake --install step only.
    declaredOutputs = @[effectiveDestRoot],
    readOnlyRoots = m9r79CmReadOnly)
  appendRegisteredActionToolIdentityRefs(configureEdge.id, cmakeDepRefs)
  classifyRegisteredActionToolIdentityRefs(configureEdge.id, cmakeBuildRefs)
  classifyRegisteredActionToolIdentityRefs(buildEdge.id, cmakeBuildRefs)
  classifyRegisteredActionToolIdentityRefs(installEdge.id, cmakeBuildRefs)
  # M9.R.14h.8 — populate ``destdir`` with the SAME absolute install
  # prefix the install action passed via ``--prefix``.  meson_package
  # already does this (the destdir on the result is what stage-copy +
  # install-mirror probe to find the on-disk install tree).  Without
  # this, slicing methods ran stage-copy against the relative ``out``
  # value and missed the on-disk ``build/out/usr/lib*/`` layout.
  CmakePackageResult(
    buildEdge: configureEdge,
    compileEdge: buildEdge,
    installEdge: installEdge,
    destdir: effectiveDestRoot,
    components: standardComponents())

proc cmakeSourceFetchAction*(packageName, projectRoot, extractedRel: string):
    Option[BuildActionDef] =
  ## The fetch edge `cmake_package` emits for `packageName`'s registered
  ## `fetch:` block, if any. Exposed so a test can check its exact command
  ## (SEC-866: every value one single-quoted word).
  maybeEmitFetchAction(packageName, projectRoot, extractedRel)
