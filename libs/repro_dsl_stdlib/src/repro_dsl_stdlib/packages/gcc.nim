## GM4b: every archive realization of ``gcc`` is a ``tarball`` statement
## in the ``provisioning:`` block below. The M68 ``gccCatalog``
## (``VersionedProvisioning``) record that once sat beside it — the
## nuwen.net components-20.0 archive — was merged into those statements
## and removed; it now follows the in-package WinLibs archive for the same
## target, so it is selected only by pinning its version (15.2.0).
##
## **M3 update (Realize-Closure-And-Catalog-Expansion spec).** The
## previously-documented M69 realize-time gaps for gcc closed via M3:
## the harvester emits ``nested7z = true`` on the nuwen.net realization
## AND an allowlisted ``preInstall`` list capturing the two
## ``Expand-7zArchive`` invocations (binutils + mingw-w64+gcc). The
## remaining ``Get-ChildItem | Remove-Item -Recurse -Force`` pipeline
## lands in ``preInstallUnrecognized`` (pipelines are out of the
## allowlist), but the nested7z + the recursive extract pass remove
## the inner archives anyway — the unrecognized line is a NO-OP
## post-extraction, so the operator's only observable effect is the
## one ``WPreInstallUnrecognized`` stderr warning at apply time.
##
## **Hand-edited executable-list divergence from the harvester.** The
## harvester (driven by ``--bin-default gcc=gcc.exe,g++.exe,gfortran.exe``)
## emits all three binaries. nuwen.net's components-20.0 distribution
## ships gcc + g++ + binutils (as, ld, gcc-ar, gcc-nm, gcc-ranlib, etc.)
## but does NOT ship a Fortran front-end. M3 live smoke verified the
## bin/ tree carries gcc.exe + g++.exe + as.exe + ld.exe — and
## ``gcc.exe --version`` returns ``(GCC) 15.2.0`` cleanly. We drop
## ``bin/gfortran.exe`` from the realization so the realize loop's
## bin-existence sanity check passes. Operators who need Fortran
## should harvest the winlibs ``components-mingw-w64-msvcrt-13.0.0-rev3``
## (or newer) variant which DOES bundle a Fortran front-end.

import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin
import repro_dsl_stdlib/winlibs_pin
import repro_dsl_stdlib/linux_toolchain_pin
import repro_dsl_stdlib/packages/binutils as binutilsModule
import repro_dsl_stdlib/packages_schema
import repro_dsl_stdlib/types/library
import repro_dsl_stdlib/types/options
import repro_dsl_stdlib/operations/buildtype
export packages_schema

# ---------------------------------------------------------------------------
# Pre-existing M21 DSL declaration (CLI surface + Nix provisioning).
# ---------------------------------------------------------------------------

package gcc:
  provisioning:
    nixPackage "nixpkgs#gcc", executablePath = "bin/gcc",
      nixpkgsRev = CanonicalNixpkgsRev,
      nixpkgsNarHash = CanonicalNixpkgsNarHash
    # Windows / non-Nix Linux: nuwen.net's `components-20.0` mingw
    # distribution shipped via ScoopInstaller/Main. The manifest's
    # `env_add_path: "bin"` is what exposes gcc.exe on PATH.
    scoopApp(bucket = "main", app = "gcc",
      preferredVersion = ">=12", executablePath = "bin/gcc.exe",
      requiresExecutionProfileChecksum = false)
    # Direct-download: brechtsanders' winlibs distribution from GitHub
    # Releases. Same toolchain shape as the nuwen.net `main/gcc` Scoop
    # entry but ships as a single (non-nested) .7z, which our tarball
    # resolver can extract directly. archive layout is `mingw64/bin/
    # gcc.exe` so stripComponents=1 flattens to `bin/gcc.exe`.
    tarball url = WinLibsX64Url,
      sha256 = WinLibsX64Sha256,
      archiveType = "7z",
      stripComponents = 1,
      executablePath = "bin/gcc.exe",
      packageId = WinLibsX64PackageId,
      cpu = "x86_64",
      os = "windows",
      lockIdentity = WinLibsX64LockIdentity,
      version = WinLibsGccVersion
    # GM4b: archive realizations formerly held by the retired
    # `VersionedProvisioning` catalog record (see the conflict notes
    # in the Gradual-Nix-To-Reprobuild-Migration GM4b milestone).
    tarball url = "https://nuwen.net/files/mingw/components-20.0.7z",
      sha256 = "561d873b7f95dbb39a34b7ab00050dc6028808310a847721a8aea5e5b0bff1c9",
      archiveType = "7z",
      executablePath = "bin/gcc.exe",
      extraExecutable = "bin/g++.exe",
      version = "15.2.0",
      packageId = "gcc@15.2.0",
      extractPath = "components-20.0",
      env = "CPLUS_INCLUDE_PATH=${prefix}\\include",
      env = "C_INCLUDE_PATH=${prefix}\\include",
      nested7z = true,
      preInstall = preInstallAction("expand-7z", "$dir\\binutils-*.7z", "$dir", false, ""),
      preInstall = preInstallAction("expand-7z", "$dir\\mingw-w64+gcc.7z", "$dir", false, ""),
      preInstallUnrecognized = "Get-ChildItem \"$dir\\*.7z\" | Remove-Item -Recurse -Force",
      cpu = "x86_64",
      os = "windows"
    # Linux x86_64: Bootlin's glibc toolchain, realized into the store root
    # by tarball mode and relocated onto the loader and C library in its own
    # sysroot. What the archive is, why it is relocated and what that means
    # for executables it links is in ``linux_toolchain_pin``.
    # ``executableAlias`` puts the real driver on PATH as ``gcc``, the name
    # consumers invoke; ``extraExecutable`` exports the toolchain's own
    # unprefixed ``ar``, so an archive edge that names ``ar`` in a project
    # that declares only ``gcc`` runs this archiver and not one from the
    # ambient PATH. ``gccLinkSpecs`` sets the default dynamic linker and run
    # path of a linked executable to the realized ones; ``gccSpecDefault``
    # keeps the hardening defaults Buildroot's wrapper adds, which declaring
    # the real driver would otherwise lose. ``executableExtraAlias`` also
    # puts the driver on PATH as ``cc``, the linker rustc runs by default
    # (``LinuxToolchainCcAlias``).
    tarball url = LinuxToolchainX64Url,
      sha256 = LinuxToolchainX64Sha256,
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = LinuxToolchainGccDriver,
      executableAlias = "gcc",
      executableExtraAlias = LinuxToolchainCcAlias,
      extraExecutable = LinuxToolchainArchiver,
      elfInterpreter = LinuxToolchainLoader,
      elfRunpath = LinuxToolchainRuntimeDir,
      elfPatchDir = LinuxToolchainPatchDirs[0],
      elfPatchDir = LinuxToolchainPatchDirs[1],
      elfPatchDir = LinuxToolchainPatchDirs[2],
      elfPatchDir = LinuxToolchainPatchDirs[3],
      gccLinkSpecs = LinuxToolchainGccSpecs,
      gccSpecDefault = LinuxToolchainGccSpecDefaults[0],
      gccSpecDefault = LinuxToolchainGccSpecDefaults[1],
      gccSpecDefault = LinuxToolchainGccSpecDefaults[2],
      packageId = LinuxToolchainX64PackageId,
      cpu = "x86_64",
      os = "linux",
      lockIdentity = LinuxToolchainX64LockIdentity,
      version = LinuxToolchainGccVersion

  executable gcc:
    cli:
      # DA-6 — THE CAPTURE-BREADTH DECLARATION for the gcc driver, and it is a
      # deliberate FULL CAPTURE. Written out because "the default" and "the
      # answer this tool needs" being the same value is a coincidence a reader
      # should not have to assume.
      #
      # THE CLAIM: a gcc action asks io-mon for EVERY event category, ambient
      # reads included, and none of the eight is droppable.
      #
      # WHY, AND THE TENSION THIS RESOLVES. gcc `-MD` / `-MMD` emits its own
      # dependency list, so for a depfile-policy edge the depfile is PRIMARY and
      # monitoring looks like duplicated work. It is not duplicated work: it is
      # the CROSS-CHECK for what a depfile structurally cannot contain, and the
      # obvious narrowings each delete exactly the thing that would catch gcc's
      # own failure mode.
      #
      #   * THE COMPILER BINARY AND ITS PLUGINS ARE NOT IN THE DEPFILE. A `.d`
      #     file lists the translation unit's headers. It does not list
      #     `cc1plus`, `ld`, `as`, `collect2`, the `-fplugin=` objects, or the
      #     shared libraries the driver loads — so `ecProcessTree` (which
      #     supplies the `mrProcessExec` records folded as content
      #     dependencies, and `seen.execImageByPid` for attributing everything
      #     the driver's children do) and `ecLibraryLoads` are the ONLY route by
      #     which a toolchain upgrade invalidates a cached object file. Drop
      #     either and two different gcc revisions key identically.
      #   * `/etc` IS NOT IN THE DEPFILE EITHER, nor is any spec file, and
      #     `ecFileReads` / `ecPathProbes` are what see them. The probes matter
      #     on their own account: an `-I` search that MISSES today and HITS
      #     after a header is added is invalidated by the failed lookup, not by
      #     the successful one, and a depfile records only the hit.
      #   * `ecEnvReads` is the depfile's largest structural blind spot.
      #     `CPATH`, `C_INCLUDE_PATH`, `CPLUS_INCLUDE_PATH`, `LIBRARY_PATH`,
      #     `COMPILER_PATH`, `GCC_EXEC_PREFIX`, `SOURCE_DATE_EPOCH` and
      #     `TMPDIR` all change what gcc produces and NONE of them appears in a
      #     `.d` file or in the argv. `cacheEnvInputs` folding `mrEnvRead` into
      #     the strong fingerprint is the only thing that puts them in the key.
      #   * `ecEntropy` is kept because gcc is NOT entropy-blessed — there is no
      #     `nonDeterminism` declaration in this block, so every gcc edge is
      #     `ndpUnblessed` and an observed `mrNonDeterministic` costs the edge
      #     its cache publication. `applyEntropyBlessingPolicy` cannot make that
      #     call without the records.
      #   * `ecAmbientReads` IS KEPT, and gcc is the tool that makes this
      #     category worth keeping. `__DATE__`, `__TIME__` and `__TIMESTAMP__`
      #     are gcc's signature irreproducibility, they are a CLOCK READ, and
      #     `mrTimeRead` is the only record that witnesses one. Reprobuild has
      #     no consumer for it today — both ambient kinds land on
      #     `foldOneMonitorRecord`'s `else: discard`, and `interestConsumer` in the
      #     engine says so in as many words — so this is not a claim that
      #     something reads it. It is the fail-closed choice on the one tool
      #     where the record is signal rather than noise: the price DA-5
      #     measured for the narrowing is 2.2% of records, and paying it to keep
      #     the witness for gcc's best-known reproducibility bug in the depfile
      #     an operator reads is the cheaper side of that trade. The narrowing
      #     is available and is declined, here, on the record.
      #   * `mrIpcConnect` / `mrExternalContent` are not gate-able at all after
      #     DA-5, so no declaration could have affected completeness grading.
      #
      # SCOPE. This says what gcc edges ASK FOR. It is not a statement that a
      # gcc edge must be monitored — an edge is free to use
      # `makeDepfilePolicy(...)` and be gathered from its `.d` file — and it
      # changes no cache key by itself.
      dependencyPolicy automaticMonitor,
        captureBreadth = fullCapture

      # Caching-Architecture.md D2 -- THE INPUT-CHECK POLICY this tool's edges
      # take when they state none: ``hybrid``. A typed call gets it as the
      # default of its ``actionCachePolicy``; an edge that names the tool only
      # in ``toolIdentityRefs`` gets it through
      # ``repro_core/tool_input_check_policies``, which
      # ``t_tool_input_check_policies`` checks against this line. ``hybrid``
      # records a content hash for every input, so a record of the edge can
      # be shared across checkouts (Edge-Derived-Identities.md §3.3a), and
      # still hashes only an input whose metadata moved. An edge that states
      # ``timestamp`` keeps it.
      inputCheckPolicy hybrid

      # DSL-port M9.R.2 audit: extended the gcc driver call to cover the
      # common compile / link / preprocess / make-dep flag families.
      # Driver invocations the recipe layer now expresses typed-style:
      #
      #   * Compile:    gcc -c -o out.o src.c
      #   * Link-shared: gcc -shared -o libfoo.so objs... -lbar
      #   * Preprocess: gcc -E src.c
      #   * Make-deps:  gcc -M src.c  /  gcc -MMD -MF dep.d -c src.c
      #
      # The flag set mirrors the canonical gcc(1) options. ``-I`` /
      # ``-L`` / ``-l`` / ``-D`` use the concat format so the wrapper
      # emits ``-Iinclude/foo`` etc. as single argv entries (gcc accepts
      # both ``-I include/foo`` and ``-Iinclude/foo``; concat matches
      # the lossless ``-c -o out.o src.c`` byte-equivalent shape this
      # repo's reproducibility tests already assert).
      call:
        boolFlag pic is bool, alias = "-fPIC"
        boolFlag debug3 is bool, alias = "-g3"
        # The ``debugInfo = none`` half of the axis (``operations/buildtype``):
        # ``-g0`` at the compile, ``-S`` at the link, so no debug section is
        # generated rather than one stripped afterwards.
        boolFlag noDebugInfo is bool, alias = "-g0"
        boolFlag linkNoDebugInfo is bool, alias = "-Wl,-S"
        boolFlag compileOnly is bool, alias = "-c"
        boolFlag preprocessOnly is bool, alias = "-E"
        boolFlag makeDeps is bool, alias = "-M"
        boolFlag makeDepsMMD is bool, alias = "-MMD"
        boolFlag shared is bool, alias = "-shared"
        boolFlag staticLink is bool, alias = "-static"
        boolFlag noStandardLibraries is bool, alias = "-nostdlib"
        flag depfileOut is string,
          alias = "-MF",
          format = separate,
          role = output
        flag includes is seq[string],
          alias = "-include",
          role = input,
          repeated = true
        flag includeDirs is seq[string],
          alias = "-I",
          format = concat,
          repeated = true
        flag libDirs is seq[string],
          alias = "-L",
          format = concat,
          repeated = true
        flag libs is seq[string],
          alias = "-l",
          format = concat,
          repeated = true
        flag defines is seq[string],
          alias = "-D",
          format = concat,
          repeated = true
        flag optimization is string,
          alias = "-O",
          format = concat
        flag standard is string,
          alias = "-std=",
          format = concat
        # The full SONAME (``LinkOptions.soname``), baked into a shared
        # library's ``DT_SONAME``. Spelled ``-Wl,-soname,<value>`` -- the
        # comma form, as ``zig cc`` spells it (``packages/zig.nim``) -- so
        # one rendering is valid for every driver that passes it through to
        # ld (https://sourceware.org/binutils/docs/ld/Options.html).
        flag soname is string,
          alias = "-Wl,-soname,",
          format = concat
        # ADDED 2026-09-18 (HLX-M5 residue). `-gz=none` is not a style
        # preference for a project that participates in hot code reloading: this
        # toolchain emits `SHF_COMPRESSED` `.debug_*` BY DEFAULT, and the HCR
        # agent refuses a compressed symfile by name
        # (`debug-object-compressed-debug-section`) because applying a
        # relocation into a zlib stream corrupts it silently. Measured: a
        # `gcc(debug3 = true)` edge with no `-gz` produces an object whose
        # `debugObjectPayload` the agent cannot register, so the JIT symfile
        # registration fails for every `repro watch --hcr` patch on Linux.
        flag debugCompression is string,
          alias = "-gz=",
          format = concat
        flag output is string,
          alias = "-o",
          role = output,
          required = true
        pos source is string,
          role = input,
          position = 0

        # Named-Targets M0: ``-o`` is the primary output, exposed as
        # ``output`` in the typed-tool wrapper. M1 reads this to assign
        # an implicit target name to each compile edge.
        outputs output

# ---------------------------------------------------------------------------
# DSL-port M9.R.2b — Layer-2 operation implementations.
#
# The dispatcher in ``operations/{compile,link,archive,strip}.nim`` reads
# ``currentCompiler()`` and routes to one of the ``gcc<X>`` /
# ``clang<X>`` / ``msvc<X>`` implementations defined below. Each
# implementation takes a typed ``*Options`` record + an optional
# ``LibraryApi`` interface contribution and emits a ``BuildActionDef``
# whose ``call.arguments`` carry the gcc-shaped argv (``-I`` / ``-l`` /
# ``-D`` / ``-std=`` etc.).
#
# The implementations call into the existing ``gcc(...)`` wrapper proc
# emitted by the package macro from the ``executable gcc: cli: call:``
# block above — that wrapper records each non-default flag in
# ``call.arguments`` with the role-tagged metadata downstream consumers
# need.
# ---------------------------------------------------------------------------

{.experimental: "callOperator".}

proc apiHeaders(api: LibraryApi): seq[string] =
  ## Lift PUBLIC + PRIVATE header search paths from a ``LibraryApi``
  ## into a flat ``-I`` contribution list.
  if api.declared:
    for h in api.headers: result.add(h)
    for h in api.privateHeaders: result.add(h)

proc apiDefines(api: LibraryApi): seq[string] =
  if api.declared:
    for d in api.defines: result.add(d)
    for d in api.privateDefines: result.add(d)

proc apiLinks(api: LibraryApi): seq[string] =
  if api.declared:
    for l in api.links: result.add(l)
    for l in api.privateLinks: result.add(l)

proc gccCompile*(opts: CompileOptions): BuildActionDef =
  ## gcc-shaped compile action. Optimization and debug-info default from the
  ## active ``buildType`` (Standard-Configurations.md): debug → ``-O0 -g3``,
  ## release → ``-O2 -g0``, relWithDebInfo → ``-O2 -g3``, minSizeRel →
  ## ``-Os -g0``. An explicit ``debugInfo`` variant decides the ``-g`` part
  ## instead (``buildtype.currentDebugInfo``).
  ## A recipe can still override per build via ``--release`` / the
  ## ``buildType`` variant, or append its own ``-O``/``-g`` through
  ## ``opts.extra`` (gcc honours the last ``-O``).
  var includeDirs: seq[string] = @[]
  var defs: seq[string] = @[]
  for api in opts.inputs:
    for h in apiHeaders(api): includeDirs.add(h)
    for d in apiDefines(api): defs.add(d)
  for d in opts.defines: defs.add(d)
  let std = opts.standard
  let bt = currentCompileFlags()
  # Debug information follows the build's ``debugInfo`` choice
  # (``currentDebugInfo``: ``debugInfo`` if given, else an explicit
  # ``buildType``, else the implicit ``debug``'s ``full``), and ``none`` says
  # ``-g0`` rather than leaving the flag out, so the choice is explicit.
  let di = currentDebugInfo()
  gcc(source = opts.source, output = opts.target,
    compileOnly = true,
    pic = opts.pic,
    includeDirs = includeDirs,
    defines = defs,
    standard = std,
    optimization = bt.optimization,
    debug3 = di == diFull,
    noDebugInfo = di == diNone)

proc gccLink*(opts: LinkOptions): BuildActionDef =
  ## gcc-shaped link action.
  var libs: seq[string] = @[]
  var libDirs: seq[string] = @[]
  for dep in opts.deps:
    for l in apiLinks(dep.api): libs.add(l)
    # Where the dep's own edge writes it, which is where ``-l`` must look;
    # never ``installPrefix``, a staged-install path no edge writes.
    if dep.linkDir.len > 0 and dep.linkDir notin libDirs:
      libDirs.add(dep.linkDir)
  let firstObj =
    if opts.objects.len > 0 and opts.objects[0].outputs.len > 0:
      opts.objects[0].outputs[0]
    else: opts.target
  result = gcc(
    source = firstObj,
    output = opts.target,
    shared = (opts.kind == lokShared),
    staticLink = (opts.kind == lokStatic),
    # Only a shared library carries a SONAME; on an executable
    # ``-soname`` would stamp a ``DT_SONAME`` no loader reads.
    soname = (if opts.kind == lokShared: opts.soname else: ""),
    libs = libs,
    libDirs = libDirs,
    # ``debugInfo = none``: the linker writes no debug section, so objects
    # this build did not compile (the C library's start-up files) add none.
    linkNoDebugInfo = currentDebugInfo() == diNone,
    # Order after the objects and after the edges of every library
    # ``-l`` names, so the link cannot start before those edges have run.
    after = opts.objects & linkPrerequisites(opts.deps))

proc gccArchive*(opts: ArchiveOptions): BuildActionDef =
  ## Use the canonical archiver's existing typed CLI and provisioning identity.
  ## The aggregate binutils selector may resolve to ld, which is not ar.
  var objects: seq[string]
  for obj in opts.objects:
    objects.add(if obj.outputs.len > 0: obj.outputs[0] else: "")
  binutilsModule.ar(
    modifiers = (if opts.modifiers.len > 0: opts.modifiers else: DefaultArModifiers),
    archive = opts.target, objects = objects, after = opts.objects)

proc gccStrip*(opts: StripOptions): BuildActionDef =
  ## The canonical ``strip`` package's typed call and provisioning identity,
  ## as ``gccArchive`` does for ``ar``: the aggregate binutils selector
  ## declares no ``strip`` and may resolve to ld. ``target`` must name a
  ## path other than the input: an in-place strip would rewrite the
  ## producing edge's declared output, so it raises ``ValueError``
  ## (``separateStripOutput``). The edge runs after the edge that produces
  ## its input.
  let input = if opts.input.outputs.len > 0: opts.input.outputs[0] else: ""
  binutilsModule.strip(
    output = binutilsModule.separateStripOutput(input, opts.target),
    keepSymbols = opts.keepSymbols, input = input, after = [opts.input])
