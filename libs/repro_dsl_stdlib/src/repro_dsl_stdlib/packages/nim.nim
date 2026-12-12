## GM4b: every archive realization of ``nim`` is a ``tarball`` statement
## in the ``provisioning:`` block below. The M68 ``nimCatalog``
## (``VersionedProvisioning``) copy that once sat beside it named the same
## four archives; it was merged into those statements (adding ``version``
## and the extra executables) and removed, so a home profile and a
## recipe's ``uses:`` select from one set of records.
##
## **Known M69 realize-time gap.** The Scoop manifest carries a
## ``post_install`` PowerShell hook that copies ``dist/nimble/src/nimblepkg``
## into ``bin/`` so ``nimble`` can locate its package definitions at
## runtime. The harvester silently drops the hook (per the module's
## "post_install is deliberately discarded" rule), so the realized
## prefix will ship ``bin/nimble.exe`` but ``nimble``
## invocations may fail to find ``nimblepkg``. The manifest also
## carries an ``installer.script`` (``Add-Path -Path "$env:USERPROFILE\.nimble\bin"``)
## — a USERPROFILE PATH tweak, not a true installer, so M68's
## refined harvester correctly keeps the plain ``extract`` install method.
##
## M9.5: the Linux realization was added by hand (the Nim upstream publishes prebuilts on
## ``nim-lang.org/download/``, NOT on GitHub Releases — so the M7
## gh-releases harvester doesn't apply). URL pattern:
## ``nim-<ver>-linux_x64.tar.xz``; sha256 lifted from upstream's
## ``.sha256`` sidecar (``tar.xz``; Windows is ``zip``, and the
## executables there carry the .exe suffix). Upstream Nim's
## Linux build targets glibc 2.17+ (the prebuilt is statically linked
## against the c runtime where feasible).

import std/[options, os, sequtils, sets, strutils, tables]
import repro_project_dsl
import repro_dsl_stdlib/nixpkgs_pin
import repro_dsl_stdlib/packages_schema
export packages_schema

# M8: the OpenSSL library channel, declared by the openssl package rather than
# probed by each consumer. Imported as the LAYOUT module, not as
# ``packages/openssl`` — importing the package module would run its
# ``package openssl:`` registration as a side effect of importing ``nim``,
# putting a tarball realization into every recipe's registry that did not ask for
# one.
import repro_dsl_stdlib/openssl_layout

# Hand-authored builds use the same pending identity as source conventions.
import repro_project_dsl/source_cache_identity
import repro_dsl_stdlib/active_context
import repro_dsl_stdlib/operations/zig_c
import repro_dsl_stdlib/operations/buildtype
from repro_core/scratch_env import ScratchLocationEnvNames
from repro_core/nimble_path_env import NimblePathDirsEnvVar,
  decodeNimblePathDirs, NimDevelopSiblingsEnvVar, decodeNimDevelopSiblings,
  decodeNimDevelopSiblingNotes, NimDevelopLockedEnvVar
import repro_nimble_reader

var reproNimPathsEnabled {.threadvar.}: bool
var reproConfigNimsFile {.threadvar.}: string

# ---------------------------------------------------------------------------
# Pre-existing M21 DSL declaration (CLI surface + Nix provisioning).
# ---------------------------------------------------------------------------

package nim:
  provisioning:
    # Recipe compilation requires Nim 2.2.10 (operator decision of
    # 2026-11-24), and the canonical snapshot (addf7cf...) carries Nim 2.2.4,
    # whose generated C file names grow with the recipe's depth until the
    # compile dies with `cannot open`. The release is therefore built by the
    # stdlib expression `nix/nim-2.2.10`, which gives the CANONICAL snapshot's
    # own Nim recipe the 2.2.10 archive. Not `nixpkgs#nim` from a snapshot
    # that carries 2.2.10 (the engine bootstrap's eec3e392...): nixpkgs' Nim
    # wrapper defaults `CC` to its own snapshot's compiler, so that arm built
    # every C unit with gcc 15 over glibc 2.42 while the rest of the catalog,
    # `gcc` and `coreutils` among it, is glibc 2.40, and a library it built
    # could not be preloaded into the action's own tools (`version
    # `GLIBC_ABI_DT_X86_64_PLT' not found`). See the header of
    # `nix/nim-2.2.10/package.nix`;
    # `t_catalog_nim_nix_arm_is_the_recipe_compiler_release` holds the
    # release and the pin.
    nixPackage "reprobuild-stdlib-nim-2.2.10",
      executablePath = "bin/nim",
      expressionFile = "nix/nim-2.2.10/default.nix",
      version = "2.2.10",
      lockIdentity = "nix-expression:nim@2.2.10:sha256-eVe37QBCBrzxC8xPO0dEFTh45i8kMVUqmo6dP0Do1dU="
    # Windows / non-Nix Linux provisioning via Scoop's ScoopInstaller/Main
    # bucket. The bucket version is the source of truth — `preferredVersion`
    # is used here (vs. `version`) so any later 2.2.x publication satisfies
    # the codetracer constraint without forcing a downgrade. The bin path
    # matches the Scoop manifest's first `bin` entry.
    # `requiresExecutionProfileChecksum = false` keeps the engine from
    # demanding a recorded execution-profile when the operator hasn't yet
    # captured one for the host architecture.
    scoopApp(bucket = "main", app = "nim",
      preferredVersion = ">=1.6,<3.0", executablePath = "bin/nim.exe",
      requiresExecutionProfileChecksum = false)
    # Direct-download realizations, selected by --tool-provisioning=tarball
    # and by a home profile's `package "nim"` alike (GM4b). One
    # tarball(...) entry per (cpu, os) the package supports. The selector
    # takes the most specific entry matching the target; entries with
    # cpu/os = "any" (or omitted) match every target and act as a
    # catch-all. The Windows maintenance prefix is a qualified full source
    # build; other platform archives retain their upstream supplier pins.
    # It carries `--compilerArgsFile`, which the compile runner needs for an
    # argv over Windows' 32,767-unit command line (codetracer-pm
    # spec/Nim-Compiler-Argument-Files.md; qualification run 41815608798).
    tarball url = "https://github.com/metacraft-labs/nim/releases/download/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633-windows-x64.zip",
      sha256 = "e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3",
      archiveType = "zip",
      stripComponents = 1,
      executablePath = "bin/nim.exe",
      packageId = "nim@2.2.10",
      cpu = "x86_64",
      os = "windows",
      lockIdentity = "tarball:nim@2.2.10:sha256:e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3",
      version = "2.2.10",
      extraExecutable = "bin\\atlas.exe",
      extraExecutable = "bin\\nimble.exe",
      extraExecutable = "bin\\nimgrab.exe",
      extraExecutable = "bin\\nimgrep.exe",
      extraExecutable = "bin\\nimpretty.exe",
      extraExecutable = "bin\\nimsuggest.exe",
      extraExecutable = "bin\\vccexe.exe",
      extraExecutable = "bin\\testament.exe"
    # The same maintenance source (8910b50d) built natively for Windows on
    # Arm by the metacraft-labs/nim factory with llvm-mingw, tag
    # `producer/nim-windows-arm64-prefixes/build-1` (run 45596049314), which
    # qualified `--compilerArgsFile` on it too. The engine's bootstrap Nim
    # on that cpu (`repro_tool_profiles.BootstrapNimTarballWindowsArm64Url`).
    tarball url = "https://github.com/metacraft-labs/nim/releases/download/producer/nim-windows-arm64-prefixes/build-1/nim-2.2.10-vccexe-8910b50d-8910b50d2d21-windows-arm64.zip",
      sha256 = "fc43b26b2bffff4a154f9c974deb509367789a459d18e42bb489e075127acb5e",
      archiveType = "zip",
      stripComponents = 1,
      executablePath = "bin/nim.exe",
      packageId = "nim@2.2.10",
      cpu = "aarch64",
      os = "windows",
      lockIdentity = "tarball:nim@2.2.10:windows-aarch64:sha256:fc43b26b2bffff4a154f9c974deb509367789a459d18e42bb489e075127acb5e",
      version = "2.2.10",
      extraExecutable = "bin\\atlas.exe",
      extraExecutable = "bin\\nimble.exe",
      extraExecutable = "bin\\nimgrab.exe",
      extraExecutable = "bin\\nimgrep.exe",
      extraExecutable = "bin\\nimpretty.exe",
      extraExecutable = "bin\\nimsuggest.exe",
      extraExecutable = "bin\\vccexe.exe",
      extraExecutable = "bin\\testament.exe"
    tarball url = "https://nim-lang.org/download/nim-2.2.10-linux_x64.tar.xz",
      sha256 = "0a3a38752e97e9d44aa479b3a7b37336dfe0176daf22ee5b5218ad0991ecd211",
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = "bin/nim",
      packageId = "nim@2.2.10",
      cpu = "x86_64",
      os = "linux",
      lockIdentity = "tarball:nim@2.2.10:linux:sha256:0a3a38752e97e9d44aa479b3a7b37336dfe0176daf22ee5b5218ad0991ecd211",
      version = "2.2.10",
      extraExecutable = "bin/atlas",
      extraExecutable = "bin/nimble",
      # No ``bin/nimgrab``: upstream's linux_x64 bundle does not carry it.
      # ``nimgrab`` is built by ``koch tools`` from ``tools/nimgrab.nim``,
      # which is the only thing in the archive under that name, so the
      # declaration bound an exported executable the realization cannot
      # produce. The macOS bundles likewise omit it; Windows declarations
      # remain unchanged. Native platform conformance is a separate check.
      extraExecutable = "bin/nimgrep",
      extraExecutable = "bin/nimpretty",
      extraExecutable = "bin/nimsuggest",
      extraExecutable = "bin/testament"
    tarball url = "https://github.com/nim-lang/nightlies/releases/download/2026-04-24-version-2-2-bfeb3146d1638b39f69007a4ae5a23e23ae4e5ef/nim-2.2.10-macosx_arm64.tar.xz",
      sha256 = "9a3b012d0680d11d6163dd2f145470b090c1045f5e634f42daf119bea1cb2b5e",
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = "bin/nim",
      packageId = "nim@2.2.10",
      cpu = "aarch64",
      os = "macos",
      lockIdentity = "tarball:nim@2.2.10:macos-aarch64:sha256:9a3b012d0680d11d6163dd2f145470b090c1045f5e634f42daf119bea1cb2b5e",
      version = "2.2.10",
      extraExecutable = "bin/atlas",
      extraExecutable = "bin/nimble",
      extraExecutable = "bin/nimgrep",
      extraExecutable = "bin/nimpretty",
      extraExecutable = "bin/nimsuggest",
      extraExecutable = "bin/testament"
    tarball url = "https://github.com/nim-lang/nightlies/releases/download/2026-04-24-version-2-2-bfeb3146d1638b39f69007a4ae5a23e23ae4e5ef/nim-2.2.10-macosx_x64.tar.xz",
      sha256 = "35df59b9bbe9f5dfcdf40a82b41037e6ac499e2ec0be6688cd3dd0e55c8bc851",
      archiveType = "tar.xz",
      stripComponents = 1,
      executablePath = "bin/nim",
      packageId = "nim@2.2.10",
      cpu = "x86_64",
      os = "macos",
      lockIdentity = "tarball:nim@2.2.10:macos-x86_64:sha256:35df59b9bbe9f5dfcdf40a82b41037e6ac499e2ec0be6688cd3dd0e55c8bc851",
      version = "2.2.10",
      extraExecutable = "bin/atlas",
      extraExecutable = "bin/nimble",
      extraExecutable = "bin/nimgrep",
      extraExecutable = "bin/nimpretty",
      extraExecutable = "bin/nimsuggest",
      extraExecutable = "bin/testament"

  executable nim:
    cli:
      # ``nim c`` does not emit machine code. It emits C and then runs the
      # backend C compiler by BARE NAME through ``/bin/sh -c``: ``clang`` by
      # default on macOS, ``gcc`` everywhere else. That compiler is this
      # tool's sub-tool, so EVERY edge the wrapper records -- the
      # ``output =`` form a recipe can call directly as well as the
      # ``binary =`` shorthand below -- gets its directory on PATH when the
      # recipe declares it in ``uses:``. A name the recipe does not declare
      # is inert.
      #
      # Only the platform's default is declared. Sub-tools come BEFORE an
      # edge's own references on its PATH, so declaring the other compiler
      # would let it shadow the one the edge names: on macOS a declared
      # ``gcc`` is Apple's ``/usr/bin`` shim, and its directory ahead of the
      # declared ``clang`` hands nim ``/usr/bin/clang``. A recipe that picks
      # another backend with ``cc`` names that compiler at its call site; the
      # ``binary =`` shorthand does so itself.
      when defined(macosx):
        subTools "clang"
      else:
        subTools "gcc"

      # DA-6 — THE CAPTURE-BREADTH DECLARATION, made HERE, on the tool, once.
      #
      # THE CLAIM: a `nim` action asks io-mon for every event category EXCEPT
      # `ecAmbientReads` — that is, everything but `mrTimeRead` and
      # `mrSysctlRead`.
      #
      # WHY IT IS TRUE. Nothing about nim's own irreproducibility is witnessed
      # by a clock or a sysctl read, and everything that is witnessed by
      # something else is still captured:
      #
      #   * nim emits NO DEPFILE, so monitoring is the only source of this
      #     edge's input set. `ecFileReads`, `ecPathProbes`, `ecProcessTree`
      #     (nim drives gcc and ld, and `seen.execImageByPid` is what
      #     attributes their records) and `ecLibraryLoads` are all kept, and
      #     they are the reason this declaration is a narrowing of ONE
      #     category rather than of the compile-cost bulk. The bulk is not
      #     droppable; it is the evidence.
      #   * `ecEnvReads` is kept because `cacheEnvInputs` folds every
      #     `mrEnvRead` into the action's STRONG FINGERPRINT. nim reads
      #     `NIM_*`, `XDG_CACHE_HOME`, `HOME` and `PATH`, none of which appear
      #     in the argv; dropping the category would key one action identically
      #     for every value of them.
      #   * `ecEntropy` is kept, and on this tool that is the load-bearing one:
      #     nim is ENTROPY-BLESSED (see the block directly below), and a
      #     blessing is applied by `applyEntropyBlessingPolicy` reading the
      #     `mrNonDeterministic` records. Narrowing this category would remove
      #     exactly the evidence the blessing is applied TO — the blessing
      #     would still be declared, `entropyObservability` would still say
      #     `entObserved` (the backend-profile record is META and is never
      #     gated) and the observations would be empty, which is verbatim the
      #     "observable, and nothing observed" false clean the policy exists to
      #     refuse. A declaration that narrowed it would silently un-bless nim
      #     by making the blessing unreachable rather than by revoking it.
      #   * `mrIpcConnect` / `mrExternalContent` are not gate-able at all
      #     (DA-5), so nothing here can affect completeness grading.
      #
      # WHAT IS LEFT is the ambient pair, and for NIM specifically they witness
      # nothing. nim's randomness is entropy (`getrandom`, blessed below) and
      # its temp names derive from the module path and the `--out:` /
      # `--nimcache:` arguments, all of which are in the argv and therefore in
      # the cache key. nim has no `__DATE__` analogue reachable without a
      # source-level `CompileDate`, and a recipe whose SOURCE embeds
      # `CompileDate` is irreproducible in a way no interest set catches, on
      # either side of this declaration.
      #
      # SCOPE AND COST. It changes what is ASKED FOR, not what is trusted: the
      # required side is derived from the same answer
      # (`monitorEvidenceRequirement` reads `monitorInterest`), so the two stay
      # consistent by construction and an older capture stamped with full
      # interest still covers this narrower requirement. It does not touch the
      # evidence-scope axis (`--evidence`, an operator choice), it does not
      # touch the entropy blessing, and it changes no cache KEY — the ambient
      # records never reached a key, because both kinds land on
      # `foldOneMonitorRecord`'s `else: discard` arm.
      #
      # WHAT IT IS WORTH. DA-5 priced the same narrowing live on a
      # `bash -c 'date; ls /usr'` capture at 135 -> 132 records (2.2%), both
      # arms `mcComplete` / 0 losses. On a `nim c` the absolute figure is what
      # motivates it: one measured full monitored `nim c` (nim driving gcc and
      # ld) produced 25 206 records, and 66 996 on a larger one.
      #
      # THIS DECLARATION DOES NOT REACH `nim.c`. The hand-written `nim.c` alias
      # below routes its policy through `compileDependencyPolicy`, which builds
      # a fresh value and drops whatever is written here — the same route the
      # entropy blessing had to bypass (see `tests/t_nim_entropy_blessing.nim`'s
      # header). So the declaration is repeated there, in code, and
      # `reprobuild/tests/integration/t_da6_tool_capture_breadth_declarations.nim`
      # asserts BOTH arms because one
      # assertion would leave the other open.
      dependencyPolicy automaticMonitor,
        captureBreadth = omitAmbientReads

      # Windows-Build-Correctness M6 — the entropy blessing, declared HERE,
      # on the tool, once. Every ``nim.c(...)`` and ``nim.js(...)`` edge in
      # every recipe inherits it with nothing on the edge, which is the
      # whole design: a recipe author writes ``nim.c(...)`` and gets the
      # right answer without knowing that entropy exists.
      #
      # The blessing is scoped to ENTROPY, not to determinism in general. It
      # says an ``mrNonDeterministic`` record from a nim process is not a
      # reason to withhold a cache entry. It does not touch the file,
      # library-load, ipc or external-content evidence that decides whether
      # the capture is complete, and it says nothing about clock reads
      # (``mrTimeRead``), which are a separate signal for exactly the reason
      # that blessing them would mean blessing every program alive.
      nonDeterminism entropyBlessed,
        justification = "The nim compiler's randomness is confined to " &
          "naming things it then throws away -- temporary files and " &
          "temporary directories under its nimcache -- and to hash-table " &
          "seeding inside its own process. Neither reaches an output: the " &
          "generated C, the object files and the linked binary are named " &
          "from the module path and the --out:/--nimcache: arguments, all " &
          "of which are in the action's argv and therefore in its cache " &
          "key. A temp name that differed between two runs would change no " &
          "byte of the product. Measured on this host against the M5 " &
          "shim, a full monitored `nim c` (nim driving gcc and ld, 25 206 " &
          "records, mcComplete, eventLoss=0) in fact emitted ZERO " &
          "mrNonDeterministic records at all, so the blessing is a " &
          "declaration about what nim's randomness is FOR rather than a " &
          "waiver being cashed in today -- which is the point: it must be " &
          "in place before a nim or CRT revision starts drawing entropy on " &
          "a path that does not affect the output."

      subcmd "c":
        # THE SCRATCH-LOCATION PASSTHROUGH, declared HERE, on the tool, once.
        # Every edge the typed ``nim.c`` wrapper records names the four
        # temp-directory variables (``ScratchLocationEnvNames``,
        # ``repro_core/scratch_env``: TMPDIR, TMP, TEMP, TEMPDIR) as
        # environment PASSTHROUGH (``BuildActionDef.envPassthrough``): keyed by
        # NAME, never by value. That covers the typed form a recipe calls
        # directly (``nim.c(source = ..., output = ..., <typed flags>)``, as
        # codetracer's ``ct`` / ``ct-test`` edges do), the ``binary =``
        # shorthand below, and through it ``nim_executable``, ``nim_library``
        # and ``isonim_ssg``. The provider compile
        # (``ProviderCompileEnvironmentPassthrough``) and the profile compile
        # (``ProfileCompileScratchEnvNames``) pass the same list through.
        #
        # WHY. ``nix develop`` exports a fresh ``/tmp/nix-shell.XXXXXX`` as all
        # four in every shell it starts. The compile reads them (GCC places its
        # intermediate files by ``TMPDIR``/``TMP``/``TEMP``), io-mon records
        # the reads, and an observed read is keyed on its VALUE
        # (``cacheEnvInputs``). So the first build in each new shell missed
        # every Nim compile edge -- "input changed: environment: TEMP" -- on an
        # unchanged tree (reprobuild-pm issue
        # ``2026-10-18-compile-edges-record-the-shells-temp-so-every-new-nix-
        # develop-shell-misses``). The values only place disposable files; the
        # generated C, the objects and the binary are named from the argv.
        #
        # THE COST OF THE RULE, the same one the profile compile accepts: a
        # compile whose OUTPUT embeds its temp directory would be served the
        # output of the shell that published the record. A product that bakes
        # a per-shell scratch path into itself is not reproducible in the
        # first place, and the alternative is a full recompile of every Nim
        # edge in every new shell. Every other variable these edges are
        # observed to read (``NIM_*``, ``HOME``, ``XDG_CACHE_HOME``, ...) stays
        # keyed by value.
        #
        # ``NIX_BUILD_TOP``, the fifth per-shell name ``nix develop`` exports,
        # is NOT here: varying it alone left a ``nim.c`` edge a cache hit
        # (measured at reprobuild ``55b26abd0``, 2026-11-17), so the compile
        # does not read it and naming it would only widen the rule.
        #
        # Declared on ``c`` only, not on ``js``: ``nim js`` runs no C backend,
        # and a ``nim.js`` edge whose four variables moved to another
        # directory was a cache hit without the declaration (measured at
        # reprobuild ``d957b394f``, 2026-11-18: cold build in one scratch dir,
        # warm build in another ``cache=cdHit``, then an edited source
        # ``cache=cdMiss``), so it does not read them. ``cpp`` / ``objc`` are
        # not modelled by this tool.
        envPassthrough ScratchLocationEnvNames
        flag defines is seq[string],
          alias = "-d:",
          format = concat,
          repeated = true
        flag mm is string,
          alias = "--mm:",
          format = concat
        # Windows-Cacheable-Builds-Session-Residuals S1: ``--cpu:`` makes a
        # cross-bitness compile expressible in the DSL. The Windows monitor
        # stack needs a 32-bit shim (``librepro_monitor_shim32.dll``) and a
        # 32-bit WOW64 probe beside the 64-bit shim; without a typed ``cpu``
        # flag those two artefacts could only be produced by shelling out to
        # ``io-mon/scripts/build_shim.sh``, which is neither cacheable nor
        # described by the graph. The flag is generic - every other
        # cross-compile target (``--cpu:arm64``, ``--cpu:amd64``) goes through
        # the same declaration.
        flag cpu is string,
          alias = "--cpu:",
          format = concat
        flag cc is string,
          alias = "--cc:",
          format = concat
        flag gccExe is string,
          alias = "--gcc.exe:",
          format = concat
        # ``--gcc.exe:`` selects the COMPILER driver only; nim keeps invoking
        # whatever ``gcc.linkerexe`` names (default: a bare ``gcc`` resolved
        # off PATH) for the link step. A cross-bitness build that sets only
        # ``gccExe`` therefore compiles 32-bit objects and then hands them to
        # the host's 64-bit linker. Both have to be named.
        flag gccLinkerExe is string,
          alias = "--gcc.linkerexe:",
          format = concat
        # A cross target (`constructors/nim_executable`, `nim_library` under
        # a zig `CrossTarget`): the OS beside `cpu`, and clang pointed at the
        # zig `cc` wrapper for both compile and link
        # (https://nim-lang.org/docs/nimc.html#crossminuscompilation).
        flag os is string,
          alias = "--os:",
          format = concat
        flag clangExe is string,
          alias = "--clang.exe:",
          format = concat
        flag clangLinkerExe is string,
          alias = "--clang.linkerexe:",
          format = concat
        boolFlag threadsOn is bool, alias = "--threads:on"
        flag parallelBuild is int,
          alias = "--parallelBuild:",
          format = concat
        # Test-Fixtures-In-Build-Graph M2: ``--app:lib`` produces a shared
        # library (``.so`` / ``.dylib`` / ``.dll``) rather than an
        # executable. The monitor shim (``repro_monitor_shim``) is built
        # this way; expressing it as a typed flag lets the shim become a
        # graph edge (the ``test-fixtures`` collection in ``repro.nim``)
        # instead of a per-test runtime ``nim c --app:lib`` shell-out.
        boolFlag appLib is bool, alias = "--app:lib"
        # ``--app:staticlib`` produces a static archive instead:
        # ``nim_library`` for a library whose ``api:`` block declares
        # ``linkKind static`` (From-Source-Build-Recipes.md, the ``api:``
        # block's ``linkKind`` field).
        boolFlag appStaticLib is bool, alias = "--app:staticlib"
        # The user's configuration ($XDG_CONFIG_HOME/nim) is no source of
        # the tree: an edge that must not depend on it skips it.
        boolFlag skipUserCfg is bool, alias = "--skipUserCfg"
        # Nim's installed nim.cfg puts the host's nimble directories
        # (``$home/.nimble/pkgs2``, ``/opt/nimble/pkgs2``) on the search
        # path, and ``--skipUserCfg`` does not drop them. Every edge of this
        # tool passes it (Nimble-Package-Catalog NPC-AREQ22): a package
        # reaches a compile only as a ``--path:``.
        boolFlag noNimblePath is bool, alias = "--noNimblePath"
        boolFlag hintsOff is bool, alias = "--hints:off"
        boolFlag warningsOff is bool, alias = "--warnings:off"
        flag disabledHints is seq[string],
          alias = "--hint[",
          format = concat,
          repeated = true
        flag disabledWarnings is seq[string],
          alias = "--warning[",
          format = concat,
          repeated = true
        boolFlag debugInfo is bool, alias = "--debugInfo"
        # ``debugInfo = full`` (``operations/buildtype``): Nim's switch for
        # native debug information. It puts the C compiler's ``debug``
        # options on every compile (``-g`` for clang, ``-g3 -Og`` for gcc,
        # ``/Zi /FS /Od`` for vcc, from Nim's ``config/nim.cfg``) and line
        # directives into the generated C, so the DWARF maps to the Nim
        # sources (https://nim-lang.org/docs/nimc.html#debugging-with-native-debuggers).
        # Nim places the ``-O`` of ``-d:release`` after them, so an
        # optimized build keeps its level.
        boolFlag debuggerNative is bool, alias = "--debugger:native"
        boolFlag lineDirOn is bool, alias = "--lineDir:on"
        boolFlag stacktraceOn is bool, alias = "--stacktrace:on"
        boolFlag linetraceOn is bool, alias = "--linetrace:on"
        boolFlag hintsOn is bool, alias = "--hints:on"
        boolFlag warningsOn is bool, alias = "--warnings:on"
        boolFlag boundChecksOn is bool, alias = "--boundChecks:on"
        flag dynlibOverrides is seq[string],
          alias = "--dynlibOverride:",
          format = concat,
          repeated = true
        # Windows: project files (e.g. codetracer/reprobuild.nim) need to pass
        # -I/-L/-Wno-* flags to the C backend so the bundled libzip C sources
        # compile under MinGW UCRT (getpid implicit decl + missing system zlib).
        flag passC is seq[string],
          alias = "--passC:",
          format = concat,
          repeated = true
        flag passL is seq[string],
          alias = "--passL:",
          format = concat,
          repeated = true
        flag nimcache is string,
          alias = "--nimcache:",
          format = concat
        flag output is string,
          alias = "--out:",
          format = concat,
          role = output,
          required = true
        flag paths is seq[string],
          alias = "--path:",
          format = concat,
          repeated = true
        pos source is string,
          role = input,
          position = 0

        # Named-Targets M0: the primary output flag for ``nim c`` is
        # ``--out:`` (the existing typed-tool wrapper exposes it as
        # ``output``). M1 consumes this to derive an implicit target
        # name per build edge.
        outputs output

      subcmd "js":
        flag defines is seq[string],
          alias = "-d:",
          format = concat,
          repeated = true
        flag mm is string,
          alias = "--mm:",
          format = concat
        boolFlag hintsOff is bool, alias = "--hints:off"
        boolFlag warningsOff is bool, alias = "--warnings:off"
        flag disabledHints is seq[string],
          alias = "--hint[",
          format = concat,
          repeated = true
        flag disabledWarnings is seq[string],
          alias = "--warning[",
          format = concat,
          repeated = true
        boolFlag debugInfo is bool, alias = "--debugInfo"
        boolFlag lineDirOn is bool, alias = "--lineDir:on"
        boolFlag stacktraceOn is bool, alias = "--stacktrace:on"
        boolFlag linetraceOn is bool, alias = "--linetrace:on"
        boolFlag debugInfoOn is bool, alias = "--debugInfo:on"
        boolFlag sourcemapOn is bool, alias = "--sourcemap:on"
        boolFlag hotCodeReloadingOn is bool, alias = "--hotCodeReloading:on"
        flag output is string,
          alias = "--out:",
          format = concat,
          role = output,
          required = true
        flag paths is seq[string],
          alias = "--path:",
          format = concat,
          repeated = true
        pos source is string,
          role = input,
          position = 0

        # Named-Targets M0: same convention as ``subcmd "c"`` — the
        # ``--out:`` flag value supplies the implicit target name.
        outputs output

# ---------------------------------------------------------------------------
# Spec-Implementation M1 — fixture-friendly ``binary`` alias.
#
# Spec-example fixtures at ``reprobuild/tests/fixtures/spec-examples/``
# use ``nim.c(source = ..., binary = "build/bin/foo", ...)`` instead of
# the typed-tool's verbatim ``output`` flag. The shorthand below maps
# ``binary`` onto the wrapper's ``output`` flag so the fixtures
# compile without rewriting their DSL surface. Long-form
# ``nim.c(..., output = ...)`` continues to work; only the alias is
# additive. The cross-cutting ``Toolchain`` interface in M3 will
# subsume this alias.
# ---------------------------------------------------------------------------

type
  NimDebugInfoArgs* = object
    ## What a ``nim c`` edge adds for the build's ``debugInfo`` choice
    ## (``nimDebugInfoArgs``).
    passC*: seq[string]       ## ahead of the caller's ``passC``
    passL*: seq[string]       ## ahead of the caller's ``passL``
    debuggerNative*: bool     ## ``--debugger:native``

const NimGccFamilyCompilers* = ["", "gcc", "clang", "llvm_gcc"]
  ## The ``--cc:`` values whose compile takes ``-g0`` and whose link takes
  ## ``-Wl,-S``: gcc, clang and the drivers that are one of them. ``""`` is
  ## Nim's default compiler, which is gcc (MinGW gcc on Windows) or clang on
  ## macOS; a zig target's ``nim.c`` is ``clang`` pointed at ``zig cc``.

proc nimDebugInfoArgs*(di: DebugInfo; cc: string): NimDebugInfoArgs =
  ## The flags that carry ``di`` into a ``nim c`` compile whose C compiler
  ## is ``cc`` (its ``--cc:``; ``""`` for Nim's default). Chosen by the
  ## compiler family, never by the target: a native and a zig-target
  ## compile of one edge get the same choice.
  ##
  ## * ``diNone``, gcc family: ``-g0`` on every C compile, so Nim's generated
  ##   C gets no debug information whatever a project configuration added
  ##   before it, and ``-Wl,-S`` on the link, so objects this build did not
  ##   compile add none either -- under a zig target, the start-up objects
  ##   and libc components zig compiles with DWARF of their own
  ##   (``buildtype.NoDebugInfoLinkFlag`` has the measurement).
  ## * ``diNone``, any other compiler (``vcc``, ``clang_cl``, ``tcc``,
  ##   ``env``, ...): nothing. Neither flag is in their dialect, and none of
  ##   them writes debug information unless asked (``/Zi`` / ``/DEBUG`` for
  ##   MSVC, ``-g`` for tcc), which ``nim c`` does only under
  ##   ``--debugger:native``.
  ## * ``diFull``, every compiler: ``--debugger:native``, Nim's own switch,
  ##   which picks the compiler's debug options itself. Nothing strips the
  ##   result.
  case di
  of diNone:
    if cc in NimGccFamilyCompilers:
      result.passC = @[NoDebugInfoCompileFlag]
      result.passL = @[NoDebugInfoLinkFlag]
  of diFull:
    result.debuggerNative = true

proc defaultNimcacheDir(binary: string): string =
  let outputName = splitFile(binary).name
  if outputName.len > 0:
    result = "build" / "nimcache" / outputName
  else:
    result = "build" / "nimcache" / "nim-output"

proc usesSslDefine(defines: openArray[string]): bool =
  for define in defines:
    if define == "ssl" or define == "-d:ssl" or define == "--define:ssl":
      return true

proc opensslPassLForSsl(defines: openArray[string]): seq[string] =
  ## The linker arguments a ``-d:ssl`` edge needs: the two libraries, AND the
  ## search path that makes them resolvable.
  ##
  ## Emitting only ``-lssl -lcrypto`` was the M8 defect. On Linux and macOS the
  ## ``nixPackage`` arm behind ``uses: "openssl"`` supplies the path; on
  ## Windows the package declared no arm at all, so every ssl edge linked with
  ## two names and nowhere to look, and the gap was patched in reprobuild's own
  ## recipe (``windowsOpensslPassL``) with a hard-coded MSYS2 directory.
  ##
  ## ``windowsOpensslLinkSearchDir`` replaces that literal with a derivation:
  ## the prefix of the ``openssl.exe`` the engine's own path-mode resolver
  ## picks, inverted through the package's declared ``binDir``/``linkLibDir``
  ## layout, and accepted only if that directory really holds import libraries
  ## for both stems. A host that provides no OpenSSL development libraries
  ## contributes no ``-L`` and fails with the same "cannot find -lssl" as
  ## before — never a path that resolves nothing.
  ##
  ## The flags go on the ARGV rather than into ``LIBRARY_PATH``/``CPATH``. gcc
  ## honours those, but the engine composes each action's environment
  ## deliberately instead of inheriting the launching shell's, which is the
  ## whole point of "not ambient NIX_LDFLAGS"; an env-based fix would
  ## re-introduce the dependency the declaration exists to remove and leave the
  ## action's inputs under-described.
  if usesSslDefine(defines):
    let searchDir = windowsOpensslLinkSearchDir()
    if searchDir.len > 0:
      result.add("-L" & searchDir)
    result.add("-lssl")
    result.add("-lcrypto")

proc compileDependencyPolicy(cacheDir: string;
                             cacheable: bool;
                             policy: BuildActionDependencyPolicy):
    BuildActionDependencyPolicy =
  if policy.kind != bdpDefault:
    return policy
  if cacheable:
    # S7 — name the nimcache as machine-local derived state.
    #
    # ``nim c`` writes its whole incremental cache (the generated ``.c``,
    # the ``.o``, the per-entry ``.json`` manifest) into ``cacheDir``, and
    # the monitor records every one of those as a write. Without this
    # declaration the engine's restore gate (see
    # ``undeclaredSurvivingWrites``) sees a compile that produced files its
    # declared outputs do not account for, concludes that restoring just
    # the binary would serve an incomplete tree, and withholds the output
    # payloads — which makes ``repro build --restore-cached-outputs`` inert
    # for the one edge kind it matters most for.
    #
    # ONE measurement, quoted the same way everywhere it appears (this
    # comment, ``undeclaredSurvivingWrites``, the DSL test's docstring and
    # the milestone), because the count is program-dependent and three
    # different numbers in four places is how a reader concludes none of
    # them was measured. Program: a one-file ``src/hello.nim`` whose whole
    # body is ``echo "hello from s7"``, built through the real CLI with
    # ``--tool-provisioning=path --daemon=off --no-runquota`` and a per-run
    # ``--action-cache-root``. The monitor records 41 writes for that
    # compile. WITHOUT this declaration: *15 unaccounted paths, every one of
    # them nimcache* (the ``.c``, the ``.o``, and ``hello.json``), and
    # ``CAS_BLOBS = 0``. WITH it: 0 unaccounted, one blob, and the binary
    # deleted from ``build/bin`` is restored by the next build and runs.
    #
    # The declaration is true, not a convenience. The nimcache is nim's
    # private cache: every byte in it was produced by a previous run of
    # THIS action from inputs that are themselves in the key, a rebuild
    # regenerates it, and nothing else in the graph reads it. Each edge
    # gets its own directory (``defaultNimcacheDir``, and every ``cpu``-
    # varying edge is given one explicitly), so one edge's declaration
    # cannot exempt another's product.
    #
    # It does not change any action-cache KEY today: ``ignoredInputRoots``
    # compares its entries raw, and this one is relative, so the input
    # filter never matches it. If that is ever aligned with the write
    # side's materialization, nim edges' keys change once — which is a
    # cache invalidation, not a correctness change, and is the same
    # principle S5 established for an action's own declared output.
    #
    # DA-6 — `captureBreadth` is repeated HERE because this proc is the route a
    # `nim.c` edge's policy actually takes, and the `dependencyPolicy` written
    # in the `cli:` block above does not survive it: the early return two lines
    # up hands back a caller-supplied policy untouched, and this line builds a
    # FRESH value for the default case, so nothing the `cli:` block says
    # reaches a `nim.c` edge. That is the same route the entropy blessing had to
    # bypass (`tests/t_nim_entropy_blessing.nim`'s header records it), and it is
    # why the declaration is stated twice rather than once. The ARGUMENT lives
    # at the `cli:` block; in one line, nothing about nim's own
    # irreproducibility is witnessed by `mrTimeRead` / `mrSysctlRead`, and every
    # category that IS read by a consumer — file reads, probes, process tree,
    # library loads, env reads keyed by `cacheEnvInputs`, and the entropy
    # `applyEntropyBlessingPolicy` needs in order to apply nim's blessing at
    # all — is kept.
    return defaultDependencyPolicy(@[cacheDir],
      captureBreadth = mcbOmitAmbientReads)
  # The non-cacheable arm is a DEPFILE policy, so it is outside
  # `MonitorPolicyKinds` and not monitored at all; the declaration rides along
  # anyway so that an edge switched between the two arms does not silently
  # change what it would ask for if it were.
  makeDepfilePolicy(cacheDir / "nim-compile.d",
    captureBreadth = mcbOmitAmbientReads)

# ---------------------------------------------------------------------------
# L3 PUBLISH-SCOPE — public-interface publishing for hand-authored
# ``build:`` blocks.
#
# The from-source + Nim/Crystal AUTO conventions tag their final
# materialising action with ``publishToBinaryCache = true`` and a
# ``cacheEntryIdentity`` so the engine's binary-cache publisher hook
# fires. Hand-authored recipes drive their build through the ``nim.c``
# alias (below) inside an artifact-scoped ``build:`` block:
#
#   package ct:
#     executable ct:
#       build:
#         nim.c(source = "src/ct.nim", binary = "ct")
#
# The ``build:`` macro pushes an active-context frame carrying the
# owning ``(package, artifact)`` while the body runs. When the ``nim.c``
# output IS the artifact — i.e. the artifact is a declared
# ``executable``/``library`` (the package's PUBLIC INTERFACE) — the
# alias AUTO-TAGS the link action: the same ``publishToBinaryCache`` +
# ``cacheEntryIdentity`` the conventions stamp, with the identity
# composed off the shared ``publicInterfaceIdentity`` helper so the key
# matches a Nim-convention build of the same member byte-for-byte.
#
# A recipe can also opt in/out explicitly:
#   * ``publish = false`` — suppress the auto-tag even inside a declared
#     artifact (e.g. a scratch helper edge that happens to run there).
#   * ``publishAs = "<member>"`` — publish under a specific declared
#     member's identity (used for package-level ``build:`` blocks, or
#     when the binary basename differs from the member name).
# The default is AUTOMATIC: no recipe change is needed for the common
# case where the artifact name IS the public-interface member.

proc nimMemberIsPublicInterface(packageName, memberName: string): bool =
  ## True when ``memberName`` is a declared ``executable``/``library`` of
  ## ``packageName`` — i.e. part of the package's PUBLIC INTERFACE. The
  ## artifact registry is populated by the ``package`` macro's M3
  ## ``executable:``/``library:`` lowering; ``files:`` artifacts are NOT
  ## public interface and are excluded.
  if packageName.len == 0 or memberName.len == 0:
    return false
  for artifact in registeredArtifacts(packageName):
    if artifact.artifactName == memberName and
        artifact.kind in {dakExecutable, dakLibrary}:
      return true
  false

proc nimPublicInterfaceIdentity(packageName, memberName: string):
    CacheEntryIdentity =
  ## Compose the publish identity for one declared public-interface
  ## member. ``packageName`` here is the MEMBER name (the granularity the
  ## Nim convention uses — each member materialises a distinct reusable
  ## artefact into the store), the toolchain tag is ``"nim"``, and the
  ## version is the recipe's last ``versions:`` entry (empty when the
  ## recipe carries no ``versions:`` block).
  let versionStr = block:
    var v = ""
    let vs = registeredVersions(packageName)
    if vs.len > 0:
      v = vs[^1].version
    v
  sourceCacheEntryIdentity(
    projectRoot = activeProviderProjectRoot(),
    packageName = memberName,
    packageVersion = versionStr,
    conventionTag = "nim")

proc maybeTagPublicInterface(action: BuildActionDef;
                             publish: Option[bool]; publishAs: string) =
  ## Decide + apply the L3 publish tag for a ``nim.c`` edge, in place on
  ## the just-registered action. ``publish``/``publishAs`` are the
  ## explicit overrides; when unset the alias auto-associates the active
  ## artifact frame with a declared public-interface member.
  if publish.isSome and not publish.get():
    return   # explicit opt-out.
  if providerStartupBodyActive():
    # The provider's speculative startup pass runs every ``build:`` body
    # with no project root, and the publish identity is derived from that
    # root (``sourceCacheEntryIdentity`` refuses an empty one). Nothing
    # registered in the pass survives: ``buildPackageFragment`` resets the
    # action registry before the real invocation runs this body again with
    # a real root and tags the edge then. Asking the pass positively, not
    # inferring it from an empty root, keeps an empty root during a REAL
    # invocation a refused planning fault.
    return
  let explicit = publish.isSome and publish.get()
  let frame = currentBuildContextFrame()
  let pkg = frame.packageName
  # Which member does this edge materialise?  Explicit ``publishAs`` wins;
  # otherwise the active artifact frame (the ``executable``/``library``
  # the ``build:`` block is nested inside).
  let member = if publishAs.len > 0: publishAs else: frame.artifactName
  if pkg.len == 0 or member.len == 0:
    # No active package/artifact context (e.g. a bare ``nim.c`` outside
    # any artifact ``build:`` block, with no ``publishAs``). Nothing to
    # attribute the publish to — stay inert.
    return
  # AUTO path: only tag when the member is genuinely part of the
  # package's declared public interface. EXPLICIT ``publish = true`` (or
  # a caller-named ``publishAs``) trusts the recipe author and publishes
  # under that member's identity regardless.
  if not explicit and publishAs.len == 0 and
      not nimMemberIsPublicInterface(pkg, member):
    return
  setRegisteredActionPublish(action.id, true,
    some(nimPublicInterfaceIdentity(pkg, member)))

proc c*(pkg: NimPackage; source: string; binary: string;
        defines: seq[string] = @[];
        paths: seq[string] = @[];
        imports: seq[string] = @[];
        cpu = "";
        cc = "";
        gccExe = "";
        gccLinkerExe = "";
        mm = "";
        passC: seq[string] = @[];
        passL: seq[string] = @[];
        nimcache = "";
        appLib = false;
        skipUserCfg = false;
        noNimblePath = false;
        threadsOn = false;
        parallelBuild = 0;
        actionId = "";
        deps: openArray[string] = [];
        after: openArray[BuildActionDef] = [];
        extraInputs: openArray[string] = [];
        extraOutputs: openArray[string] = [];
        extraEnv: openArray[(string, string)] = [];
        depfile = "";
        cacheable = true;
        publish = none(bool);
        publishAs = "";
        dependencyPolicy = defaultDependencyPolicy();
        actionCachePolicy = defaultActionCachePolicy();
        commandStatsId = "";
        runInSourceDir = false): BuildActionDef
    {.discardable.} =
  ## ``runInSourceDir`` runs the compile with its working directory set to
  ## the directory of ``source`` instead of the recipe root. The recipe
  ## keeps spelling every path relative to the recipe root; the alias
  ## re-spells the ones nim and the engine resolve against the working
  ## directory (the source on the argv, ``--out:``, ``--nimcache:``,
  ## ``--path:``, extra outputs, the depfile) relative to that directory, so
  ## the command line names the same files. Declared inputs keep the
  ## recipe-root spelling, because the lowering materializes them against
  ## the recipe root.
  ##
  ## Why it exists: nim writes scratch files into its working directory --
  ## ``<project>_linkerArgs.txt`` on a long link line, deleted again after
  ## the link (``extccomp.nim``). In the recipe root that bumps the
  ## modification time of a directory other edges record as an input, and
  ## each of them then misses on the next build with "input metadata
  ## changed". In the source's own directory the scratch file lands where
  ## no other edge looks. It is also the general rule for compiles here:
  ## run them where the compiled module lives, so paths come out naturally
  ## relative.
  ##
  ## Test-Fixtures-In-Build-Graph M2: ``appLib`` / ``threadsOn`` were
  ## added to the convenience alias so the monitor-shim fixture edge in
  ## ``repro.nim`` can express ``nim c --app:lib --threads:on`` and
  ## backend ``--passC:`` / ``--passL:`` flags through the
  ## ``binary``-shorthand surface the rest of the build block uses.
  ##
  ## Windows-Cacheable-Builds-Session-Residuals S1: ``cpu`` / ``gccLinkerExe``
  ## make a cross-bitness compile expressible through this shorthand - the
  ## 32-bit monitor shim and WOW64 probe are ordinary graph edges rather than
  ## a shell-out to ``io-mon/scripts/build_shim.sh``. Give every ``cpu``-varying
  ## edge its OWN ``nimcache``: nim keys the cache directory by nothing but the
  ## path it is handed, so two bitnesses sharing one would link 32-bit objects
  ## into a 64-bit image.
  ##
  ## L3 PUBLISH-SCOPE: ``publish`` / ``publishAs`` control binary-cache
  ## publication of the resulting artifact (see the block comment above).
  ## By default (``publish`` unset) the alias auto-tags the edge when it
  ## runs inside a declared ``executable``/``library`` ``build:`` block,
  ## so a hand-authored recipe's public-interface binaries publish with
  ## no extra ceremony.
  discard imports
  # ReproOS-Add-On-Mode A15: a zig target is threaded here as
  # `nim_executable` threads it -- Nim's --cpu/--os, and clang pointed at
  # the `cross_zig` wrapper -- unless the caller chose the compiler or CPU
  # itself (a Windows bitness edge), in which case the caller answers for
  # the target and the fail-closed guard applies as before. So
  # `repro build --target=<zig triple> .#apps` builds reprobuild's own
  # images (Reprobuild-Standard-Library.md, `cross_zig`).
  let zigTarget = activeZigCrossTarget()
  let threadZig = zigTarget != nil and cpu.len == 0 and cc.len == 0 and
    gccExe.len == 0 and gccLinkerExe.len == 0
  var cross: ZigNimCross
  if threadZig:
    cross = zigNimCross(zigTarget, "nim.c")
  else:
    requireCrossTargetConsulted("nim.c")
  # Windows: nim appends `.exe` to an executable regardless of what `--out:`
  # says, so a recipe that writes `binary = "build/bin/foo"` produces
  # `build/bin/foo.exe`. The `output` flag is `role = output` and is what
  # `outputs output` declares, so leaving it unsuffixed declares a file that
  # never exists.
  #
  # The cost was not cosmetic. The engine could not find the declared output,
  # so it could not capture it into the CAS -- every record was published
  # without payloads -- and the outputs-present fast path could not fire
  # either. A cache lookup whose fingerprint matched then failed on "cache
  # record does not contain output payloads" and re-ran. Every nim executable
  # edge on Windows was permanently uncacheable for this reason alone.
  #
  # `--out:foo.exe` produces exactly `foo.exe`, so naming the real file keeps
  # the argv and the declared output in agreement. Library edges are left
  # alone: `--app:lib` yields `.dll`, and the recipes that use it already
  # spell the extension out.
  let effectiveBinary =
    when defined(windows):
      if appLib or binary.len == 0 or binary.endsWith(".exe") or
          binary.endsWith(".dll"):
        binary
      else:
        binary & ".exe"
    else:
      binary
  # A target build's output and nimcache are keyed by the target, so a
  # native and a target build of one edge coexist (CLI/build.md §"Cross
  # Targets: `--target`").
  let outBinary =
    if threadZig: targetKeyedPath(effectiveBinary) else: effectiveBinary
  let cacheDir =
    if threadZig:
      targetKeyedPath(if nimcache.len > 0: nimcache
                      else: defaultNimcacheDir(binary))
    elif nimcache.len > 0: nimcache
    else: defaultNimcacheDir(binary)
  # The build's debug-information choice (``currentNimDebugInfo``:
  # ``debugInfo`` if given, else an explicit ``buildType``, else Nim's own
  # default, ``none``), carried by flags so that debug information that is
  # not wanted is never generated. It does not depend on the target: a
  # native and a zig-target compile of this edge get the same choice, and
  # only the compiler family decides the spelling (``nimDebugInfoArgs``).
  # The flags come ahead of the caller's own. A caller that picks its own
  # compiler gets them for that compiler.
  let debugArgs = nimDebugInfoArgs(currentNimDebugInfo(),
    if threadZig: "clang" else: cc)
  let effectivePassC = debugArgs.passC & passC
  let effectivePassL = debugArgs.passL & passL & opensslPassLForSsl(defines)
  var inputs = @extraInputs
  if reproNimPathsEnabled and reproConfigNimsFile.len > 0:
    inputs.add(reproConfigNimsFile)

  # The directory the compile runs in, spelled relative to the recipe root
  # ("" = the recipe root itself), and the re-spelling of a
  # recipe-root-relative path relative to it.
  let runDir =
    if runInSourceDir: source.parentDir.replace('\\', '/')
    else: ""
  if runInSourceDir and (source.isAbsolute or runDir.len == 0 or
      runDir == "." or runDir.startsWith("..")):
    raise newException(ValueError,
      "nim.c(runInSourceDir = true) needs a `source` in a subdirectory of " &
      "the recipe root, spelled relative to it; got `" & source & "`")
  proc fromRunDir(path: string): string =
    if runDir.len == 0 or path.len == 0 or path.isAbsolute:
      path
    else:
      relativePath(path, runDir, '/')

  # Under a zig target the compile names the triple as a define, so the
  # project's own configuration can tell a build for another machine from a
  # native one: reprobuild's `config.nims` then compiles images that name
  # no build-host path (Distribution-And-Packaging §5.3, the builder-path
  # gate). A define, not a new flag, so the typed tool's interface is
  # unchanged.
  let effectiveDefines =
    if threadZig: defines & @["reproZigTarget=" & zigTarget.triple]
    else: defines
  result = c(pkg = pkg, source = fromRunDir(source),
    output = fromRunDir(outBinary),
    defines = effectiveDefines,
    cpu = (if threadZig: cross.cpu else: cpu),
    os = (if threadZig: cross.os else: ""),
    cc = (if threadZig: "clang" else: cc),
    clangExe = (if threadZig: cross.ccExe else: ""),
    clangLinkerExe = (if threadZig: cross.ccExe else: ""),
    gccExe = gccExe, gccLinkerExe = gccLinkerExe, mm = mm,
    debuggerNative = debugArgs.debuggerNative,
    paths = paths.mapIt(fromRunDir(it)), passC = effectivePassC,
    passL = effectivePassL, nimcache = fromRunDir(cacheDir),
    appLib = appLib, skipUserCfg = skipUserCfg,
    # Every Nim edge, whatever ``noNimblePath`` says (NPC-AREQ22, threat
    # model G17): the parameter stays for the callers that already pass it.
    noNimblePath = true,
    threadsOn = threadsOn,
    parallelBuild = parallelBuild,
    actionId = actionId,
    deps = deps,
    after = (if threadZig: @after & @[cross.wrappers] else: @after),
    extraInputs = inputs,
    extraOutputs = extraOutputs.mapIt(fromRunDir(it)), extraEnv = extraEnv,
    depfile = fromRunDir(depfile), cacheable = cacheable,
    dependencyPolicy = compileDependencyPolicy(
      fromRunDir(cacheDir), cacheable, dependencyPolicy),
    actionCachePolicy = actionCachePolicy,
    commandStatsId = commandStatsId)
  if runInSourceDir:
    # The engine resolves outputs, the depfile and the policy roots against
    # the action's cwd, which is why they are re-spelled above. Declared
    # inputs are materialized against the recipe root instead, so the source
    # -- which the typed tool derives as an input from its argv spelling --
    # goes back to the recipe-root spelling, in the same first position.
    var rootInputs = @[source]
    for item in inputs:
      if item notin rootInputs:
        rootInputs.add(item)
    setRegisteredActionInputs(result.id, rootInputs)
    setRegisteredActionCwd(result.id, acwdCustom, runDir)
    result.inputs = rootInputs
    result.cwdKind = acwdCustom
    result.cwdCustomPath = runDir
  if usesSslDefine(defines):
    # The OpenSSL profile supplies the platform-specific library directories;
    # the linker arguments above intentionally contain no host paths.
    appendRegisteredActionToolIdentityRefs(result.id, ["openssl"])
  # THE C BACKEND IS A SUB-TOOL, AND IT HAS TO SAY SO.
  #
  # ``nim c`` does not emit machine code. It emits C and then shells out
  # -- via ``/bin/sh -c`` -- to a BARE ``gcc`` (or whatever ``--cc:``
  # selects). That sub-tool was invisible to the graph: the edge named
  # only ``nim``, and the compiler was found because an action's runtime
  # ``PATH`` ended in the caller's ``$PATH``. Now that it does not, an
  # undeclared sub-tool simply is not on the ``PATH``, and this edge
  # fails with ``gcc: command not found``.
  #
  # For the platform's default compiler, the tool's ``subTools`` (the
  # ``cli:`` block above) already put its directory on every nim edge's
  # ``PATH`` and keep it resolvable for a fragment build such as
  # ``repro build .#apps``. Naming the compiler here as well makes this
  # alias's edge reference the one compiler it runs, whichever ``cc``
  # selected, and a reference is what gives the edge a hermetic ``PATH``: a
  # sub-tool vouches only for what the tool runs, a reference for what the
  # edge runs.
  #
  # This covers edges lowered by nim.c. The in-tree shared
  # ct_test_nim_unittest adapter records the native backend on its own
  # unittest compile edges too; consumers need not repeat this default
  # compiler attachment at each call site.
  #
  # An unmatched ref is inert: the resolver returns ``none`` for a name
  # no ``uses:`` entry declares, so a recipe that does not declare its C
  # compiler is left exactly as it was.
  #
  # The DEFAULT here must be the compiler ``nim c`` actually invokes on this
  # platform, because that is the name whose directory has to land on the
  # edge PATH. Nim's default C backend is ``gcc`` on Linux (and the mingw
  # ``gcc`` on Windows) but ``clang`` on macOS -- so a hardcoded ``gcc``
  # default declared the WRONG sub-tool on darwin: the graph injected gcc's
  # directory while ``nim c`` shelled out to ``clang``, and the edge died
  # with ``clang: command not found`` even though clang was installed. Match
  # nim's per-platform default so the declared ref names the compiler that
  # is really run. ``defined(macosx)`` reflects the host the engine is
  # compiled on, which for these native release builds is also the target.
  let backendCompiler =
    if cc.len > 0: cc
    elif defined(macosx): "clang"
    else: "gcc"
  if threadZig:
    # The backend is the `cross_zig` `cc` wrapper, a shell script that execs
    # `zig cc`: its two tools are what this edge's PATH must hold.
    appendRegisteredActionToolIdentityRefs(result.id, ["zig", "sh"])
  else:
    appendRegisteredActionToolIdentityRefs(result.id, [backendCompiler])
  # No passthrough to add here: the typed ``c`` called above already named
  # the temp-directory variables, by the tool's own ``envPassthrough``
  # declaration on ``subcmd "c"``.
  maybeTagPublicInterface(result, publish, publishAs)


# NOTE: named ``nimPackage`` (not ``package``) on purpose. A recipe that does
# ``import repro_dsl_stdlib/packages/nim as nim_pkg`` still brings this module's
# exported symbols into scope UNQUALIFIED (Nim's ``as`` only renames the
# qualified path, it does not hide unqualified access). A bare ``package`` proc
# here therefore shadow-collides with the core ``package`` MACRO from
# ``repro_project_dsl``: on ``package <name>:`` Nim eagerly typechecks this
# proc's ``NimPackage`` first argument against the bare identifier and fails
# with "undeclared identifier: '<name>'". Keeping a distinct name avoids the
# collision for every recipe that imports this module.
proc nimPackage*(pkg: NimPackage; name: string; srcDir = "src"): BuildTargetDef {.discardable.} =
  result = target(name, actions = @[])
  let absSrcDir = absolutePath(srcDir).replace('\\', '/')
  registerBuildTargetExtension(name, NimPackageExtension(
    name: name,
    srcDir: absSrcDir
  ))

proc resolveNimPackagePaths(): seq[string] =
  let activePkg = currentOwningPackage()
  var depNames = initHashSet[string]()
  if activePkg.len > 0:
    for edge in registeredWorkspaceDeps():
      if cmpIgnoreCase(edge.package, activePkg) == 0:
        depNames.incl(edge.dependency)
    for pkg in registeredPackages():
      if cmpIgnoreCase(pkg.packageName, activePkg) == 0:
        for u in pkg.toolUses:
          depNames.incl(u.packageSelector)
        for u in pkg.nativeBuildDeps:
          depNames.incl(u.packageSelector)
        for u in pkg.runtimeDeps:
          depNames.incl(u.packageSelector)
  
  var seenPaths = initHashSet[string]()
  for target in registeredBuildTargets():
    let ext = retrieveExtension[NimPackageExtension](target)
    if ext.isSome:
      let pkgExt = ext.get()
      if depNames.contains(pkgExt.name) or depNames.contains(target.name):
        if not seenPaths.contains(pkgExt.srcDir):
          seenPaths.incl(pkgExt.srcDir)
          result.add(pkgExt.srcDir)
  for target in registeredCollections():
    let ext = retrieveExtension[NimPackageExtension](target)
    if ext.isSome:
      let pkgExt = ext.get()
      if depNames.contains(pkgExt.name) or depNames.contains(target.name):
        if not seenPaths.contains(pkgExt.srcDir):
          seenPaths.incl(pkgExt.srcDir)
          result.add(pkgExt.srcDir)

  # The workspace siblings a develop override records for a dependency
  # that is not a Nimble catalog package. The CLI hands them over
  # (``NimDevelopSiblingsEnvVar``); a `nimble:` package's override it
  # applies itself, in the catalog roots ``nimRepropathsConfig`` appends.
  # A sibling's source directory is read from its `.nimble` by the static
  # reader (`srcDir`, Nimble's `realDir`); a sibling whose `.nimble` cannot
  # be read that way contributes its `src`, else its root, as an
  # unrecorded sibling does below.
  proc srcElseRoot(siblingDir: string): string {.nimcall.} =
    if dirExists(siblingDir / "src"): siblingDir / "src" else: siblingDir
  template addPath(dir: string) =
    let spelled = dir.replace('\\', '/')
    if not seenPaths.contains(spelled):
      seenPaths.incl(spelled)
      result.add(spelled)
  # A `--locked` build puts no working tree of a sibling here
  # (Workspace-And-Develop-Mode.md §"A locked build sets aside every develop
  # override"): the compile receives each locked dependency's tree through
  # the producer channel, never a checkout's working tree.
  #
  # Both variables shape the graph, and the engine hands them over in this
  # process's environment: each is reported as an evaluation input, so a
  # cached provider graph is not served once either changes (an override
  # recorded, dropped or applied in a `--locked` build changes only them).
  providerEnvironmentInput(NimDevelopLockedEnvVar)
  if getEnv(NimDevelopLockedEnvVar) == "1":
    return
  providerEnvironmentInput(NimDevelopSiblingsEnvVar)
  var recorded = initHashSet[string]()
  for (name, siblingDir) in decodeNimDevelopSiblings(
      getEnv(NimDevelopSiblingsEnvVar)):
    if name.startsWith("nimble:") or name notin depNames or
        not dirExists(siblingDir):
      continue
    recorded.incl(name)
    let reading = readPackageDir(siblingDir)
    if reading.kind == prRead: providerFileInput(reading.nimbleFile)
    addPath(
      if reading.kind == prRead: sourceDir(reading.file, siblingDir)
      else: srcElseRoot(siblingDir))

  # Physical sibling directories next to the current project, matched by
  # the dependency's name: a Reprobuild workspace package. A `nimble:`
  # catalog package is never matched this way (Nimble-Package-Catalog
  # NPC-AREQ27): its line is the lock's store tree, or the sibling a
  # recorded override names, matched by origin identity.
  let parent = getCurrentDir().parentDir()
  for dep in depNames:
    if dep.startsWith("nimble:") or dep in recorded:
      continue
    let siblingDir = parent / dep
    if dirExists(siblingDir):
      addPath(srcElseRoot(siblingDir))

proc nimRepropathsConfig*(pkg: NimPackage;
                           reproPathsFile = "repro.paths";
                           gitignoreFile = ".gitignore";
                           configNimsFile = "config.nims"): seq[BuildActionDef] {.discardable.} =
  discard pkg
  reproNimPathsEnabled = true
  reproConfigNimsFile = configNimsFile
  
  let paths = resolveNimPackagePaths()
  var lines: seq[string] = @[]
  for p in paths:
    lines.add("switch(\"path\", \"" & p & "\")")
  # Nim-Package-Path-Handling.md § 5: then the lines of each Nimble catalog
  # package of the lock -- its verified store tree joined with its record's
  # `srcDir`, then joined with each of its record's `paths` entries in
  # record order (NPC-M18) -- packages in the lock's topological order,
  # then name, as the build resolved them. The lines differ between two
  # hosts only in the store's prefix. A path under `$HOME/.nimble` never
  # appears: only store trees do.
  #
  # A catalog package a develop sibling overrides (NPC-AREQ27) arrives as
  # the sibling's source directory, then the sibling's own `paths`, in its
  # place; the file says so before the first of them, with the sibling read
  # through its `.nimble` as the CLI read it.
  #
  # The line before such a package's line says which override put it there
  # (Nim-Package-Path-Handling.md § 5): `# develop override of nimble:<name>:
  # <dir> (declared repo <repo>)` or `(recorded override)`.
  #
  # The roots and the overrides come in this process's environment: each
  # variable is reported as an evaluation input (as is each overriding
  # checkout's `.nimble`), so a cached provider graph whose `repro.paths`
  # names other roots or another override is never served.
  providerEnvironmentInput(NimblePathDirsEnvVar)
  providerEnvironmentInput(NimDevelopSiblingsEnvVar)
  var developed = initTable[string, string]()
  for s in decodeNimDevelopSiblingNotes(getEnv(NimDevelopSiblingsEnvVar)):
    if not s.name.startsWith("nimble:"): continue
    let reading = readPackageDir(s.dir)
    if reading.kind == prRead:
      providerFileInput(reading.nimbleFile)
      developed[sourceDir(reading.file, s.dir).replace('\\', '/')] =
        s.name & ": " & (if s.note.len > 0: s.note else: s.dir)
  for p in decodeNimblePathDirs(getEnv(NimblePathDirsEnvVar)):
    let spelled = p.replace('\\', '/')
    if spelled notin paths:
      if spelled in developed:
        lines.add("# develop override of " & developed[spelled])
      lines.add("switch(\"path\", \"" & spelled & "\")")
  let pathsContent = lines.join("\n") & "\n"
  
  let writePathsAction = fs.writeText(reproPathsFile, pathsContent,
    actionId = "generate_nim_paths_" & currentOwningPackage())
  result.add(writePathsAction)
  
  var ignoreFile = gitignoreFile
  if dirExists(getCurrentDir() / ".hg"):
    ignoreFile = ".hgignore"
  let ignoreAction = fs.ensureLine(ignoreFile, reproPathsFile,
    actionId = "ensure_ignore_nim_paths_" & currentOwningPackage())
  result.add(ignoreAction)
  
  # Nim-Package-Path-Handling.md Edge (c): the managed block
  # `repro:project:<package>:repro-paths-bootstrap`. Its sentinels are
  # rendered by the managed-file writer from the block id; a block an
  # earlier release wrote with a `:v1` suffix is replaced in place.
  #
  # NOT IN THE RECIPE'S OWN COMPILES. The provider compile
  # (`-d:reproProviderMode`) and the interface extraction
  # (`-d:reproInterfaceMode`) evaluate this `config.nims` too, but the file
  # is an OUTPUT of the graph they compute: the first build compiles the
  # provider before `generate_nim_paths_*` has written it, and the second
  # finds it, so both provider edges recompiled on the first re-run of an
  # unchanged checkout (reprobuild-specs issue 2026-11-26-a-second-build-in-
  # the-same-checkout-compiles-the-provider-again-on-both-edges). Those
  # compiles are handed their library paths by the engine, and the first
  # build already compiles without the file.
  let snippet = "when not defined(reproProviderMode) and " &
    "not defined(reproInterfaceMode) and\n    withDir(thisDir(), " &
    "system.fileExists(\"" & reproPathsFile & "\")):\n  include \"" &
    reproPathsFile & "\""
  
  let snippetAction = fs.ensureSnippet(configNimsFile,
    blockId = "repro-paths-bootstrap",
    snippet = snippet,
    actionId = "ensure_snippet_config_nims_" & currentOwningPackage())
  result.add(snippetAction)
