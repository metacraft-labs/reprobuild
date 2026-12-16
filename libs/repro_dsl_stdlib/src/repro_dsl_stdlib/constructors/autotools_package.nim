## DSL-port M9.R.2b — Layer-1 ``autotools_package`` multi-artifact
## constructor.
##
## Internally drives ``<srcDir>/configure`` + ``make`` + ``make
## install DESTDIR=...`` and returns an ``AutotoolsPackageResult``.
##
## ## M9.R.12.1 — configure edge routed through ``inlineExecCall``
##
## The configure edge used to call ``sh_module.shell`` which records a
## typed ``publicCliCall("sh", "sh", ...)``. The engine's path-mode
## resolver requires a profile for any non-builtin executable name in
## the lowering pipeline. Recipes consuming ``autotools_package`` were
## NOT declaring ``"sh"`` in their ``nativeBuildDeps:`` block (only
## ``gcc`` / ``make`` / ``perl`` / etc.), so the resolver hard-failed
## with ``tool-resolution failed: action sh-<hex> references executable
## sh but no tool profile was resolved for it`` for every from-source
## autotools recipe (binutils, expat, autoconf, etc.).
##
## The fix mirrors the production ``from-source-custom`` convention:
## emit the configure action via ``inlineExecCall(["sh", "-c", script],
## ...)`` with intrinsic ``sh``, ``awk``, and ``diff`` tool identities.
## The engine recognises
## ``reprobuild.builtin.exec`` calls in ``lowerGraphAction`` and skips
## profile lookup; the ``toolIdentityRefs`` ride lets the engine
## prepend the resolved ``sh`` bin dir to PATH at fork time via the
## ``BuildEngineConfig.toolIdentityResolver`` hook. ``sh`` itself still
## resolves through the stdlib ``package sh`` provisioning channels
## (nix / scoop / tarball) via the M9.R.9 / M9.R.10a fall-through path.
##
## ## M9.R.12.4 — auto-emit fetch action when recipe declared one
##
## Recipes that ship a ``fetch:`` block (URL + sha256) AND an explicit
## ``build:`` block (like every from-source-* recipe in
## ``recipes/packages/source/``) used to land in a state where the
## convention layer's ``emitFragment`` was skipped (per-project
## providers don't dispatch through the standard provider) but the
## recipe's ``build:`` body assumed the convention emitted a fetch
## action that wrote the extracted source to ``./src/``. Result: the
## configure step ran with the source missing, ``./src/configure``
## failed with ``No such file or directory``, exit 127.
##
## ``autotools_package`` now reads ``registeredFetchSpec(packageName)``
## via ``currentOwningPackage()`` + ``activeProviderProjectRoot()`` and
## emits a fetch action when the
## spec carries a non-empty URL + hashHex. The configure action gains
## a dep on the fetch action's stamp output so the engine sequences
## them correctly. When no fetch is registered the helper is inert and
## the constructor's behaviour matches the M9.R.12.1 baseline byte-
## for-byte — recipes that explicitly drove ``shell "git clone ..."``
## in their ``build:`` body before this milestone still work.

{.experimental: "callOperator".}

import std/[options, os, osproc, strutils]

import repro_project_dsl

import ../types/package_result
# ``sh`` is no longer invoked through the typed CLI surface (the
# configure edge below uses ``inlineExecCall`` instead), but the module
# import is preserved so the ``package sh:`` provisioning blocks land
# in ``registeredPackages()`` and the M9.R.9 / M9.R.10a stdlib fall-
# through path can resolve the intrinsic tool identities for the
# configure action's PATH plumbing at fork time.
import ../packages/sh as sh_module
# Autoconf's config.status substitutes with awk, while configure scripts
# compare generated files with diff. Register their provisioning even when a
# recipe imports this constructor directly and declares neither tool itself.
import ../packages/host_system_tools as host_system_tools_module
import ../packages/make as make_module
# M9.R.14c.8 — auto-import the autotools regen layer + m4 + perl so
# their stdlib ``package <name>:`` provisioning blocks land in
# ``registeredPackages()`` for any recipe that consumes
# ``autotools_package``. Without this, the recipe's
# ``nativeBuildDeps: "autoconf"`` carries an executable name but no
# provisioning channels (``toInterfaceToolUse`` matches on
# ``pkg.packageName`` against the registered set), so the bootstrap
# cycle-break's stdlib fall-through fails with "no provisioning
# channel declared".
import ../packages/autoconf as autoconf_module
import ../packages/automake as automake_module
import ../packages/libtool as libtool_module
import ../packages/m4 as m4_module
import ../packages/perl as perl_module
import ../packages/fontforge as fontforge_module
import ../packages/libacl as libacl_module
# M9.R.14d.3 — also auto-import gcc + pkg-config so application
# recipes that consume autotools_package pick up those stdlib
# provisioning channels for the cycle-break fall-through. libxml2
# happens to build without this because the runtime registry was
# already warm from an earlier smoke iteration, but a fresh recipe
# (or a clean environment) trips with "no provisioning channel
# declared" on ``nativeBuildDeps: "gcc"``.
import ../packages/gcc as gcc_module
import ../packages/pkg_config as pkg_config_module
import ../active_context
import ../adapters/cross_zig
import ../operations/zig_c

# ---------------------------------------------------------------------------
# Fetch action (M9.R.12.4)
# ---------------------------------------------------------------------------

const FetchScratchSubdir = ".repro/fetch"

const AutotoolsWindowsInstallArgConversionExclusions* =
  "prefix=;exec_prefix=;bindir=;sbindir=;libdir=;includedir=;" &
  "datarootdir=;datadir=;mandir=;infodir=;DESTDIR="

proc addWindowsInstallArgConversionExclusions(
    env: var seq[(string, string)]) =
  ## Recursive Automake installs pass POSIX install directories back to a
  ## native make executable. MSYS must leave those VAR=/path arguments intact.
  when defined(windows):
    for i, entry in env:
      if entry[0] == "MSYS2_ARG_CONV_EXCL":
        var merged = entry[1]
        for exclusion in AutotoolsWindowsInstallArgConversionExclusions.split(';'):
          if exclusion.len > 0 and exclusion notin merged.split(';'):
            if merged.len > 0 and not merged.endsWith(";"):
              merged.add(';')
            merged.add(exclusion)
        env[i] = (entry[0], merged)
        return
    env.add(("MSYS2_ARG_CONV_EXCL",
      AutotoolsWindowsInstallArgConversionExclusions))

proc sanitizedPackageName(packageName: string): string =
  ## Lower the package name to the limited character set the build
  ## engine's action-id slot accepts (alphanumerics + ``-``/``_``/``.``).
  ## Used by every autotools_package-emitted action id to derive a
  ## stable per-package suffix.
  var sanitized = ""
  for ch in packageName:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      sanitized.add(ch)
    else:
      sanitized.add('_')
  if sanitized.len == 0:
    sanitized = "x"
  sanitized

proc autotoolsFetchActionId(packageName: string): string =
  ## Stable per-package fetch action id. Distinct from the
  ## ``ccpp-fetch-<pkg>`` id used by the standard-provider's convention
  ## layer so the two emitters can coexist (e.g. a recipe routed through
  ## both a convention sentinel + an autotools_package constructor body
  ## won't collide on the action registry).
  "autotools-fetch-" & sanitizedPackageName(packageName)

proc maybeEmitFetchAction(packageName, projectRoot, extractedRel: string):
    Option[BuildActionDef] =
  ## Look up the package's registered ``fetch:`` spec; emit a fetch
  ## action when the URL + hash are present. Returns ``none`` for
  ## recipes that don't declare ``fetch:`` (the constructor's pre-
  ## M9.R.12.4 behaviour). Caller threads the returned action's id +
  ## stamp into the configure action's ``deps`` + ``inputs``.
  if packageName.len == 0 or projectRoot.len == 0:
    return none(BuildActionDef)
  let spec = registeredFetchSpec(packageName)
  if spec.url.len == 0 or spec.hashHex.len == 0:
    return none(BuildActionDef)
  let fetchActionId = autotoolsFetchActionId(packageName)
  for action in registeredBuildActions():
    if action.id == fetchActionId:
      return some(action)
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
  # M9.R.15q.5.4 — support a relative ``file:./vendor/...`` URL form so
  # recipes that vendor a tarball can reference it without baking the
  # host's absolute path into the recipe. The relative path is resolved
  # against ``projectRoot`` (the recipe directory). curl rejects bare
  # ``./`` paths in ``file://`` URLs, so the resolution happens at
  # emission time -- the rewritten URL is a normal ``file:///`` URL
  # with an absolute filesystem path.
  var resolvedUrl = spec.url
  if resolvedUrl.startsWith("file:./") or resolvedUrl.startsWith("file:../"):
    let relPath = resolvedUrl[5 .. ^1]  # strip "file:" prefix
    let absPath = projectRoot / relPath
    let posixAbs = absPath.replace("\\", "/")
    resolvedUrl = "file://" & posixAbs
  let fetchToolRefs = shellFetchToolIdentityRefs(hashTools,
    copiesDataFile = spec.kind == dfkDataFile,
    archiveUrl = resolvedUrl)
  let escapedHash = spec.hashHex.replace("\"", "\\\"")
  let escapedTarball = tarball.replace("\\", "/").replace("\"", "\\\"")
  let escapedExtracted = extracted.replace("\\", "/").replace("\"", "\\\"")
  let staged = extracted & ".repro-extract-" & spec.hashHex
  let escapedStaged = staged.replace("\\", "/").replace("\"", "\\\"")
  var script = "set -e; "
  script.add("rm -rf \"" & escapedStaged & "\"; ")
  script.add("mkdir -p \"" & escapedStaged & "\"; ")
  # Download (curl) → hash-verify → extract → write stamp. ``file://``
  # URLs are handled by curl natively for the vendored-tarball case.
  script.appendCurlDownload(tarball, resolvedUrl)
  case spec.hashAlg
  of dshaSha256:
    script.add("echo \"" & escapedHash & "  " & escapedTarball &
      "\" | sha256sum -c -; ")
  of dshaBlake3:
    script.add("echo \"" & escapedHash & "  " & escapedTarball &
      "\" | b3sum -c -; ")
  # M9.R.13b.4 — ``--force-local`` is the standard GNU/MSYS2 tar flag
  # that tells the extractor not to interpret a leading ``X:`` (drive
  # letter) as ``host:`` -- without it, ``tar -xf D:/.../foo.tar``
  # fails with ``tar: Cannot connect to D: resolve failed`` on Windows
  # tar implementations (MSYS2 / Git-for-Windows) that default to
  # rsh-style host parsing. See:
  # https://www.gnu.org/software/tar/manual/html_node/local.html
  #
  # Portable-Macos-Sandbox-Tools: the flag is GNU-tar-only. macOS ships
  # Apple's BSD ``tar`` (``/usr/bin/tar`` is libarchive ``bsdtar``), which
  # REJECTS ``--force-local`` with ``Option --force-local is not supported``
  # and aborts the extract. BSD tar also never does rsh-style host parsing on
  # a leading drive letter, so the flag is unnecessary off Windows. Emit it
  # only on Windows, where the MSYS2/Git GNU tar needs it. Linux GNU tar would
  # accept it but does not need it either, so gating on Windows keeps the
  # emitted script minimal and portable across all three host tar flavours.
  if spec.kind == dfkDataFile:
    script.add("cp \"" & escapedTarball & "\" \"" &
      escapedStaged & "/source\"; ")
  else:
    script.appendTarExtraction(tarball, staged, spec.extractStrip)
  script.add("rm -rf \"" & escapedExtracted & "\"; ")
  script.add("mv \"" & escapedStaged & "\" \"" & escapedExtracted & "\"; ")
  script.appendVerifiedFetchStamp(stamp)
  let argv = @["sh", "-c", script]
  # The fetch action is a pure source-acquisition step
  # (download → verify → extract): it has NO monitorable file-dependency
  # evidence — its only "inputs" are the declared URL + content hash, which
  # are already folded into the action fingerprint and the emitted stamp.
  # Per Monitor-Hook-Shim.md:501 an action with no monitorable evidence must
  # be FAILED or made NON-CACHEABLE; it must NEVER be marked
  # complete-on-declared-inputs (the removed declared-only policy — see
  # Reprobuild-Development.milestones.org M17). So the action is marked
  # NON-CACHEABLE (always re-run): the network fetch is cheap relative to the
  # build it feeds, and re-running is the safe behaviour for a step whose
  # read-set the engine cannot verify. It still uses ``automaticMonitorPolicy``
  # so that, when the action IS monitored, any incidental file reads are
  # captured rather than silently ignored.
  let act = buildAction(
    id = fetchActionId,
    call = inlineExecCall(argv),
    inputs = @[],
    outputs = @[stamp],
    pool = "fetch",
    cacheable = false,
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "autotools_package.fetch." & hashAlgTag,
    env = shellFetchRuntimeEnv(),
    networkEscapeHatch = shellFetchNetworkEscapeHatch(hashTools[0]),
    toolIdentityRefs = fetchToolRefs)
  some(act)

# ---------------------------------------------------------------------------
# Constructor
# ---------------------------------------------------------------------------

proc autotools_package*(srcDir: string;
                        buildDir = "build";
                        destdir = "out";
                        prefix = "/usr";
                        configureOptions: seq[string] = @[];
                        makeJobs = 0;
                        makeDependencyPolicy = automaticMonitorPolicy();
                        postInstallDependencyPolicy = automaticMonitorPolicy();
                        installTarget = "install";
                        configureScriptName = "configure";
                        prefixFlagFormat = "--prefix=";
                        patchHardcodedFile = false;
                        allowSourceWrites = false;
                        skipConfigure = false;
                        makeVars: seq[string] = @[];
                        installMakeVars: seq[string] = @[];
                        srcPatches: seq[string] = @[];
                        postConfigureCommands: seq[string] = @[];
                        postInstallCommands: seq[string] = @[];
                        extraEnv: seq[(string, string)] = @[];
                        configureOutputFiles: seq[string] = @["Makefile"]):
                        AutotoolsPackageResult =
  ## Configure → build → install pipeline for an upstream autotools
  ## project. The configure step is emitted via ``inlineExecCall`` so
  ## the engine skips path-mode profile lookup for ``sh`` (recipes
  ## consuming this constructor don't need to declare ``"sh"`` in
  ## ``nativeBuildDeps:``); the subsequent steps run ``make`` typed-
  ## style and rely on the recipe's existing ``"make"`` dep.
  ##
  ## When the active package declares a ``fetch:`` block (M9.R.12.4) a
  ## fetch action is auto-emitted and the configure action gains a dep
  ## on its stamp so the configure step doesn't run before the source
  ## tree is extracted.
  ##
  ## ``makeJobs`` caps compile and install parallelism when greater than zero;
  ## zero selects the host-aware default. ``makeDependencyPolicy`` replaces the
  ## make tool's automatic-monitor default when an upstream build emits a
  ## recognized dependency report. ``postInstallDependencyPolicy`` provides
  ## the corresponding recipe-root-relative evidence for mirror and stage
  ## actions. ``makeVars`` supplies GNU make command-line assignments shared by
  ## the compile and install invocations; ``installMakeVars`` adds assignments
  ## used only by the install invocation. ``postConfigureCommands`` supplies
  ## shell commands that run from the configured build directory after a
  ## successful configure and before the make edge. ``postInstallCommands``
  ## supplies shell commands that run after ``make install`` and before the
  ## terminal libtool-archive cleanup. Those commands receive the absolute
  ## staged install path in ``REPRO_AUTOTOOLS_INSTALL_ROOT``. ``extraEnv``
  ## supplies recipe-specific environment overrides to the configure, compile,
  ## and install actions. The values are kept outside the typed call identity,
  ## matching the other package constructors.
  ## ``configureOutputFiles`` names stable generated files relative to the build
  ## directory. Declare the files make needs so their deletion or modification
  ## invalidates configure reuse; use custom names for nonstandard upstreams.
  # M9.R.15a.3 — accept a custom prefix flag format (openssl's
  # ``./Configure`` uses ``--prefix=`` like autotools, but Configure
  # also accepts ``--openssldir=`` etc. via the same channel; we keep
  # the parameter open). Empty string drops the prefix arg entirely
  # (recipes that don't honour ``--prefix=`` opt out by setting
  # ``prefixFlagFormat = ""``).
  # A zig target is threaded through the toolchain environment (CC, CXX,
  # AR, RANLIB name the `cross_zig` wrappers) and, for an Autoconf-generated
  # configure, `--host`; any other non-native target still refuses.
  let zigTarget = activeZigCrossTarget()
  var crossEnv: seq[(string, string)]
  var zigHost = ""
  var zigWrappers: BuildActionDef
  if zigTarget != nil:
    requireZigDeclared("autotools_package")
    let wrapperDir = zigCrossWrapperDir(activeProviderProjectRoot(),
      zigTarget.triple)
    for (name, role) in [("CC", "cc"), ("CXX", "c++"), ("AR", "ar"),
                         ("RANLIB", "ranlib")]:
      crossEnv.add((name, wrapperDir / role))
    zigHost = zigCrossTarget(zigTarget.triple).zigTarget
    zigWrappers = emitZigCrossWrappersAction(activeProviderProjectRoot(),
      currentOwningPackage(), zigTarget.triple)
  else:
    requireCrossTargetConsulted("autotools_package")
  # A target build's build tree (and the staging tree inside it) is keyed by
  # the target, so a native and a target configure of one recipe never
  # share (and wipe) one tree (CLI/build.md §"Cross Targets: `--target`").
  let buildDir = targetKeyedDir(buildDir)
  # The recipe's own entries win over the cross toolchain's (explicit wins).
  # `ShellHostSystemEnv` (Windows: `MSYSTEM=MINGW64`) keeps `config.guess`
  # on a MinGW host for the configure, make and install actions below; see
  # its note in `packages/sh.nim`.
  var effectiveEnv = crossEnv & sh_module.ShellHostSystemEnv
  for (name, value) in extraEnv:
    var replaced = false
    for i in 0 ..< effectiveEnv.len:
      if effectiveEnv[i][0] == name:
        effectiveEnv[i] = (name, value)
        replaced = true
    if not replaced: effectiveEnv.add((name, value))
  var configureArgs: seq[string] = @[]
  if prefixFlagFormat.len > 0:
    configureArgs.add(prefixFlagFormat & prefix)
  for o in configureOptions:
    configureArgs.add(o)
  # M9.R.14b.3: out-of-tree autotools pattern. The previous shape ran
  # ``./src/configure`` from the recipe root, which wrote ``Makefile``
  # directly into the recipe root, NOT into the ``buildDir`` subdir
  # where the downstream make actions execute. On Linux this
  # surfaced as ``make: *** build: No such file or directory.  Stop.``
  # — the ``-C build`` flag pointed at a directory that ``configure``
  # had never created. (Pre-M9.R.14b the issue was hidden because the
  # Linux smoke trip happened earlier, at runquotad resolution.)
  #
  # The fix is the canonical autotools out-of-tree pattern: create the
  # buildDir, cd into it, run ``../src/configure`` (relative path
  # adjusts srcDir from a buildDir vantage point), so the generated
  # ``Makefile`` lands under ``buildDir/`` exactly where the downstream
  # make actions run. This mirrors the gcc
  # recipe's ``from-source-custom`` four-shell-action sequence (mkdir
  # / cd / configure / make) but keeps it inline so the higher-level
  # ``autotools_package`` constructor stays a single fire-and-forget
  # call site for recipes.
  #
  # ``srcDir`` is treated as a recipe-root-relative path; from the
  # buildDir vantage point we walk back to the recipe root, then down
  # into ``srcDir``. A one-level ``build`` dir therefore still yields
  # ``../src``, while nested scratch dirs such as
  # ``.repro/build/<pkg>`` yield ``../../../src``.
  proc recipeRelativeShellPath(value: string): string =
    result = value.replace("\\", "/")
    while result.startsWith("./"):
      result = result[2 .. ^1]

  proc sourcePathFromBuildDir(srcDir, buildDir: string): string =
    let relSrc = recipeRelativeShellPath(srcDir)
    if relSrc.len > 0 and relSrc[0] == '/':
      return relSrc
    let relBuild = recipeRelativeShellPath(buildDir)
    var parentWalk = ""
    if relBuild.len > 0 and relBuild != ".":
      for part in relBuild.split('/'):
        if part.len == 0 or part == ".":
          continue
        parentWalk.add("../")
    parentWalk & relSrc

  let relSrcDir = recipeRelativeShellPath(srcDir)
  let relBuildDir = recipeRelativeShellPath(buildDir)
  let shellBuildDir = relBuildDir
  let srcFromBuild = sourcePathFromBuildDir(srcDir, buildDir)
  # M9.R.15a.3 — ``configureScriptName`` defaults to ``configure`` for
  # vanilla autotools; openssl-style projects pass ``"Configure"``
  # (uppercase, Perl-driven). The shape stays out-of-tree.
  # M9.R.15p.2.5 — optional ``autoreconf -fi`` bootstrap. Some upstream
  # tarballs (e.g. libcanberra 0.30 from 2012) ship a pre-generated
  # ``configure`` script whose libtool macros hardcode ``/usr/bin/file``
  # and other ancient distro paths that fail in sandboxed builds. Re-
  # running ``autoreconf -fi`` against the recipe's host autoconf +
  # automake + libtool regenerates ``configure`` with up-to-date
  # libtool macros that probe ``$PATH`` for the file/magic utility
  # instead. The bootstrap runs FROM ``srcDir`` (the extracted source
  # tree) via a subshell, then control returns to the recipe root for
  # the out-of-tree configure pattern.
  # M9.R.15p.2.5 — when ``patchHardcodedFile`` is true, regenerate the
  # bundled configure script via ``autoreconf -fi`` with the host
  # toolchain's autoconf/automake/libtool/pkg-config macros. Old
  # upstream tarballs (e.g. libcanberra 0.30 from 2012) ship a
  # pre-generated ``configure`` script whose libtool macros hardcode
  # ``/usr/bin/file`` and whose pkg.m4 macros (``PKG_PROG_PKG_CONFIG``
  # / ``PKG_CHECK_MODULES``) were left unexpanded. Without the
  # bootstrap they fail in sandboxed builds with literal
  # "command not found" + "syntax error" — the macros never expanded
  # to portable shell.
  #
  # We thread ``ACLOCAL_PATH`` through every aclocal m4 dir we can
  # find under the host toolchain (pkg.m4, libtool.m4, gtk-doc.m4
  # if present, etc.) so autoconf sees them at re-bootstrap time. The
  # GTK_DOC_CHECK macro is satisfied by planting a small inline
  # ``gtkdocize`` stub (and a corresponding empty
  # ``gtkdoc/gtk-doc.make``) when the real gtkdocize isn't on PATH,
  # mirroring the upstream ``autogen.sh``'s own fallback path.
  let bootstrapPrefix =
    if patchHardcodedFile:
      "( cd " & srcDir & " && " &
      "aclocal_dirs=$(find $(dirname $(which automake) 2>/dev/null)/../../../*/share/aclocal -maxdepth 0 -type d 2>/dev/null | tr '\\n' ':'); " &
      "for tool in pkg-config libtool autoconf automake; do " &
      "  bin=$(which $tool 2>/dev/null); " &
      "  if [ -n \"$bin\" ]; then " &
      "    ad=$(dirname $bin)/../share/aclocal; " &
      "    if [ -d \"$ad\" ]; then aclocal_dirs=\"$ad:$aclocal_dirs\"; fi; " &
      "  fi; " &
      "done; " &
      "for bin_dir in $(printf '%s' \"$PATH\" | tr ':' '\\n'); do " &
      "  ad=\"$bin_dir/../share/aclocal\"; " &
      "  if [ -d \"$ad\" ]; then aclocal_dirs=\"$ad:$aclocal_dirs\"; fi; " &
      "done; " &
      "for sp in /nix/store/*-pkg-config-*/share/aclocal /nix/store/*-libtool-*/share/aclocal /nix/store/*-gtk-doc-*/share/aclocal /nix/store/*-libgcrypt-*-dev/share/aclocal /nix/store/*-libgpg-error-*-dev/share/aclocal; do " &
      "  if [ -d \"$sp\" ]; then aclocal_dirs=\"$sp:$aclocal_dirs\"; fi; " &
      "done; " &
      "export ACLOCAL_PATH=\"$aclocal_dirs\"; " &
      "perl_bin=$(which perl 2>/dev/null); " &
      "if [ -n \"$perl_bin\" ]; then " &
      "  perl_prefix=$(dirname \"$(dirname \"$perl_bin\")\"); " &
      "  perl_lib=\"$perl_prefix/lib/perl5\"; " &
      "  if [ -d \"$perl_lib\" ]; then " &
      "    export PERL5LIB=\"$perl_lib${PERL5LIB:+:$PERL5LIB}\"; " &
      "  fi; " &
      "  autoconf_bin=$(which autoconf 2>/dev/null); " &
      "  if [ -n \"$autoconf_bin\" ]; then " &
      "    autoconf_prefix=$(dirname \"$(dirname \"$autoconf_bin\")\"); " &
      "    autoconf_share=\"$autoconf_prefix/share/autoconf\"; " &
      "    if [ -d \"$autoconf_share\" ]; then " &
      "      export autom4te_perllibdir=\"$autoconf_share\"; " &
      "      export autom4te_buildauxdir=\"$autoconf_share/build-aux\"; " &
      "      export AC_MACRODIR=\"$autoconf_share\"; " &
      "      relocated_autom4te_cfg=$(mktemp); " &
      "      sed \"s|/usr/share/autoconf|$autoconf_share|g\" \"$autoconf_share/autom4te.cfg\" > \"$relocated_autom4te_cfg\"; " &
      "      export AUTOM4TE_CFG=\"$relocated_autom4te_cfg\"; " &
      "      export trailer_m4=\"$autoconf_share/autoconf/trailer.m4\"; " &
      "      export PERL5LIB=\"$autoconf_share${PERL5LIB:+:$PERL5LIB}\"; " &
      "    fi; " &
      "  fi; " &
      "  automake_bin=$(which automake 2>/dev/null); " &
      "  if [ -n \"$automake_bin\" ]; then " &
      "    automake_prefix=$(dirname \"$(dirname \"$automake_bin\")\"); " &
      "    automake_share=$(find \"$automake_prefix/share\" -maxdepth 1 -type d -name 'automake-*' 2>/dev/null | head -n 1); " &
      "    aclocal_share=$(find \"$automake_prefix/share\" -maxdepth 1 -type d -name 'aclocal-*' 2>/dev/null | head -n 1); " &
      "    if [ -n \"$automake_share\" ]; then " &
      "      export AUTOMAKE_LIBDIR=\"$automake_share\"; " &
      "      export PERL5LIB=\"$automake_share${PERL5LIB:+:$PERL5LIB}\"; " &
      "    fi; " &
      "    if [ -n \"$aclocal_share\" ]; then " &
      "      export ACLOCAL_AUTOMAKE_DIR=\"$aclocal_share\"; " &
      "      export ACLOCAL_PATH=\"$aclocal_share:$ACLOCAL_PATH\"; " &
      "    fi; " &
      "    system_aclocal=\"$automake_prefix/share/aclocal\"; " &
      "    if [ -d \"$system_aclocal\" ]; then " &
      "      export ACLOCAL=\"aclocal --system-acdir=$system_aclocal${aclocal_share:+ --automake-acdir=$aclocal_share}\"; " &
      "    fi; " &
      "  fi; " &
      "  perl_tool_dir=$(mktemp -d); " &
      "  for perl_tool in autoreconf autoconf autoheader autom4te autoscan autoupdate ifnames aclocal automake; do " &
      "    real_perl_tool=$(which \"$perl_tool\" 2>/dev/null); " &
      "    if [ -n \"$real_perl_tool\" ]; then " &
      "      printf '#!/bin/sh\\nexec \"%s\" \"%s\" \"$@\"\\n' \"$perl_bin\" \"$real_perl_tool\" > \"$perl_tool_dir/$perl_tool\"; " &
      "      chmod +x \"$perl_tool_dir/$perl_tool\"; " &
      "    fi; " &
      "  done; " &
      "  export PATH=\"$perl_tool_dir:$PATH\"; " &
      "  export AUTOCONF=autoconf; " &
      "  export AUTOHEADER=autoheader; " &
      "  export AUTOM4TE=autom4te; " &
      "  export AUTOMAKE=automake; " &
      "fi; " &
      "if ! command -v gtkdocize >/dev/null 2>&1; then " &
      "  mkdir -p gtkdoc && [ -f gtkdoc/gtk-doc.make ] || echo 'EXTRA_DIST =' > gtkdoc/gtk-doc.make; " &
      "  stubdir=$(mktemp -d); " &
      "  printf '#!/bin/sh\\nexit 0\\n' > \"$stubdir/gtkdocize\"; " &
      "  chmod +x \"$stubdir/gtkdocize\"; " &
      "  export PATH=\"$stubdir:$PATH\"; " &
      "fi && " &
      "autoreconf -fi ) && "
    else:
      ""
  # M9.R.15q.11.4 — ``skipConfigure = true`` for raw-Makefile packages
  # (libcap, linux-kernel, busybox etc.) that ship NO ``configure``
  # script but DO use ``make`` against a Makefile in the source tree
  # itself. The configure edge becomes a stamp-only ``mkdir -p buildDir
  ## && cp -r src/* buildDir/`` so the downstream make actions use the
  ## source-tree Makefile in-place; configureOptions are then
  ## passed as ``make`` command-line ``VAR=VALUE`` overrides via the
  ## downstream build/install action's ``vars`` slot (recipe sets them
  ## via ``configureOptions`` which we forward).
  ##
  ## The script runs in the RECIPE ROOT (same pwd as the configure
  ## script does pre-cd), so the copy source is ``srcDir`` verbatim
  ## (e.g. ``src/`` -- NOT ``../src/`` which is the path from inside
  ## buildDir that the configure path uses).
  var patchPrefix = ""
  if srcPatches.len > 0:
    patchPrefix = "set -e; "
    for patchCommand in srcPatches:
      patchPrefix.add(patchCommand & "; ")
  # A configure action runs only on a cache miss. Reset its out-of-tree
  # output first so a changed source archive cannot reuse generated files
  # or objects from the previous source identity. In-source builds keep the
  # extracted source tree intact.
  let cleanBuildPrefix =
    if relBuildDir == relSrcDir:
      "set -e; "
    else:
      "set -e; rm -rf -- " & quoteShell(buildDir) & "; "
  # Autoconf projects that compile helper programs for the build machine
  # consult the *_FOR_BUILD variables instead of the ordinary toolchain
  # flags. Default those variables from the source toolchain environment so
  # native probes retain its sysroot headers and libraries. Recipes can still
  # provide explicit build-machine values through extraEnv.
  let nativeBuildEnvPrefix =
    "export CC_FOR_BUILD=\"${CC_FOR_BUILD:-gcc}\"; " &
    "export CFLAGS_FOR_BUILD=\"${CFLAGS_FOR_BUILD:-${CFLAGS:-}}\"; " &
    "export CPPFLAGS_FOR_BUILD=\"${CPPFLAGS_FOR_BUILD:-${CPPFLAGS:-}}\"; " &
    "export LDFLAGS_FOR_BUILD=\"${LDFLAGS_FOR_BUILD:-${LDFLAGS:-}}\"; " &
    "export BUILD_CC=\"${BUILD_CC:-${CC_FOR_BUILD}}\"; " &
    "export BUILD_CFLAGS=\"${BUILD_CFLAGS:-${CFLAGS_FOR_BUILD}}\"; " &
    "export BUILD_CPPFLAGS=\"${BUILD_CPPFLAGS:-${CPPFLAGS_FOR_BUILD}}\"; " &
    "export BUILD_LDFLAGS=\"${BUILD_LDFLAGS:-${LDFLAGS_FOR_BUILD}}\"; "
  var postConfigureSuffix = ""
  for command in postConfigureCommands:
    postConfigureSuffix.add(" && ( " & command & " )")
  let configureStampName = ".repro-configure.stamp"
  var configureScript =
    if skipConfigure:
      patchPrefix & bootstrapPrefix &
      cleanBuildPrefix & "mkdir -p " & shellBuildDir & " && cp -aL " &
        relSrcDir & "/. " & shellBuildDir & "/"
    else:
      patchPrefix & bootstrapPrefix &
      cleanBuildPrefix & "mkdir -p " & shellBuildDir & " && cd " &
        shellBuildDir & " && " & nativeBuildEnvPrefix &
        (if zigHost.len > 0:
          # `--host` only for an Autoconf-generated script: a hand-written
          # configure (zlib's) rejects unknown options and takes the
          # toolchain from CC / AR / RANLIB alone.
          "REPRO_CROSS_HOST=; if grep -q 'Generated by GNU Autoconf' " &
            srcFromBuild & "/" & configureScriptName & "; then " &
            "REPRO_CROSS_HOST=--host=" & zigHost & "; fi; "
        else: "") &
        srcFromBuild & "/" & configureScriptName &
        (if zigHost.len > 0: " $REPRO_CROSS_HOST" else: "") & " " &
        configureArgs.join(" ") & postConfigureSuffix
  if relBuildDir != relSrcDir:
    # Keep the configure witness in the tree, but outside make's generated
    # files. Removing the build tree must also invalidate configure reuse.
    let stampPath =
      if skipConfigure: relBuildDir & "/" & configureStampName
      else: configureStampName
    configureScript.add(" && : > " & quoteShell(stampPath))
  let configureArgv = @["sh", "-c", configureScript]
  let call = inlineExecCall(configureArgv)
  let actionId = defaultToolActionId(call)
  # M9.R.12.4 — emit fetch action when the recipe declared ``fetch:``.
  # The extracted-root defaults to ``src`` (mirrors the convention's
  # ``fetchExtractedRoot`` default); recipes that override via
  # ``extractedRoot:`` thread the override through ``DslFetchSpec`` and
  # the helper resolves accordingly.
  let pkgName = currentOwningPackage()
  let projectRoot = activeProviderProjectRoot()
  let extractedRel = block:
    let raw = registeredFetchSpec(pkgName).extractedRoot
    if raw.len > 0: raw else: "src"
  let fetchActOpt = maybeEmitFetchAction(pkgName, projectRoot, extractedRel)
  var configureDeps: seq[string] = @[]
  var configureInputs: seq[string] = @[]
  if zigTarget != nil:
    configureDeps.add(zigWrappers.id)
    for output in zigWrappers.outputs:
      configureInputs.add(output)
  if fetchActOpt.isSome:
    let fetchAct = fetchActOpt.get()
    configureDeps.add(fetchAct.id)
    for output in fetchAct.outputs:
      configureInputs.add(output)
  # M9.R.79.3 — declare the write scope + read-only source scope for
  # spec R7 (double-write reject) + R6 (source-write reject).  The
  # configure action writes ``Makefile`` under ``<buildDir>`` (the
  # out-of-tree autotools pattern); it reads ``configure`` from
  # ``<srcDir>`` but must NOT write there.  When ``patchHardcodedFile``
  # is true the bootstrap runs ``autoreconf -fi`` inside srcDir which
  # DOES regenerate files there — in that mode the source scope is
  # legitimately mutable so we skip the readOnlyRoots declaration.
  # (The regen writes are the exception R6 line 268 documents as
  # "action explicitly owns the target location".)
  # ``allowSourceWrites`` covers configure scripts that legitimately
  # refresh generated files under srcDir despite running out-of-tree.
  # It must be requested explicitly so ordinary source trees remain
  # protected by R6.
  let m9r79ConfBuildDirAbs =
    if projectRoot.len > 0: projectRoot / buildDir
    else: buildDir
  let m9r79ConfSrcDirAbs =
    if projectRoot.len > 0: projectRoot / srcDir
    else: srcDir
  var configureIgnoredRoots, configureOutputs: seq[string] = @[]
  if relBuildDir != relSrcDir:
    configureOutputs.add(m9r79ConfBuildDirAbs / configureStampName)
    if srcPatches.len == 0 and not patchHardcodedFile:
      # Cleanup runs first, so later make writes are not prior inputs.
      # Patches/bootstrap run before cleanup and may read the old tree.
      configureIgnoredRoots.add(m9r79ConfBuildDirAbs)
  for outputFile in configureOutputFiles:
    configureOutputs.add(m9r79ConfBuildDirAbs / outputFile)
  var m9r79ConfReadOnly: seq[string] = @[]
  if not patchHardcodedFile and not allowSourceWrites and
      srcPatches.len == 0 and
      relBuildDir != relSrcDir:
    m9r79ConfReadOnly.add(m9r79ConfSrcDirAbs)
  let configureEdge = buildAction(
    id = actionId,
    call = call,
    deps = configureDeps,
    inputs = configureInputs,
    outputs = configureOutputs,
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(configureIgnoredRoots),
    commandStatsId = "autotools_package.configure",
    toolIdentityRefs = (if zigTarget != nil: @["sh", "awk", "diff", "grep"]
                        else: @["sh", "awk", "diff"]),
    env = effectiveEnv,
    declaredOutputs = @[m9r79ConfBuildDirAbs],
    readOnlyRoots = m9r79ConfReadOnly)
  # M9.R.13b.5 — thread the configure edge as a sequencing dep through
  # the ``make`` build + install actions. Without this the engine sees
  # three independent actions (configure, compile, install) and may
  # schedule the compile concurrently with configure -- the recipe's
  # ``./src/configure`` writes ``build/Makefile`` which the make
  # invocations require as input, so an out-of-order schedule fails
  # with ``make: *** No rule to make target ...`` / ``Makefile not
  # found``. cmake_package + meson_package don't trip on this because
  # their configure actions declare ``buildDir`` as an output and the
  # build action declares ``buildDir`` as an input, so
  # ``inferDeclaredActionDeps`` (M5 / Recipe-Val M8) auto-wires the
  # edge via the output-producer table. The make typed CLI doesn't
  # carry a buildDir output slot so we have to wire it
  # explicitly via the ``after:`` parameter the typed-tool macro
  # generator emits on every typed-tool call site.
  #
  # M9.R.14c.1 — parallel make via ``MAKEFLAGS`` env-var injection.
  # The single-threaded make invocation dominated wall time on every
  # autotools-driven from-source recipe (binutils, gcc, expat,
  # autoconf, automake, libtool, ...): a 30-minute binutils compile
  # collapsed to ~4 minutes on a 32-core host once make ran with
  # ``-j N``. We compute ``N = max(1, min(countProcessors(), 8))`` at
  # action-emit time so the speedup applies anywhere.
  #
  # **Determinism guard.** The action's cache fingerprint
  # (``BuildAction.weakFingerprint``) is derived from the action ``id``
  # via ``weakFingerprintFromText(id)`` in ``repro_build_engine``. The
  # autotools make ids are explicit and scoped by package + buildDir.
  # Neither ``extraEnv`` nor the spawned-process ``BuildAction.env``
  # enters the fingerprint. So passing ``MAKEFLAGS=-j N`` via
  # ``extraEnv`` keeps the cache key BYTE-IDENTICAL across hosts with
  # different core counts. Same package + buildDir + source -> same
  # cache key.
  #
  # We deliberately do NOT pass ``-j N`` via the typed ``jobs`` flag
  # because that would put host-local parallelism into the typed CLI
  # surface even though the explicit action id ignores it.
  let jobs =
    if makeJobs > 0: makeJobs
    else: max(1, min(countProcessors(), 8))
  let makeflags = "-j" & $jobs
  # M9.R.15q.11.4 — when ``skipConfigure`` is true, ``configureOptions``
  # are passed as command-line ``VAR=VALUE`` overrides to ``make``
  # (libcap's BUILD_CC=gcc / prefix=/usr / GOLANG=no etc. all flow into
  # the make invocation rather than into a configure script that doesn't
  # exist).
  var buildVars: seq[string] = @[]
  for value in makeVars:
    buildVars.add(value)
  if skipConfigure:
    for o in configureOptions:
      buildVars.add(o)
  var buildEnv: seq[(string, string)] = @[("MAKEFLAGS", makeflags)]
  for envVar in effectiveEnv:
    buildEnv.add(envVar)
  let buildActionId = "autotools-make-build-" &
    sanitizedPackageName(pkgName) & "-" & sanitizedPackageName(buildDir)
  var buildEdge = make(workDir = "", vars = buildVars, targets = @[],
    actionId = buildActionId,
    after = @[configureEdge],
    extraInputs = @[m9r79ConfBuildDirAbs],
    extraEnv = buildEnv)
  buildEdge.dependencyPolicy = makeDependencyPolicy
  setRegisteredActionDependencyPolicy(buildEdge.id, makeDependencyPolicy)
  # M9.R.84 — run make from the configured build directory instead of
  # running from the recipe root with ``make -C <buildDir>``. GNU make
  # and recursive libtool children then report relative writes such as
  # ``src/types.lo`` relative to the build tree, matching where libffi's
  # generated Makefile actually writes them.
  buildEdge.cwdKind = acwdBuild
  buildEdge.cwdCustomPath = buildDir
  setRegisteredActionCwd(buildEdge.id, acwdBuild, buildDir)
  # M9.R.79.3 — compile continues writing to buildDir; source stays
  # read-only.  Sequential edge via ``after = @[configureEdge]`` — R7
  # dep-chain relaxation permits the shared write root.
  setRegisteredActionDeclaredOutputs(buildEdge.id, @[m9r79ConfBuildDirAbs])
  setRegisteredActionReadOnlyRoots(buildEdge.id, m9r79ConfReadOnly)
  # M9.R.14b.3b: install must wait for compile to finish; the prior
  # ``after = @[configureEdge]`` form let the engine schedule install
  # in parallel with compile (both only depended on configure), and
  # install raced ahead expecting object files that compile had not
  # yet emitted. Threading ``buildEdge`` (compile) onto install's
  # ``after`` list is the natural sequencing: configure -> compile ->
  # install. The configure dep is still implied through compile so we
  # don't need to keep it explicitly, but the chain is more readable
  # spelt out.
  # M9.R.14c.11 — libtool requires DESTDIR to be an absolute path:
  #   libtool: error: 'out/usr/lib' must be an absolute directory name
  # The relative ``out`` works for cp/install commands but libtool's
  # install wrapper sanity-checks the destination. We pass DESTDIR via
  # ``extraEnv`` instead of the typed ``vars`` slot so:
  #   1. The absolute path doesn't enter the action's ``callIdentity``
  #      and therefore not the cache fingerprint — same recipe + same
  #      source produces the same cache key on every host.
  #   2. GNU make's ``MAKEFLAGS`` mechanism doesn't apply here (make
  #      reads DESTDIR from env when no command-line override is
  #      present), so this is the standard portable pattern.
  # When the provider context is unavailable (unit-test mode) we leave
  # the env empty; the install action then runs with the relative
  # DESTDIR=out form via ``vars``, preserving legacy behaviour for
  # tests that don't go through engine spawn.
  # M9.R.15a.4 — env-DESTDIR is honoured only by Makefiles that don't
  # already assign ``DESTDIR=`` themselves; openssl's Makefile DOES
  # default it to empty, which silently drops the env value and
  # writes the install into the REAL /usr (destructive). The portable
  # fix is to pass ``DESTDIR=...`` on the make command line — GNU
  # make's command-line overrides ALWAYS win over Makefile
  # assignments, regardless of any ``-e`` switch. Adding it via
  # ``vars`` (positional args) routes through the typed CLI. M9.R.84
  # gives these make edges explicit package/buildDir-scoped ids and
  # moves the execution directory into cwd metadata, so spelling
  # DESTDIR on the command line no longer affects the action id.
  let providerProjectRoot = activeProviderProjectRoot()
  var installVars: seq[string] = @[]
  var installEnv: seq[(string, string)] = @[("MAKEFLAGS", makeflags)]
  for envVar in effectiveEnv:
    installEnv.add(envVar)
  addWindowsInstallArgConversionExclusions(installEnv)
  let installDestdir = (block:
    if providerProjectRoot.len > 0:
      providerProjectRoot / buildDir / destdir
    else:
      destdir).replace('\\', '/')
  installEnv.add(("DESTDIR", installDestdir))
  installVars.add("DESTDIR=" & installDestdir)
  # M9.R.15q.11.4 — propagate skipConfigure VAR overrides into install
  # as well (the install target re-evaluates the Makefile and needs the
  # same prefix=/usr / lib=lib / RAISE_SETFCAP=no etc. assignments).
  if skipConfigure:
    for o in configureOptions:
      installVars.add(o)
  for value in makeVars:
    installVars.add(value)
  # M9.R.29.3 — sudo's ``install:`` target runs ``install -o 0 -g 0``
  # to set the binary uid/gid to root. The non-privileged build user
  # can't chown to root so the action fails with "Operation not
  # permitted". Recipes can opt into a make-time override of
  # ``install_uid`` / ``install_gid`` via the ``installMakeVars``
  # constructor parameter; they end up as GNU-make command-line VAR=val
  # assignments which beat any Makefile-level default.
  for v in installMakeVars:
    installVars.add(v)
  let installActionId = "autotools-make-install-" &
    sanitizedPackageName(pkgName) & "-" & sanitizedPackageName(buildDir)
  var installEdge = make(
    workDir = "",
    targets = @[installTarget],
    vars = installVars,
    actionId = installActionId,
    after = @[configureEdge, buildEdge],
    extraInputs = @[m9r79ConfBuildDirAbs],
    extraEnv = installEnv)
  installEdge.dependencyPolicy = makeDependencyPolicy
  setRegisteredActionDependencyPolicy(installEdge.id, makeDependencyPolicy)
  installEdge.cwdKind = acwdBuild
  installEdge.cwdCustomPath = buildDir
  setRegisteredActionCwd(installEdge.id, acwdBuild, buildDir)
  # M9.R.79.3 — install writes the DESTDIR-staged tree at
  # ``installDestdir``; source stays read-only.  The install-mirror
  # emit stage that runs downstream (see
  # ``types/package_result.emitInstallTreeMirror``) declares its own
  # scope; here we cover the make install step only.
  setRegisteredActionDeclaredOutputs(installEdge.id, @[installDestdir])
  setRegisteredActionReadOnlyRoots(installEdge.id, m9r79ConfReadOnly)
  # M9.R.15p.2.4 — post-install .la-file cleanup. libtool's
  # ``libXXX.la`` archive files embed the upstream ``--prefix`` install
  # path verbatim (e.g. ``/usr/lib/libfoo.la``) but our DESTDIR-staged
  # installs land them at ``<DESTDIR>/usr/lib/libfoo.la``. Downstream
  # consumers' libtool dereferences the prefix-baked path and aborts:
  #   ``/usr/lib/libfoo.la: No such file or directory``
  #   ``libtool: link: `/usr/lib/libfoo.la' is not a valid libtool archive``
  # Modern shared-library linking does NOT need .la files — pkg-config
  # carries the necessary -L/-l flags + Requires: chain — so the
  # standard distro practice (Gentoo, Arch, NixOS) is to strip them
  # from staged installs. The cleanup runs after the install
  # action's outputs land, before any downstream consumer pulls in
  # the multi-output install tree, so libcanberra (and any future
  # autotools recipe that consumes a sibling autotools recipe's
  # libraries) never sees the broken .la references.
  var laCleanupScript =
    "set -e; export REPRO_AUTOTOOLS_INSTALL_ROOT=\"" & installDestdir & "\"; "
  for command in postInstallCommands:
    laCleanupScript.add("( " & command & " ); ")
  laCleanupScript.add(
    "find \"" & installDestdir & "\" -name '*.la' -type f -delete 2>/dev/null; " &
    "true")
  let laCleanupArgv = @["sh", "-c", laCleanupScript]
  let laCleanupCall = inlineExecCall(laCleanupArgv)
  # A package may legitimately configure the same source tree for more than
  # one target platform. Keep each terminal cleanup edge scoped to its build
  # directory, matching the compile and install action identities above.
  let laCleanupId = "autotools-la-cleanup-" &
    sanitizedPackageName(pkgName) & "-" & sanitizedPackageName(buildDir)
  let laCleanupEdge = buildAction(
    id = laCleanupId,
    call = laCleanupCall,
    deps = @[installEdge.id],
    inputs = @[],
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "autotools_package.la_cleanup",
    toolIdentityRefs = @["sh"],
    # M9.R.79.3 — la-cleanup prunes ``*.la`` under installDestdir; no
    # source-tree reads.  Same declared write scope as install (dep-
    # chain relaxation exempts it from R7).
    declaredOutputs = @[installDestdir])
  # M9.R.14e.5 — fold the recipe's declared ``nativeBuildDeps`` +
  # ``buildDeps`` into each action's ``toolIdentityRefs`` so the M9.R.14e.1
  # from-source search-path channels reach the action env at fork time.
  # Mirrors the same pattern in ``meson_package.nim``. The local helper
  # is duplicated rather than imported because the two constructor
  # modules have no shared parent module beyond the typed-tool surface.
  proc stripConstraint(value: string): string =
    for i, ch in value:
      if ch == ' ' or ch == '>' or ch == '<' or ch == '=' or
          ch == '~' or ch == '^':
        return value[0 ..< i]
    return value
  var nativeRefs: seq[string] = @[]
  for raw in registeredNativeBuildDeps(pkgName):
    nativeRefs.add(stripConstraint(raw))
  var buildRefs: seq[string] = @[]
  for raw in registeredBuildDeps(pkgName):
    buildRefs.add(stripConstraint(raw))
  let depRefs = nativeRefs & buildRefs
  appendRegisteredActionToolIdentityRefs(configureEdge.id, depRefs)
  appendRegisteredActionToolIdentityRefs(buildEdge.id, depRefs)
  appendRegisteredActionToolIdentityRefs(installEdge.id, depRefs)
  appendRegisteredActionToolIdentityRefs(laCleanupEdge.id, depRefs)
  classifyRegisteredActionToolIdentityRefs(configureEdge.id, buildRefs)
  classifyRegisteredActionToolIdentityRefs(buildEdge.id, buildRefs)
  classifyRegisteredActionToolIdentityRefs(installEdge.id, buildRefs)
  classifyRegisteredActionToolIdentityRefs(laCleanupEdge.id, buildRefs)
  AutotoolsPackageResult(
    buildEdge: configureEdge,
    compileEdge: buildEdge,
    # ``installEdge`` is the terminal install-stage node (the .la
    # cleanup) so downstream stage-copy/mirror deps chain through it.
    # ``installMakeEdge`` exposes the raw ``make install`` action that
    # carries the parallel-make MAKEFLAGS hint + DESTDIR var.
    installEdge: laCleanupEdge,
    installMakeEdge: installEdge,
    destdir: destdir,
    buildDir: buildDir,
    postInstallDependencyPolicy: postInstallDependencyPolicy,
    components: standardComponents())
