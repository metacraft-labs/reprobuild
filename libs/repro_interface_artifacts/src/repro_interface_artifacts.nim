from repro_core/process_streams import drainStream
import std/[algorithm, json, options, os, osproc, sequtils, sets, streams,
            strtabs, strutils, tables, tempfiles, times]
when defined(windows):
  import std/monotimes

when defined(windows):
  type
    ProviderLockHandle = pointer
    ProviderLockDword = uint32
    ProviderLockWideString = WideCString

  const
    ProviderLockInvalidHandle = cast[ProviderLockHandle](-1'i64)
    ProviderLockGenericRead = 0x80000000'u32
    ProviderLockGenericWrite = 0x40000000'u32
    ProviderLockOpenAlways = 4'u32
    ProviderLockFileAttributeNormal = 0x80'u32
    ProviderLockSharingViolation = 32'u32

  proc providerLockCreateFileW(
      path: ProviderLockWideString;
      desiredAccess, shareMode: ProviderLockDword;
      securityAttributes: pointer;
      creationDisposition, flagsAndAttributes: ProviderLockDword;
      templateFile: ProviderLockHandle): ProviderLockHandle
    {.stdcall, dynlib: "kernel32", importc: "CreateFileW".}

  proc providerLockCloseHandle(handle: ProviderLockHandle): int32
    {.stdcall, dynlib: "kernel32", importc: "CloseHandle".}

  proc providerLockGetLastError(): ProviderLockDword
    {.stdcall, dynlib: "kernel32", importc: "GetLastError".}

  type
    WinStartupInfoW {.importc: "STARTUPINFOW", header: "<windows.h>", bycopy.} = object
      cb: ProviderLockDword
      lpReserved: pointer
      lpDesktop: pointer
      lpTitle: pointer
      dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags: ProviderLockDword
      wShowWindow, cbReserved2: uint16
      lpReserved2: pointer
      hStdInput, hStdOutput, hStdError: ProviderLockHandle

    WinProcessInformation {.importc: "PROCESS_INFORMATION", header: "<windows.h>", bycopy.} = object
      hProcess, hThread: ProviderLockHandle
      dwProcessId, dwThreadId: ProviderLockDword

    WinSecurityAttributes {.importc: "SECURITY_ATTRIBUTES", header: "<windows.h>", bycopy.} = object
      nLength: ProviderLockDword
      lpSecurityDescriptor: pointer
      bInheritHandle: int32

  const
    WinStartfUseStdHandles = 0x00000100'u32
    WinCreateAlways = 2'u32
    WinOpenExisting = 3'u32
    WinFileShareRead = 1'u32
    WinFileShareWrite = 2'u32
    WinWaitInfinite = 0xFFFFFFFF'u32
    WinStdInputHandle = -10'i32

  proc winGetStdHandle(nStdHandle: int32): ProviderLockHandle
    {.stdcall, dynlib: "kernel32", importc: "GetStdHandle".}

  proc winCreateProcessW(
      lpApplicationName, lpCommandLine: pointer;
      lpProcessAttributes, lpThreadAttributes: pointer;
      bInheritHandles: int32;
      dwCreationFlags: ProviderLockDword;
      lpEnvironment: pointer;
      lpCurrentDirectory: pointer;
      lpStartupInfo: ptr WinStartupInfoW;
      lpProcessInformation: ptr WinProcessInformation): int32
    {.stdcall, dynlib: "kernel32", importc: "CreateProcessW".}

  proc winWaitForSingleObject(hHandle: ProviderLockHandle; dwMilliseconds: ProviderLockDword): ProviderLockDword
    {.stdcall, dynlib: "kernel32", importc: "WaitForSingleObject".}

  proc winGetExitCodeProcess(hProcess: ProviderLockHandle; lpExitCode: ptr ProviderLockDword): int32
    {.stdcall, dynlib: "kernel32", importc: "GetExitCodeProcess".}

  proc winGetFileSizeEx(hFile: ProviderLockHandle; lpFileSize: ptr int64): int32
    {.stdcall, dynlib: "kernel32", importc: "GetFileSizeEx".}
else:
  import std/posix


import cbor
import repro_core
import repro_core/file_lock
from repro_core/durable_replace import replaceFileDurably,
  syncDirectoryDurably, syncExistingFileDurably
import repro_core/workspace_siblings
from repro_core/dependency_links import dependencyRootFromLinks
from repro_core/store_root import StoreRootEnvVarName, userStoreRootOrEmpty
import repro_core/variant_assignments
when defined(posix):
  import repro_core/owned_directory
  export owned_directory.OwnedDirectoryError
from repro_core/scratch_env import ScratchLocationEnvNames
import repro_core/installed_prefix_nim
import repro_core/sibling_source_policy
import repro_core/process_env
import repro_core/git_separated
export file_lock.ReproFileLock
import repro_interface_artifacts/compiler_args_transport
when defined(windows):
  # Only the Windows wait in `runCommand` has a bounded wait to decide; the
  # POSIX arm waits on the child directly.
  import repro_interface_artifacts/compile_watchdog
import repro_interface_artifacts/closure_manifest
export closure_manifest
import repro_interface_artifacts/gem_closure_manifest
export gem_closure_manifest
import repro_core/ambient_execution
import repro_core/paths as corepaths
import repro_core/relocation
import repro_core/source_root
import repro_core/c_compiler
import repro_core/c_compiler_probe
import repro_core/recipe_compiler_requirement
export c_compiler_probe.CCompilerProbe, c_compiler_probe.cCompilerUnusableMessage
import repro_core/nix_store_roots
import repro_core/nim_configuration_trust
export nim_configuration_trust
import repro_core/portable_release_launch
export portable_release_launch
import repro_domain_types
import repro_hash
import repro_project_dsl
import repro_interface_artifacts/nim_search_path_script
import repro_interface_artifacts/provider_compile_stats_id
export nim_search_path_script
export provider_compile_stats_id
import repro_interface_artifacts/engine_sdk_mismatch
from repro_project_dsl/engine_recipe_skew import reprobuildSourceTreeVersion
from repro_project_dsl/reprobuild_packages_catalog import checkoutHeadRevision

# There is deliberately no build-time Nim compiler constant. The Nim that
# compiles a recipe is the one the bootstrap provisions
# (``repro_tool_profiles.ensureBootstrapToolchainEnv``) or the one a caller
# names in ``REPRO_NIM_COMPILER``; it is never a path baked in when ``repro``
# itself was built (reprobuild-specs Distribution-And-Packaging.milestones.org,
# M5, "pin the provider-compile toolchain", rule 2). The constant that used to
# stand here, ``staticExec("command -v nim")``, was also an error message on
# every Windows build: ``staticExec`` runs no shell there, so ``command`` is
# not found and the last output line is Nim's "Requested command not found".
#
# ``BuiltCCompilerPath`` -- the C compiler ``repro`` was built with -- is
# defined in ``repro_core/c_compiler`` with the rest of the C compiler
# selection, which the profile compile shares. The names below used to be
# defined here and are re-exported for the callers that import them from here.
export c_compiler.CCompilerUnusableError, c_compiler.bootstrapCCompilerEnv,
  c_compiler.bootstrapSdkRootEnv, c_compiler.bootstrapSysrootArgs,
  c_compiler.cCompilerOverrideRemedy

# The compile edges' entropy blessing is declared once, in
# `repro_core/entropy_blessings`, because the profile compile -- which sits
# below this library -- carries the same one. It used to be defined here and
# is re-exported for the callers that name it through this module.
export ProviderCompilerEntropyJustification

proc compileTimeSourceRoot(name: string): string {.compileTime.} =
  ## Preserve source-only dependency roots from the environment that built
  ## ``repro``. A Nix-built CLI can then compile out-of-tree providers after
  ## leaving its dev shell; embedding the store paths also keeps those inputs
  ## in the installed closure. Runtime overrides and live sibling checkouts
  ## still take precedence at resolution time.
  # An image built as an installed prefix for another machine
  # (`-d:reproInstalledPrefix`, Distribution-And-Packaging §5.3) bakes in
  # none of these: every one is a path of the build host. It seeds the same
  # variables from its installed layout at start-up instead
  # (`ensureInstalledSourcePackageEnvironment`).
  when defined(reproInstalledPrefix):
    return ""
  let root = getEnv(name)
  if root.len == 0 or root.isAbsolute:
    root
  else:
    # Nim VM cannot call the Windows current-directory API used by
    # `absolutePath`. This module's source location is already known during
    # compilation, so resolve build-environment paths against the reprobuild
    # checkout without consulting ambient process state.
    let reprobuildRoot = currentSourcePath().parentDir.parentDir.parentDir.parentDir
    os.normalizedPath(reprobuildRoot / root)

const BuiltSourcePackageRoots = [
  ("REPRO_TEST_ADAPTERS_SRC", compileTimeSourceRoot("REPRO_TEST_ADAPTERS_SRC")),
  ("FASTSTREAMS_SRC", compileTimeSourceRoot("FASTSTREAMS_SRC")),
  ("NIM_STEW_SRC", compileTimeSourceRoot("NIM_STEW_SRC")),
  ("NIM_SERIALIZATION_SRC", compileTimeSourceRoot("NIM_SERIALIZATION_SRC")),
  ("NIM_JSON_SERIALIZATION_SRC", compileTimeSourceRoot("NIM_JSON_SERIALIZATION_SRC")),
  ("NIM_TOML_SERIALIZATION_SRC", compileTimeSourceRoot("NIM_TOML_SERIALIZATION_SRC")),
  ("SSZ_SERIALIZATION_SRC", compileTimeSourceRoot("SSZ_SERIALIZATION_SRC")),
  ("NIMCRYPTO_SRC", compileTimeSourceRoot("NIMCRYPTO_SRC")),
  ("BEARSSL_SRC", compileTimeSourceRoot("BEARSSL_SRC")),
  ("RESULTS_SRC", compileTimeSourceRoot("RESULTS_SRC")),
  ("STINT_SRC", compileTimeSourceRoot("STINT_SRC")),
  ("IO_MON_SRC", compileTimeSourceRoot("IO_MON_SRC")),
  ("STACKABLE_HOOKS_SRC", compileTimeSourceRoot("STACKABLE_HOOKS_SRC")),
  ("GOSTI_SRC", compileTimeSourceRoot("GOSTI_SRC")),
  ("SHM_GSET_SRC", compileTimeSourceRoot("SHM_GSET_SRC")),
  ("CLI_SPEC_SRC", compileTimeSourceRoot("CLI_SPEC_SRC")),
  ("ENTRYPOINTS_SRC", compileTimeSourceRoot("ENTRYPOINTS_SRC")),
  ("EXEC_PROTOCOLS_SRC", compileTimeSourceRoot("EXEC_PROTOCOLS_SRC")),
  # confutils: repro's own command line (``repro_cli_support/cli_program``)
  # is instantiated through it, so a nested compile of the engine needs it.
  ("CONFUTILS_SRC", compileTimeSourceRoot("CONFUTILS_SRC")),
  ("REPRO_CT_TEST_RUNNER_SRC",
    compileTimeSourceRoot("REPRO_CT_TEST_RUNNER_SRC")),
  # The PIN, not ``CODETRACER_SRC``. This table is re-exported into every
  # nested compile through ``seedSourcePackageEnvironment``, so an entry here
  # becomes a set environment variable in the child. Carrying ``CODETRACER_SRC``
  # would hand the child a "user override" the user never wrote, and the
  # sibling checkout ``config.nims`` prefers would stop being consulted.
  ("CODETRACER_PINNED_SRC", compileTimeSourceRoot("CODETRACER_PINNED_SRC")),
  ("RUNQUOTA_SRC", compileTimeSourceRoot("RUNQUOTA_SRC")),
]

const BuiltLibraryPrefixes = [
  ## The C library prefixes of the shell that BUILT this `repro`, baked in
  ## for the same reason as `BuiltSourcePackageRoots`: repro provisions these
  ## libraries, so the provider compile it runs should not depend on whether
  ## the CALLER's shell happens to export them.
  ##
  ## Without them, a caller whose shell lacks `BLAKE3_PREFIX` & co. fell
  ## through to `nixPrefix`, which enumerates all of `/nix/store` and takes
  ## the first name match. That was 11% of the CPU of a warm `repro exec`
  ## (perf, 2026-09-29), and it is not hermetic: which store path matches
  ## first depends on the host. An explicit caller value still wins; this is
  ## consulted after it and before the homebrew and store-scan fallbacks.
  ("BLAKE3_PREFIX", compileTimeSourceRoot("BLAKE3_PREFIX")),
  ("XXHASH_PREFIX", compileTimeSourceRoot("XXHASH_PREFIX")),
  ("CLINGO_PREFIX", compileTimeSourceRoot("CLINGO_PREFIX")),
  # SQLite has a second reason to be here. A store holds SQLite builds from
  # several nixpkgs revisions, each linked against that revision's glibc, so
  # the store-scan fallback can hand the provider link a SQLite built for a
  # NEWER glibc than the toolchain's (`undefined reference to
  # 'sinh@GLIBC_2.44'`). The prefix the building shell exported is the one
  # `repro` itself linked against, and therefore one the toolchain can link.
  # Both the flake dev shell and the package derivation export it.
  ("SQLITE_PREFIX", compileTimeSourceRoot("SQLITE_PREFIX")),
  # OpenSSL's library directory (the flake dev shell exports it). Without
  # it the provider compile, whose allowlisted environment carries none of
  # the caller's OpenSSL variables, fell through to the `/nix/store` scan
  # inside the edge: the scan's answer depends on the host's store, and the
  # listing itself is an observation of every entry of `/nix/store`, so the
  # edge's record was bound to that host's store and could never be shared
  # (Edge-Derived-Identities.md §7.2 step 2, M17 deliverable 10).
  ("OPENSSL_LIBDIR", compileTimeSourceRoot("OPENSSL_LIBDIR")),
]

proc builtLibraryPrefix(envName: string): string =
  for entry in BuiltLibraryPrefixes:
    if entry[0] == envName:
      return entry[1]

proc builtSourcePackageRoot(envName: string): string =
  for entry in BuiltSourcePackageRoots:
    if entry[0] == envName:
      return entry[1]
# ``SeededSourceEnvironmentVar`` and the reader of what it records live in
# ``repro_core/source_root``, because the build engine, which sits below this
# module, withholds the seeded roots from the actions it launches.

proc seededSourcePackageEnvironmentNames*(): seq[string] =
  ## The names this process seeded that still hold the seeded value, followed
  ## by ``SeededSourceEnvironmentVar`` itself when it is set: exactly what
  ## ``clearSeededSourcePackageEnvironment`` removes. For a caller that has to
  ## keep the seeds for its own later compiles and so withdraws them from a
  ## child's environment table instead of from this process.
  seededSourceRootNames()

proc clearSeededSourcePackageEnvironment*() =
  ## Remove only unchanged bootstrap additions. Explicit caller values and
  ## overrides made since seeding remain authoritative.
  for name in seededSourcePackageEnvironmentNames():
    delEnv(name)

proc seedSourcePackageEnvironment*(roots: openArray[(string, string)]) =
  ## Child compilers rebuild the interface-artifact module and therefore
  ## cannot see its parent's compile-time constants. Export valid embedded
  ## roots through the process environment so every nested extractor and
  ## resource-accessor compile inherits the same source closure.
  for (envName, root) in roots:
    # A build-time relative path is anchored at the directory where the CLI
    # happened to be compiled. Re-exporting it from a consumer or temp runner
    # silently changes its meaning. New binaries normalize such roots while
    # compiling; rejecting them here also keeps older binaries from poisoning
    # cold out-of-tree interface extraction.
    # Empty counts as unset: an older build withheld the engine's roots from
    # its actions by blanking them (a current one removes them,
    # ``withheldSourceRootNames`` in the build engine), and an inner
    # ``repro`` run by such an action seeds its own.
    if getEnv(envName).len == 0 and root.isAbsolute and
        dirExists(extendedPath(root)):
      putEnv(envName, root)
      let previous = getEnv(SeededSourceEnvironmentVar)
      putEnv(SeededSourceEnvironmentVar,
        previous & (if previous.len > 0: "\n" else: "") &
        envName & "=" & toHex(root))

# The installed layout (``share/repro/{source,src}`` beside ``bin/``) is defined
# ONCE, in ``repro_core/source_root``, because the profile compile needs it too
# and sits below this module (Gradual-Nix-To-Reprobuild-Migration GM1w). These
# names are re-exported so existing importers keep resolving them here.
export SeededSourceEnvironmentVar, ProjectVisibleSourceRootNames,
  engineSourceRootName, engineSourceRootSeeds
export InstalledSourceRootSubdir, InstalledSourceTreesSubdir,
  InstalledSourcePackageTrees, installedLayoutSourceRoot,
  installedLayoutPackageTrees, installedLayoutSourceRoots,
  installedLayoutPrefixCandidates

proc ensureInstalledSourcePackageEnvironment*() =
  ## Make an unpacked release archive self-contained.
  ##
  ## Native packages get their source roots from a generated wrapper
  ## (Distribution-And-Packaging §5). A release ARCHIVE has no wrapper that
  ## can do it everywhere: on Windows ``repro.exe`` is run directly. Without
  ## these roots the first compile reprobuild runs for a project -- interface
  ## extraction -- has only the consumer's directory to search and fails with
  ## ``cannot open file: repro_interface_artifacts``. So the image seeds them
  ## itself from ``<prefix>/share/repro/{source,src}`` beside its own ``bin``.
  ##
  ## Only unset variables are filled (an explicit caller value, or a wrapper's,
  ## always wins), and the seeding is recorded like the build-time roots so
  ## ``clearSeededSourcePackageEnvironment`` can withdraw it before a provider
  ## captures the user's environment. Runs BEFORE the build-time roots are
  ## seeded, so the archive's own copy outranks paths that only exist on the
  ## machine that built it.
  ##
  ## The prefixes probed are ``repro_core/source_root``'s
  ## ``runningImagePrefixCandidates``, the same ones its resolver's
  ## installed-layout arm consults, so the root seeded here and the root
  ## ``resolveReprobuildSourceRoot`` returns cannot disagree.
  for prefix in runningImagePrefixCandidates():
    let roots = installedLayoutSourceRoots(prefix)
    if roots.len > 0:
      seedSourcePackageEnvironment(roots)
      return

proc ensureBuiltSourcePackageEnvironment*() =
  # The wrapper's roots first: they name what this package was built against
  # and used to outrank the archive and build-time roots as explicit values.
  # They arrive under private names (``repro_core/source_root``'s
  # ``engineSourceRootSeeds``) and are seeded, so actions never inherit them.
  seedSourcePackageEnvironment(engineSourceRootSeeds())
  ensureInstalledSourcePackageEnvironment()
  seedSourcePackageEnvironment(BuiltSourcePackageRoots)

type
  InterfaceEnvelopeKind* = enum
    iekProjectInterface
    iekProviderCompile

  InterfaceParamKind* = enum
    ipkPositional
    ipkFlag

  SourceLocation* = object
    file*: string
    line*: int

  InterfaceParam* = object
    name*: string
    nimType*: string
    kind*: InterfaceParamKind
    position*: int
    alias*: string
    required*: bool
    location*: SourceLocation

  InterfaceCommand* = object
    name*: string
    params*: seq[InterfaceParam]
    providerEntrypointId*: string
    location*: SourceLocation

  InterfaceExecutable* = object
    exportName*: string
    binaryName*: string
    commands*: seq[InterfaceCommand]
    location*: SourceLocation

  InterfaceLibrary* = object
    name*: string
    kind*: LibraryKind
    exportedPath*: string
      ## Cross-Repo-Source-Consumption SC-11 (§4.2a.4): the producer-relative
      ## Nim library source root a consumer threads onto its ``nim c --path:``.
      ## Empty ( = convention default ``"src"``) so existing producers work
      ## unchanged; carried across lock-pinned fetches on the interface so a
      ## non-standard layout is known from the fetched interface alone.
    location*: SourceLocation
    sourceGitlinks*: seq[GitlinkSourceRequirement]
      ## Cross-Repo-Source-Consumption §4.2a.2a: the gitlinks the exported
      ## source requires. Carried from v39 on, after ``location``; a v<39
      ## payload decodes it empty, and a nonempty value is never written at
      ## a version that cannot carry it (``writeLibrary`` refuses), so a
      ## reader that cannot honour the requirement refuses the envelope by
      ## version instead of compiling against source missing those trees.

  InterfaceResourceDeterminism* = enum
    ## RP4: the determinism class carried on an ``InterfaceResource``,
    ## a self-contained mirror (by ordinal) of
    ## ``repro_home_resources``'s ``ResourceDeterminism`` so the codec
    ## does not pull the home-resources / blake3 closure into the
    ## interface-artifacts library. The ``resourceType`` DSL macro maps
    ## the generic-lane ``ResourceDeterminism`` onto this enum at
    ## interface-lifting time. Ordinals MUST stay aligned with
    ## ``ResourceDeterminism`` (rdStrong=0 … rdVolatile=3).
    irdStrong        ## bytewise reproducible; cross-machine substitutable
    irdWeak          ## reproducible up to declared noise
    irdHostBound     ## realization is machine-specific
    irdVolatile      ## inherently non-reproducible

  InterfaceResourceAttr* = object
    ## RP4: one typed attribute of a resource contract — the field name
    ## and its Nim type, as declared by an ``attr <name>: <type>`` line
    ## in the ``resourceType`` block. Mirrors ``InterfaceParam`` in
    ## spirit: it is the typed-wrapper parameter surface a consumer
    ## binds against, so renaming a field (or changing its type) SHIFTS
    ## the exported schema and the interface fingerprint.
    name*: string
    nimType*: string
    location*: SourceLocation

  InterfaceResourceEntrypoints* = object
    ## RP4: the driver ops a resource provider exposes as protocol entry
    ## points (v1 §5). Each is the ``providerEntrypointId`` a consumer's
    ## resource op lowers to an ``InvokeEntryPoint`` against. ``plan`` is
    ## carried as a first-class protocol op even though the generic
    ## native driver folds planning into ``reconcileResources`` — the
    ## contract shape is the protocol surface, not the native vtable.
    identity*: string
    digest*: string
    observe*: string
    plan*: string
    apply*: string

  InterfaceResource* = object
    ## RP4 (Provider-Runtime-Protocol-v1 §5): a resource type crossing
    ## the interface boundary as a typed contract, alongside
    ## ``InterfaceExecutable`` / ``InterfaceLibrary``. Carries the stable
    ## ``typeId``, the determinism class (part of the contract so a
    ## consumer can reason about a resource edge WITHOUT invoking the
    ## driver), the typed attribute schema, and the entry-point
    ## descriptors for the driver ops.
    typeId*: string
    determinism*: InterfaceResourceDeterminism
    attributes*: seq[InterfaceResourceAttr]
    entrypoints*: InterfaceResourceEntrypoints
    location*: SourceLocation

  InterfaceActivityParam* = object
    ## Shared-Development-Services L3: one constructor-style typed
    ## parameter of a lifted dev-env activity. ``nimType`` is the
    ## author's own type expression, carried verbatim and resolved in the
    ## CONSUMING compilation — the same contract
    ## ``InterfaceResourceAttr.nimType`` has.
    name*: string
    nimType*: string
    location*: SourceLocation

  InterfaceConfigKey* = object
    ## Shared-Development-Services L3: one ``config:`` key of a lifted
    ## activity, which is "the ``config:`` surface with defaults so a
    ## consumer's ``enable`` block typechecks" (L3 ``:gate:``).
    ##
    ## ``hasDefault`` is carried separately from ``defaultRepr`` because
    ## ``issuer: string`` and ``issuer: string = ""`` are different
    ## declarations and only the first makes the key REQUIRED at the
    ## ``enable`` site.
    name*: string
    nimType*: string
    defaultRepr*: string
    hasDefault*: bool
    description*: string
    location*: SourceLocation

  InterfaceServiceIdentityMode* = enum
    ## Shared-Development-Services L4 (§4.2): the lifted mirror of the
    ## DSL's ``ServiceIdentityKind``. A separate enum for the reason
    ## ``InterfaceResourceDeterminism`` is one: this module must not
    ## import the DSL's type graph, and the artifact's wire format is
    ## versioned independently of it. The ordinals line up and
    ## ``toProjectInterface`` maps ordinal-for-ordinal.
    isimDerived  ## ``identity derived`` — a digest of the definition
    isimStable   ## ``identity stable "<id>"`` — an author-assigned id

  InterfaceServiceScope* = enum
    ## Shared-Development-Services L4 (§4.1): the lifted mirror of the
    ## DSL's ``ServiceScope``. ``issProject`` is ordinal 0, matching the
    ## DSL default, so a v<22 payload decodes to it.
    issProject
    issWorkspace
    issUser
    issSystem

  InterfaceService* = object
    ## Shared-Development-Services L3 (§3): a dev-env service crossing
    ## the interface boundary as a typed contract, alongside
    ## ``InterfaceExecutable`` / ``InterfaceLibrary`` /
    ## ``InterfaceResource``.
    ##
    ## It carries the service's SIGNATURE — its name, the activity that
    ## declares it, and the handle type a consumer reaches it through —
    ## and deliberately NOT its implementation. A consumer compiles
    ## against the name; it does not compile against the ``executable``,
    ## ``args``, ``runtimeFile`` or ``on <trigger>:`` setters L1 lowers.
    ## That split is the whole reason the fingerprint is not a
    ## rebuild-everything hammer: a producer changing its service's argv
    ## re-lifts to the SAME interface digest, while renaming the service
    ## shifts it. Both directions are measured in
    ## ``t_l3_lift_carries_service_and_activity_signatures.nim``.
    name*: string
    activityName*: string
      ## The declaring activity, or "" for a package-level service.
    handleType*: string
      ## The generated Nim type the service's handle is a member of.
      ## Empty for a package-level service.
    identityMode*: InterfaceServiceIdentityMode
      ## Shared-Development-Services L4: the DECLARED identity mode. This
      ## is the one part of §4 that is signature rather than
      ## implementation, and the distinction is worth stating because the
      ## paragraph above spends itself on the opposite point: a consumer
      ## does not care HOW the service is built, and it must care whether
      ## the instance it is handed is keyed by a declared id or by a
      ## digest of somebody else's build — that is the difference between
      ## "my state survives their edit" and "my state forks on it"
      ## (§4.2). So renaming the service moves the fingerprint, changing
      ## its ``args`` does not, and changing ``identity`` or ``scope``
      ## does. All three are measured in
      ## ``t_l4_identity_and_scope_cross_the_lift.nim``.
    identityStableId*: string
      ## The declared id when ``identityMode`` is ``isimStable``; empty
      ## for ``isimDerived``.
    scope*: InterfaceServiceScope
      ## The DECLARED scope — the other half of §4's instance key.
    compatibilityMajor*: uint32
      ## Shared-Development-Services L6 (§4.3): the DECLARED MAJOR
      ## COMPATIBILITY FIELD, from ``compatibility <n>``.
      ##
      ## It is the input to the one outcome of §4.3's three that is NOT
      ## decided on the fingerprint: "| major compatibility field differs
      ## | **Refuse.** Attaching would hand the consumer a handle whose
      ## members it cannot use; a warning there would be a defect report
      ## written after the damage |". Without a field for it the table's
      ## bottom row has no input at all and the decision degenerates to
      ## two outcomes — the design §4.3 is written to reject.
      ##
      ## SIGNATURE, like identity and scope and for the same reason: it
      ## is a fact about what the consumer may DO with the handle, not
      ## about how the producer builds it. So it is inside the
      ## fingerprint projection, and a producer editing the service's
      ## ``args`` still re-lifts to the same digest.
      ##
      ## ``0`` means undeclared and is the zero value on purpose: a v<23
      ## payload carries no major, so it decodes to 0 and compares EQUAL
      ## to every freshly lifted definition that declared none. Were the
      ## default 1, the decision's only refusing outcome would fire at an
      ## artifact-format boundary rather than at an incompatibility. The
      ## DSL therefore refuses ``compatibility 0``.
      ##
      ## ``repro_resources/service_attach`` is what compares it; this
      ## module only carries it, which is the split that keeps the
      ## comparison out of the artifact codec.
    contributionPoints*: seq[string]
      ## Shared-Development-Services D-SS11 (§4.6): the CONTRIBUTION
      ## POINTS this service converges, bare names, declaration order.
      ##
      ## §4.6 requires exactly this of the lift: "The owner's lifted
      ## interface must **carry its contribution points**, so a
      ## consumer's contribution is type-checked against a declared
      ## point and a misspelled one is refused by name at the consumer's
      ## compile time." Before v24 the points existed only in the
      ## owner's own lowering and the owner's own process, which is why
      ## L9 measured the contribution lane as intra-process: a consumer
      ## had nothing to compile against.
      ##
      ## IT IS IN THE FINGERPRINT, and that is deliberate rather than
      ## incidental. §4.3 decides attach-or-warn on the interface
      ## fingerprint, and a running instance that no longer converges a
      ## point its consumer contributes to has changed what that consumer
      ## compiled against -- the clearest possible case of "the members
      ## that differ". An empty list is a service that converges none, so
      ## every pre-v24 row and every freshly lifted service that
      ## declares no `converge` AGREE rather than refusing each other
      ## over a format boundary.
    location*: SourceLocation

  InterfaceActivity* = object
    ## Shared-Development-Services L3 (§3): a dev-env activity's lifted
    ## signature — "the handle type and its members … and the ``config:``
    ## surface with defaults".
    ##
    ## DEFERRED, BY MILESTONE. L3's gate also names "the declared
    ## identity and scope" and "the shared collections it converges".
    ##
    ## L4 landed the first of those and put it on ``InterfaceService``,
    ## NOT here. ``identity`` and ``scope`` are setters of a ``service``
    ## block: one activity may declare several services, and §4 keys an
    ## INSTANCE — a service — by ``(identity, scope)``. Every service
    ## named in ``services`` below has its own row carrying them, so a
    ## copy here would be a second place for one fact to disagree with
    ## itself.
    ##
    ## "The shared collections it converges" (L8) is still absent and is
    ## still not invented. It is added as a field here plus one more
    ## version-gated block in ``encodeInterfacePayload`` — the additive
    ## route ``publicLibraries`` took at v9, ``publicResources`` at v12
    ## and L4's identity/scope at v22 — and nothing in this shape has to
    ## change for it.
    name*: string
    handleType*: string
    params*: seq[InterfaceActivityParam]
    config*: seq[InterfaceConfigKey]
    services*: seq[string]
      ## Names of the services this activity declares, in declaration
      ## order. Each is also a member of ``handleType``, and each has its
      ## own ``InterfaceService`` row.
    location*: SourceLocation

  InterfaceNixProvisioning* = object
    packageName*: string
    contributor*: string
    selector*: string
    executablePath*: string
    expressionFile*: string
    nixpkgsRef*: string
    nixpkgsRev*: string
    nixpkgsNarHash*: string
    packageId*: string
    lockIdentity*: string
    version*: string
      ## ``NixPackageProvisioningDef.version``: the release the record
      ## realizes, "" when it names none (v32).
    location*: SourceLocation

  InterfaceTarballProvisioning* = object
    packageName*: string
    contributor*: string
    url*: string
    mirrors*: seq[string]
    sha256*: string
    archiveType*: string
    executablePath*: string
    executableAlias*: string
      ## Second name the realized executable is also exposed under. See
      ## ``TarballProvisioningDef.executableAlias`` for why this exists:
      ## an upstream that ships a triple-suffixed binary cannot otherwise be
      ## invoked by the name its consumers use, because a realized prefix
      ## goes on PATH as a directory and the program's name is the file's.
    prunePaths*: seq[string]
      ## Prefix-relative paths realize deletes after extraction. See
      ## ``TarballProvisioningDef.prunePaths``: an upstream archive that
      ## bundles a GUI or a debugger alongside the compiler costs store
      ## space on every consumer and can push the prefix past the shared
      ## cache's publish limit, at which point nobody gets it quickly.
    nonRedistributable*: bool
      ## Realize this entry, never PUBLISH it. See
      ## ``TarballProvisioningDef.nonRedistributable``: an archive a
      ## developer may download and run but not re-serve to others. Not part
      ## of the prefix identity -- the bytes are the same either way.
    launcher*: string
      ## The interpreter that runs ``executablePath``, for a payload that is
      ## a SCRIPT. See ``TarballProvisioningDef.launcher``: an npm bundle is
      ## not a program, so realize writes a launcher pair beside it under
      ## ``executableAlias``'s name.
    closureManifest*: string
      ## Recipe-relative path to a manifest of additional archives realize
      ## unpacks into the prefix. See
      ## ``TarballProvisioningDef.closureManifest``: an entry point with
      ## runtime dependencies is not one tarball.
    closureEntries*: seq[ClosureEntry]
      ## v34: the manifest's parsed content, inlined by whoever lifted the
      ## record (the publisher). When non-empty realization uses THESE and
      ## never opens ``closureManifest``, which a consumer of a published
      ## artifact has no way to resolve. Empty for a record whose closure
      ## has not been inlined (a recipe read in place) and for a record
      ## with no closure.
    gemClosure*: string
      ## v36: recipe-relative path to the committed gem-closure manifest
      ## (``gem_closure_manifest``) whose gems a post-extraction step
      ## installs, offline, into the realized Ruby prefix. Resolved like
      ## ``closureManifest``. "" when the record declares no gem step.
    gemEntries*: seq[GemClosureEntry]
      ## v36: the gem manifest's parsed content, inlined at the lift as
      ## ``closureEntries`` is, so that a consumer of a published artifact,
      ## which has no manifest file, installs the same gems. Realization
      ## installs THESE when present and never opens ``gemClosure``.
    gemBuildUses*: seq[InterfaceToolUse]
      ## v36: the provisioned packages the gem step builds native
      ## extensions with (the C toolchain, the MSYS root, pkg-config, the C
      ## libraries), each resolved at the lift into a tool use carrying its
      ## own realizations. Each is realized by its own provisioning edge
      ## before the step runs; never a tool found on PATH.
    gemBuildArgs*: seq[GemBuildArgs]
      ## v36: per-gem extconf arguments, in declaration order.
    gemSubstitutions*: seq[string]
      ## v36: the gems whose prebuilt platform gem the manifest may name
      ## instead of the source gem. Reviewed in the recipe; nokogiri may
      ## never appear here.
    detail*: TarballArchiveDetail
      ## GM4b (v21): the archive-realization metadata — version, alternative
      ## digests, install method, installer/pacman/bootstrap arguments, env
      ## bindings, launcher and pre-install specs, microarchitecture floor.
      ## See ``TarballProvisioningDef.detail``. v20 payloads decode with an
      ## empty detail, which is a plain archive extracted as-is.
    stripComponents*: int
    packageId*: string
    lockIdentity*: string
    cpu*: string
    os*: string
    location*: SourceLocation

  InterfaceScoopProvisioning* = object
    packageName*: string
    contributor*: string
    bucket*: string
    app*: string
    version*: string
    preferredVersion*: string
    manifestChecksum*: string
    manifestUrl*: string
    executablePath*: string
    requiresExecutionProfileChecksum*: bool
    packageId*: string
    lockIdentity*: string
    location*: SourceLocation

  ProvisioningPin* = object
    ## M7 deliverable 3 -- the provisioning contribution the resolver
    ## (``repro_interface_artifacts/contribution_selection``) selected for a
    ## package, from the committed lock or an explicit curator policy, after
    ## verifying it against the composed catalogs.
    ##
    ## RESOLUTION-TIME ONLY. It is never written by the artifact codec and
    ## never enters ``interfaceFingerprint``: it is stamped onto a decoded
    ## ``InterfaceToolUse`` by ``provisioning_pins.applyProvisioningPins``
    ## immediately before tool resolution, and the acquisition planners in
    ## ``repro_tool_profiles`` select ONLY the pinned contributor's
    ## realizations and fold ``contributionFingerprint`` into the plan's
    ## lock identity -- which keys the realized prefix, the tool profile
    ## fingerprint and the typed-tool action fingerprint (deliverable 4).
    ##
    ## The zero value means "no pin". ANY non-zero field makes it a pin, and
    ## a pin with a missing or malformed field REFUSES -- it never degrades
    ## to "unpinned".
    ##
    ## TRUST BOUNDARY. A pin is trusted input: the engine checks it against
    ## the consumer's artifact (contributor, record digest, realization) but
    ## CANNOT recompute ``contributionFingerprint`` -- that needs the
    ## provider identity, which no artifact carries -- nor re-check the
    ## lock. A hand-built pin with the right record digest and an arbitrary
    ## fingerprint, or naming a contributor the lock does not, is ACCEPTED
    ## (measured). That is safe only while the one producer is
    ## ``contribution_selection.pinOf`` over a resolution made in the SAME
    ## process. The CLI build path now builds pins
    ## (``repro_cli_support.buildProvisioningPins``), and it keeps that
    ## rule: every call re-reads the committed lock and re-runs the resolver
    ## in the calling process, and passes the result straight down the
    ## stack. Nothing persists a pin: the codec does not encode it, and the
    ## CLI tool-identity cache key binds the pins only as a DIGEST -- an
    ## entry is looked up with a key recomputed from freshly resolved pins,
    ## and no cached key, identity or lock-identity string is ever turned
    ## back into a pin. Any future route that persists, transmits or caches
    ## a pin -- or reads one back -- MUST add verification the engine can
    ## check (re-running the resolver, or a binding to the verified lock
    ## record) before it passes that pin on.
    packageName*: string
    contributor*: string
    contributionFingerprint*: string
      ## The M7 D1 contribution fingerprint, 64 lower-case hex.
    contributionRecordDigest*: string
      ## ``interfaceContributionRecordDigest`` of the selected contribution
      ## record, 64 lower-case hex -- what ties the pin to the record the
      ## consumer's interface artifact actually carries.
    realizationLockIdentity*: string
      ## For a selection made BY THE COMMITTED LOCK: the declared lock
      ## identity of the realization the lock record pins
      ## (``realization_lock_identity``). The planners provision exactly
      ## that realization of the contributor and refuse rather than take
      ## another one -- a contributor may declare several (one per
      ## platform, or a specific entry plus a catch-all), and without this
      ## the planner's declaration-order pick could differ from the
      ## realization the lock pins. Empty for a curator-policy or
      ## unique-eligible selection, which pins the contributor only.

  InterfaceHomebrewProvisioning* = object
    ## A Homebrew bridge record (``HomebrewProvisioningDef``): the cask or
    ## formula that installs the target package outside Reprobuild. Carried
    ## in ``InterfaceProvisioningContribution.homebrewProvisioning`` ONLY --
    ## ``toProjectInterface`` never adds it to a tool use's realization
    ## candidates, so no selection can pick it (reprobuild-pm spec
    ## Provisioning-Contributions.md §"Homebrew bridge records").
    packageName*: string
    contributor*: string
    kind*: string
      ## ``"cask"`` or ``"formula"``.
    token*: string
    tap*: string
    location*: SourceLocation

  InterfaceEnvironmentPrefixProvisioning* = object
    ## Package-Model.md §"Environment-provided library prefixes" (approved
    ## 2026-11-02): the variable naming the prefix of a library already
    ## installed for the build host, and the files the engine checks under it
    ## and hashes into the realization's identity. Path mode only, never
    ## under `--target`. Encoded from v30.
    packageName*: string
    variable*: string
    libraries*: seq[string]
    headers*: seq[string]
    location*: SourceLocation

  InterfaceDeclaredPlatform* = object
    ## One coordinate of a package's ``platforms:`` declaration (PMC-1), in
    ## the token vocabulary the DSL stores (``PlatformConstraintDef``):
    ## ``cpu`` / ``os`` are ``"any"`` or a family / OS token. Encoded from
    ## v35.
    cpu*: string
    os*: string

  InterfaceToolUse* = object
    rawConstraint*: string
    packageSelector*: string
    executableName*: string
    policyPath*: seq[string]
    depKind*: string
      ## Same role as PackageUseDef: target (also legacy empty), native, runtime.
    nixProvisioning*: seq[InterfaceNixProvisioning]
    tarballProvisioning*: seq[InterfaceTarballProvisioning]
    scoopProvisioning*: seq[InterfaceScoopProvisioning]
    environmentPrefixProvisioning*: seq[InterfaceEnvironmentPrefixProvisioning]
      ## v30. See ``InterfaceEnvironmentPrefixProvisioning``.
    platformsDeclared*: bool
      ## v35: the used package wrote an explicit ``platforms:`` block
      ## (``PackageDef.platformsDeclared``). ``false`` -- every v<35 artifact,
      ## and every package that declares none -- resolves exactly as before:
      ## the declared-platforms gate keys off this flag, never off an empty
      ## ``declaredPlatforms``.
    declaredPlatforms*: seq[InterfaceDeclaredPlatform]
      ## v35: the declared coordinates, in source order. A recipe's ``uses:``
      ## applies the same gate a home profile's reference does
      ## (Provisioning-Contributions.md §"Profile Package References" →
      ## Selection, step 1), so the declaration travels with the use.
    platformsMessage*: string
      ## v35: the author's reason (the declaration's doc comment), quoted by
      ## the refusal.
    location*: SourceLocation
    provisioningPin*: ProvisioningPin
      ## Resolution-time contribution selection; see ``ProvisioningPin``.
      ## NOT encoded, NOT fingerprinted.

  InterfaceProvisioningContribution* = object
    targetPackage*: string
    targetInterfaceFingerprint*: string
    contributor*: string
    developInterface*: bool
    nixProvisioning*: seq[InterfaceNixProvisioning]
    tarballProvisioning*: seq[InterfaceTarballProvisioning]
    scoopProvisioning*: seq[InterfaceScoopProvisioning]
    homebrewProvisioning*: seq[InterfaceHomebrewProvisioning]
      ## Bridge records (v27); never realization candidates.
    location*: SourceLocation
    imported*: bool
      ## M7 deliverable 4 (v29): the record was IMPORTED -- declared by
      ## another project's catalog and carried here only because this
      ## project's compilation registered it -- rather than declared by the
      ## project this artifact describes. Set by
      ## ``markImportedContributions`` at extraction; ``false`` (the default,
      ## and every v<29 artifact) means "this project's own record".
      ##
      ## It decides how the record enters ``interfaceFingerprint``
      ## (Provisioning-Contributions.md, Interface Artifacts: records
      ## "participate in the catalog project's interface fingerprint. They
      ## do not participate in the target package's"): an OWN record enters
      ## in full, exactly as before, so a catalog project's fingerprint --
      ## and ``catalogArtifactIdentity`` -- still moves with its realization
      ## metadata; an IMPORTED record enters only as its coordinate
      ## (package, target interface fingerprint, contributor,
      ## ``developInterface``), so a realization-only change of an imported
      ## contribution does not move the consumer's typecheck identity, while
      ## an interface change of its target still does. The realization
      ## metadata left out is bound by ``importedProvisioningMetadataDigest``
      ## wherever this artifact's realizations are read and cached, and by
      ## the contribution fingerprint for a locked selection.
      ##
      ## NOT an input of ``interfaceContributionRecordDigest``: a record is
      ## the same record in the catalog that declares it and in every
      ## consumer that imports it.

  ProjectInterface* = object
    projectName*: string
    packageName*: string
    defaultToolProvisioning*: string
    publicExecutables*: seq[InterfaceExecutable]
    publicLibraries*: seq[InterfaceLibrary]
    publicResources*: seq[InterfaceResource]
      ## RP4 (Provider-Runtime-Protocol-v1 §5): resource types this
      ## package exposes as typed contracts, lifted from ``resourceType``
      ## declarations. Encoded in the v12 codec AFTER ``publicLibraries``
      ## and BEFORE ``toolUses``; v<12 readers treat it as empty.
    publicServices*: seq[InterfaceService]
      ## Shared-Development-Services L3 (§3): dev-env services this
      ## package exports as typed contracts, lifted from ``service
      ## <name>:`` declarations. Encoded in the v21 codec AFTER
      ## ``publicResources`` and BEFORE ``publicActivities``; v<21
      ## readers treat it as empty.
    publicActivities*: seq[InterfaceActivity]
      ## Shared-Development-Services L3 (§3): dev-env activity
      ## signatures, lifted from the constructor-shaped ``activity
      ## <name>(...)`` declarations. Encoded in the v21 codec AFTER
      ## ``publicServices`` and BEFORE ``toolUses``; v<21 readers treat
      ## it as empty.
    toolUses*: seq[InterfaceToolUse]
    runtimeToolUses*: seq[InterfaceToolUse]
      ## Package-level runtime dependencies retained separately from the
      ## flattened tool-use surface. Cross-repository executable consumers use
      ## this closure to launch the produced binary with its declared tools.
    provisioningContributions*: seq[InterfaceProvisioningContribution]
    pinnedSiblings*: seq[string]
      ## The workspace repositories the recipe's ``pinned:`` block names:
      ## siblings the lock must pin (a CI job clones them at the locked
      ## revision) that the recipe does NOT use as a dependency. They are
      ## repository names, never ``uses:`` selectors, so no consumer builds
      ## against them and lock generation records each as a plain ``deps``
      ## entry without reading its recipe or its dependencies
      ## (Unified-Locking-And-Hooks.md §14.2 item 4). Encoded in the v38
      ## codec AFTER ``provisioningContributions``; v<38 readers' artifacts
      ## decode it empty. In the fingerprint only when non-empty, so no
      ## interface that declares none changes its fingerprint.
    vcsHookAdmissions*: seq[VcsHookAdmissionDef]
      ## The recipe's ``vcsHookAdmission`` clauses: VCS hook
      ## stages whose chained hook ``repro hooks ensure`` runs under a
      ## RunQuota lease. Encoded in the v40 codec AFTER ``pinnedSiblings``;
      ## v<40 artifacts decode it empty. NEVER in the fingerprint: how a
      ## repository's hooks are admitted changes nothing the package builds
      ## or exports, so editing the figures must not re-key anything.
    publicSignatureDependencies*: seq[string]
    location*: SourceLocation
    standardBuildEligible*: bool
      ## True iff the package's DSL body declared no ``build:`` block —
      ## the engine's Tier 2b fast path dispatches such projects to the
      ## pre-built ``repro-standard-provider`` binary, which derives the
      ## graph from language conventions instead of compiling a project-
      ## specific provider. See
      ## ``reprobuild-specs/Standard-Provider-Implementation.milestones.org``
      ## §M2 and ``Provider-Compile-Tiering.md`` §"2b".

  ProjectInterfaceArtifact* = object
    projectInterface*: ProjectInterface
    interfaceFingerprint*: ContentDigest

  ProviderCompileExecutionResult* = object
    exitCode*: int
    output*: string
    killedByCaller*: bool
      ## `runCommand` itself killed the child's process tree (the Windows
      ## compile watchdog: a stalled sink or the overall ceiling). Its
      ## `exitCode` then reads as an ordinary failure, but the child did not
      ## end on its own: whatever it was writing may be half written
      ## (`runNimcacheCompilerCommandHeld`).

  ProviderCompileEdge* = object
    actionSpec*: ActionSpec
    declaredInputs*: seq[string]
    declaredOutputs*: seq[string]
    actionFingerprint*: ContentDigest

  ProviderCompilePlan* = object
    inputSources*: seq[string]
    outputBinaryPath*: string
    compilerCommand*: seq[string]
    compileEdge*: ProviderCompileEdge
    interfaceFingerprint*: ContentDigest
    providerFingerprint*: ContentDigest
    providerArtifactId*: ContentDigest
      ## RP1: the Provider-Runtime-Protocol v1 ``ProviderArtifactId`` — the
      ## content-addressed identity two consumers of the same dependency
      ## version converge on (the sharing key). See
      ## ``computeProviderArtifactId``.
    providerCompileActionKey*: ContentDigest
      ## RP1: the v1 ``ProviderCompileActionKey`` used as the engine edge's
      ## action key. See ``computeProviderCompileActionKey``.
    workDir*: string
    frontendRuntimeIdentity*: string
      ## ``frontendRuntimeIdentity(workDir)`` as this plan computed it: the
      ## digest of every reprobuild library source (~14 MB hashed when no
      ## memo is set). Kept so a derived plan
      ## (``recipeRelativeProviderCompilePlan``) does not hash it again.
    fingerprintInputStamps*: seq[FileStamp]
      ## Stamps of EVERY file whose content feeds ``providerFingerprint``,
      ## captured when the plan was made: the recipe's own source closure plus
      ## the reprobuild library sources ``reproLibSourceFingerprint`` folds in.
      ##
      ## The provider compile is a multi-minute edge run in a child process,
      ## and the child recomputes ``providerFingerprint`` from the state it
      ## sees when it runs. Any of these files being rewritten in between —
      ## which, for the library sources, means anybody editing the reprobuild
      ## checkout while a long build is in flight — makes the child's digest
      ## legitimately differ from the plan's. This snapshot is what lets the
      ## post-execution check tell that apart from a genuinely wrong artifact,
      ## and name the file responsible either way.

  ProviderCompileArtifact* = object
    inputSources*: seq[string]
    outputBinaryPath*: string
    compilerCommand*: seq[string]
    compileEdge*: ProviderCompileEdge
    interfaceFingerprint*: ContentDigest
    providerFingerprint*: ContentDigest
    outputBinaryFingerprint*: ContentDigest
    executionResult*: ProviderCompileExecutionResult

  InterfaceLiftEdge* = object
    ## TI1: the engine build-edge that LIFTS a producer's interface once into
    ## a cached, content-addressed ``ProjectInterfaceArtifact``. Mirrors
    ## ``ProviderCompileEdge`` — a declared-input/-output edge whose action key
    ## is the ``InterfaceLiftActionKey`` (canonical source inputs + compiler
    ## identity + interface format version), so a rebuild with an unchanged
    ## lift input set is a cache HIT (the lift is not re-run per consumer).
    actionSpec*: ActionSpec
    declaredInputs*: seq[string]
    declaredOutputs*: seq[string]
    actionFingerprint*: ContentDigest

  InterfaceLiftPlan* = object
    ## TI1: the plan for a producer's interface-lift edge. Analogous to
    ## ``ProviderCompilePlan``. ``interfaceLiftActionKey`` decides the engine
    ## action-cache HIT/re-run (input-keyed like the RP1
    ## ``ProviderCompileActionKey``); ``interfaceFingerprint`` is the OUTPUT
    ## identity — the hash of the resulting ``ProjectInterface``'s PUBLIC
    ## surface only, which is what re-keys downstream consumers (TI2/TI3).
    modulePath*: string
    resourceModule*: string
    extraPaths*: seq[string]
    artifactPath*: string
    stubPath*: string
    inputSources*: seq[string]
    liftEdge*: InterfaceLiftEdge
    interfaceLiftActionKey*: ContentDigest
    workDir*: string
    scratchDir*: string
      ## Where the lift's temp tree and shared interface nimcache go.
      ## SEPARATE from ``workDir`` on purpose: ``workDir`` names the reprobuild
      ## checkout the extraction compile resolves its libraries and config
      ## against, and for an engine installed from a binary cache that checkout
      ## is a READ-ONLY ``/nix/store`` path. Empty keeps the historical
      ## ``<workDir>/build`` default, which is right only while the engine is
      ## running out of a writable develop checkout. Deliberately NOT part of
      ## ``interfaceLiftActionKey``: it is scratch, so keying on it would make
      ## the same lift a miss in every workspace.

  FileStampKind* = enum
    fskMissing
    fskRegular
    fskDirectory
    fskOther

  FileStamp* = object
    ## Exported so a caller can be TOLD which file moved under it, not merely
    ## that something did. ``ProviderCompilePlan.fingerprintInputStamps``
    ## carries these across the provider-compile edge so the post-execution
    ## consistency check can name the changed inputs by path, size and mtime.
    path*: string
    kind*: FileStampKind
    sizeBytes*: uint64
    mtimeNs*: uint64

  InterfaceExtractionContext = object
    modulePath: string
    workDir: string
    nimCompiler: string
    libPathFlags: seq[string]
    reproLibFingerprint: string
    sources: seq[string]

  InterfaceExtractionCacheRecord = object
    context: InterfaceExtractionContext
    sourceStamps: seq[FileStamp]
    reproLibStamps: seq[FileStamp]
    inputFingerprint: ContentDigest

  ProviderFreshnessCacheRecord = object
    modulePath: string
    workDir: string
    outputBinaryPath: string
    sourceStamps: seq[FileStamp]
    reproLibStamps: seq[FileStamp]
    outputBinaryStamp: FileStamp
    interfaceFingerprint: ContentDigest
    providerFingerprint: ContentDigest
    reproLibFingerprint: string
    outputBinaryFingerprint: ContentDigest

  InterfaceArtifactWarmStats* = object
    metadataColdReads*: int
    metadataWarmHits*: int
    metadataWarmMisses*: int
    metadataRevalidatedSources*: int
    metadataRevalidatedReproLibs*: int
    artifactColdReads*: int
    artifactWarmHits*: int
    artifactWarmMisses*: int

  WarmInterfaceExtractionCacheRecord = object
    evidence: FileStamp
    record: InterfaceExtractionCacheRecord

  WarmProjectInterfaceArtifact = object
    evidence: FileStamp
    artifact: ProjectInterfaceArtifact

# ---------------------------------------------------------------------------
# THE WIRE ORDINALS OF EVERY ENUM THIS LIBRARY WRITES, ASSERTED ABSOLUTELY.
#
# Nine enums have `ord(x)` written into bytes this library persists. Each
# one's number is therefore part of a persisted comparison, and a mid-enum
# insertion silently renumbers every later member: an artifact written
# yesterday decodes today as a DIFFERENT value, with no error at either
# end, for a reason unrelated to any interface having changed.
#
# WHY ABSOLUTE AND NOT RELATIVE, measured rather than argued. The block
# this replaces asserted CROSS-ENUM PARITY -- `ord(issWorkspace) ==
# ord(sscWorkspace)` and three more like it. Parity is satisfiable by the
# very edit it exists to catch: inserting a member at the SAME index in
# both `InterfaceServiceScope` here and `ServiceScope` in
# `repro_project_dsl` compiles clean and runs clean, while
# `ord(issWorkspace)` moves 1 -> 2, envelope byte 84 goes 0x01 -> 0x02,
# all 32 fingerprint bytes change, and the decode guard -- an upper bound,
# which pins no position -- still accepts the frame. A guard a change can
# satisfy while making the change it guards against is worse than no
# guard, because it reads as coverage. `ServiceScope` living in another
# library is what makes that edit natural rather than contrived, so the
# pins for the DSL's two enums are HERE, in the consumer that turns their
# ordinals into bytes, where a two-library edit cannot step around them.
#
# WHY A `static:` AND NOT A TEST. A test has to be remembered, enrolled
# and run; this is a compile error in the file that does the writing, and
# the message NAMES THE MEMBER THAT MOVED. The shape is taken from
# `repro_resources/service_attach.nim`'s `ServiceMemberKind` block, which
# is the only absolute pin of this class that existed before -- and which
# covers a per-service digest on a DIFFERENT wire, so it protected none of
# the nine below.
#
# AN UPPER BOUND IS NOT A POSITION. Eight of the nine decoders guard with
# `if kind > byte(ord(<last member>)): fail`. That refuses an out-of-range
# byte and says nothing about which value a given byte means, which is the
# property a persisted ordinal needs.
#
# THE CARDINALITY ASSERTIONS ARE WHAT MAKE THIS COMPLETE. Without one,
# APPENDING a member -- the safe operation -- would be invisible here, and
# nobody would be prompted to confirm it went at the end. Adding a value
# to any of these enums is meant to require editing this block.
# ---------------------------------------------------------------------------
static:
  # 1. `HashAlgorithm` -- declared in `repro_hash`, ANOTHER LIBRARY.
  #    Written at the head of every `ContentDigest`, so it is on the RBSZ
  #    envelope for both envelope kinds AND in both local cache records.
  doAssert ord(haBlake3_256) == 0, "HashAlgorithm: haBlake3_256 moved"
  doAssert ord(haGxHash64) == 1, "HashAlgorithm: haGxHash64 moved"
  doAssert ord(haXxh3_64) == 2, "HashAlgorithm: haXxh3_64 moved"
  doAssert ord(high(HashAlgorithm)) == 2,
    "HashAlgorithm grew or shrank: ContentDigest writes ord(algorithm) " &
    "into the interface envelope -- confirm the new value was APPENDED, " &
    "then update this assertion"

  # 2. `HashDomain` -- also `repro_hash`, also every `ContentDigest`.
  doAssert ord(hdCasContent) == 0, "HashDomain: hdCasContent moved"
  doAssert ord(hdActionFingerprint) == 1,
    "HashDomain: hdActionFingerprint moved"
  doAssert ord(hdLocalInvalidation) == 2,
    "HashDomain: hdLocalInvalidation moved"
  doAssert ord(hdMetadataEnvelope) == 3,
    "HashDomain: hdMetadataEnvelope moved"
  doAssert ord(high(HashDomain)) == 3,
    "HashDomain grew or shrank: ContentDigest writes ord(domain) into " &
    "the interface envelope -- confirm the new value was APPENDED, then " &
    "update this assertion"

  # 3. `InterfaceParamKind` -- this file; one byte per lifted parameter,
  #    on the envelope and in the fingerprint payload.
  doAssert ord(ipkPositional) == 0, "InterfaceParamKind: ipkPositional moved"
  doAssert ord(ipkFlag) == 1, "InterfaceParamKind: ipkFlag moved"
  doAssert ord(high(InterfaceParamKind)) == 1,
    "InterfaceParamKind grew or shrank: confirm the new value was " &
    "APPENDED (the param encoder writes ord(kind)), then update this " &
    "assertion"

  # 4. `LibraryKind` -- declared in `repro_project_dsl`, ANOTHER LIBRARY,
  #    and used by `InterfaceLibrary.kind` directly rather than mirrored,
  #    so there is not even a parity assert to lean on.
  doAssert ord(lkStatic) == 0, "LibraryKind: lkStatic moved"
  doAssert ord(lkShared) == 1, "LibraryKind: lkShared moved"
  doAssert ord(lkBoth) == 2, "LibraryKind: lkBoth moved"
  doAssert ord(lkHeaderOnly) == 3, "LibraryKind: lkHeaderOnly moved"
  doAssert ord(high(LibraryKind)) == 3,
    "LibraryKind grew or shrank: the interface envelope writes " &
    "ord(lib.kind) -- confirm the new value was APPENDED, then update " &
    "this assertion"

  # 5. `InterfaceResourceDeterminism` -- this file. Its doc comment says
  #    "Ordinals MUST stay aligned with ResourceDeterminism (rdStrong=0
  #    ... rdVolatile=3)". Until this block that was enforced only by a
  #    runtime `check` in `t_rp4_resource_type_macro.nim`, which is a test
  #    rather than a guarantee.
  doAssert ord(irdStrong) == 0,
    "InterfaceResourceDeterminism: irdStrong moved"
  doAssert ord(irdWeak) == 1, "InterfaceResourceDeterminism: irdWeak moved"
  doAssert ord(irdHostBound) == 2,
    "InterfaceResourceDeterminism: irdHostBound moved"
  doAssert ord(irdVolatile) == 3,
    "InterfaceResourceDeterminism: irdVolatile moved"
  doAssert ord(high(InterfaceResourceDeterminism)) == 3,
    "InterfaceResourceDeterminism grew or shrank: the resource encoder " &
    "writes ord(determinism) -- confirm the new value was APPENDED, then " &
    "update this assertion"

  # 6. `InterfaceServiceIdentityMode` (this file) and the DSL's
  #    `ServiceIdentityKind` (`repro_project_dsl`), which
  #    `toProjectInterface` casts across BY ORDINAL. Both sides pinned
  #    absolutely: a `stable` service lifted as `derived` is the state
  #    Shared-Development-Services.md 4.2 says forks a developer's
  #    database, and parity alone did not rule it out.
  doAssert ord(isimDerived) == 0,
    "InterfaceServiceIdentityMode: isimDerived moved"
  doAssert ord(isimStable) == 1,
    "InterfaceServiceIdentityMode: isimStable moved"
  doAssert ord(high(InterfaceServiceIdentityMode)) == 1,
    "InterfaceServiceIdentityMode grew or shrank: confirm the new value " &
    "was APPENDED, then update this assertion"
  doAssert ord(sikDerived) == 0,
    "ServiceIdentityKind: sikDerived moved -- repro_project_dsl changed " &
    "under the ordinal cast in toProjectInterface"
  doAssert ord(sikStable) == 1,
    "ServiceIdentityKind: sikStable moved -- repro_project_dsl changed " &
    "under the ordinal cast in toProjectInterface"
  doAssert ord(high(ServiceIdentityKind)) == 1,
    "ServiceIdentityKind grew or shrank in repro_project_dsl: confirm " &
    "the new value was APPENDED and add its mirror to " &
    "InterfaceServiceIdentityMode, then update this assertion"
  # The parity assertions are KEPT as well, and are now the weaker half.
  # They catch a one-sided RENAME-and-reorder that both absolute sets
  # would also catch, and they state the coupling in one line for a
  # reader. They are not load-bearing on their own.
  doAssert ord(isimDerived) == ord(sikDerived),
    "InterfaceServiceIdentityMode/ServiceIdentityKind drift: derived"
  doAssert ord(isimStable) == ord(sikStable),
    "InterfaceServiceIdentityMode/ServiceIdentityKind drift: stable"
  doAssert ord(high(InterfaceServiceIdentityMode)) ==
      ord(high(ServiceIdentityKind)),
    "InterfaceServiceIdentityMode/ServiceIdentityKind cardinality drift"

  # 7. `InterfaceServiceScope` (this file) and the DSL's `ServiceScope`
  #    (`repro_project_dsl`). This is the pair the same-index mutation
  #    defeated.
  doAssert ord(issProject) == 0, "InterfaceServiceScope: issProject moved"
  doAssert ord(issWorkspace) == 1,
    "InterfaceServiceScope: issWorkspace moved"
  doAssert ord(issUser) == 2, "InterfaceServiceScope: issUser moved"
  doAssert ord(issSystem) == 3, "InterfaceServiceScope: issSystem moved"
  doAssert ord(high(InterfaceServiceScope)) == 3,
    "InterfaceServiceScope grew or shrank: confirm the new value was " &
    "APPENDED, then update this assertion"
  doAssert ord(sscProject) == 0,
    "ServiceScope: sscProject moved -- repro_project_dsl changed under " &
    "the ordinal cast in toProjectInterface"
  doAssert ord(sscWorkspace) == 1,
    "ServiceScope: sscWorkspace moved -- repro_project_dsl changed " &
    "under the ordinal cast in toProjectInterface"
  doAssert ord(sscUser) == 2,
    "ServiceScope: sscUser moved -- repro_project_dsl changed under the " &
    "ordinal cast in toProjectInterface"
  doAssert ord(sscSystem) == 3,
    "ServiceScope: sscSystem moved -- repro_project_dsl changed under " &
    "the ordinal cast in toProjectInterface"
  doAssert ord(high(ServiceScope)) == 3,
    "ServiceScope grew or shrank in repro_project_dsl: confirm the new " &
    "value was APPENDED and add its mirror to InterfaceServiceScope, " &
    "then update this assertion"
  doAssert ord(issProject) == ord(sscProject),
    "InterfaceServiceScope/ServiceScope drift: project"
  doAssert ord(issWorkspace) == ord(sscWorkspace),
    "InterfaceServiceScope/ServiceScope drift: workspace"
  doAssert ord(issUser) == ord(sscUser),
    "InterfaceServiceScope/ServiceScope drift: user"
  doAssert ord(issSystem) == ord(sscSystem),
    "InterfaceServiceScope/ServiceScope drift: system"
  doAssert ord(high(InterfaceServiceScope)) == ord(high(ServiceScope)),
    "InterfaceServiceScope/ServiceScope cardinality drift"

  # 8. `InterfaceEnvelopeKind` -- this file, and the WEAKEST of the nine
  #    before this block: its ordinal becomes the envelope TYPE ID
  #    (`ord(kind) + 101`), and both decoders compare against
  #    `ord(<member>) + 101` -- the same expression on both sides, so the
  #    comparison is self-referential and refuses nothing. Swapping the
  #    two members makes every artifact on disk decode as the other kind,
  #    silently. The type ids are pinned too, because the `+ 101` offset
  #    is itself part of the wire.
  doAssert ord(iekProjectInterface) == 0,
    "InterfaceEnvelopeKind: iekProjectInterface moved -- its ordinal is " &
    "envelope type id 101 and both decoders derive their expected id " &
    "from this same ord(), so nothing else would have failed"
  doAssert ord(iekProviderCompile) == 1,
    "InterfaceEnvelopeKind: iekProviderCompile moved -- its ordinal is " &
    "envelope type id 102 and both decoders derive their expected id " &
    "from this same ord(), so nothing else would have failed"
  doAssert ord(high(InterfaceEnvelopeKind)) == 1,
    "InterfaceEnvelopeKind grew or shrank: a third envelope kind needs " &
    "a type id of its own and a decoder -- confirm, then update this " &
    "assertion"
  doAssert uint16(ord(iekProjectInterface) + 101) == 101'u16,
    "project-interface envelope type id moved off 101"
  doAssert uint16(ord(iekProviderCompile) + 101) == 102'u16,
    "provider-compile envelope type id moved off 102"

  # 9. `FileStampKind` -- this file. ON A DIFFERENT WIRE, and that is
  #    stated rather than glossed: `writeFileStamp` is called only from
  #    `encodeInterfaceExtractionCacheRecord` and
  #    `encodeProviderFreshnessCacheRecord`, which carry their own magic
  #    and no RBSZ header. A renumbering there costs a cache miss, not a
  #    misread artifact -- a smaller blast radius than the eight above,
  #    and pinned on the same terms because the cost of the pin is one
  #    line and the cost of finding it the other way is a silent
  #    tree-wide recompile.
  doAssert ord(fskMissing) == 0, "FileStampKind: fskMissing moved"
  doAssert ord(fskRegular) == 1, "FileStampKind: fskRegular moved"
  doAssert ord(fskDirectory) == 2, "FileStampKind: fskDirectory moved"
  doAssert ord(fskOther) == 3, "FileStampKind: fskOther moved"
  doAssert ord(high(FileStampKind)) == 3,
    "FileStampKind grew or shrank: the two local cache records write " &
    "ord(stamp.kind) -- confirm the new value was APPENDED, then update " &
    "this assertion"

# ``InterfaceTarballProvisioning.gemBuildUses`` makes ``InterfaceToolUse`` and
# ``InterfaceTarballProvisioning`` mutually recursive. The compiler cannot
# prove the generic, structural ``==`` side-effect free over a recursive type,
# so ``func`` callers (``provisioning_pins.sameEntries``) would stop
# compiling. These are that same field-by-field comparison, declared
# side-effect free, which it is.
proc `==`*(a, b: InterfaceToolUse): bool {.noSideEffect.}

proc `==`*(a, b: InterfaceTarballProvisioning): bool {.noSideEffect.} =
  {.cast(noSideEffect).}:
    for left, right in fields(a, b):
      if left != right:
        return false
  true

proc `==`*(a, b: InterfaceToolUse): bool {.noSideEffect.} =
  {.cast(noSideEffect).}:
    for left, right in fields(a, b):
      if left != right:
        return false
  true

const
  EnvelopeMagic = [byte(ord('R')), byte(ord('B')), byte(ord('S')), byte(ord('Z'))]
  EnvelopeVersion = 40'u16
    ## v40 (current): ``ProjectInterface`` retains ``vcsHookAdmissions``
    ##                (the figures ``repro hooks ensure`` bakes into a
    ##                heavy hook stage's dispatcher): a ``u32`` count
    ##                and, per clause, the stage, ``u32`` min and preferred
    ##                slots, ``u32`` expected MiB and the lane, after
    ##                ``pinnedSiblings``. v39 and older payloads decode it
    ##                empty. It is never part of the fingerprint, so no
    ##                fingerprint or key moves.
    ## v39: ``InterfaceLibrary`` retains ``sourceGitlinks``
    ##                (Cross-Repo-Source-Consumption §4.2a.2a), a ``u32``
    ##                count plus one string per required gitlink path,
    ##                appended after the row's ``location``. v38 and older
    ##                payloads decode it empty. The requirement is mandatory
    ##                source semantics, so the version is the refusal: a v38
    ##                reader rejects every v39 envelope, and a nonempty
    ##                declaration is never encoded at v<39 (``writeLibrary``
    ##                raises) where it would be dropped. The fingerprint
    ##                projection writes the block only when it is non-empty,
    ##                so no fingerprint of a library declaring none moves.
    ## v38: ``ProjectInterface`` retains ``pinnedSiblings`` (the
    ##                recipe's ``pinned:`` block, Unified-Locking-And-Hooks.md
    ##                §14.2 item 4), a string list after
    ##                ``provisioningContributions``. v37 and older payloads
    ##                decode it empty, which is what every recipe declared.
    ##                The fingerprint projection writes it, under its own
    ##                tag, only when non-empty, so no fingerprint or key
    ##                hashed from an interface that pins nothing moves. An
    ##                engine that reads up to v37 refuses a v38 envelope
    ##                with the "engine older than the envelope" refusal
    ##                (``unsupportedInterfaceEnvelopeMessage``), as it does
    ##                for every newer envelope.
    ## v37: ``TarballArchiveDetail`` retains
    ##                ``elfRuntimePackage`` (the package whose realized
    ##                prefix carries the loader and C library an archive
    ##                with none of its own is relocated onto) and
    ##                ``executableExtraAliases`` (further names the realized
    ##                executable is copied under), after
    ##                ``gccSpecDefaults``. v36 and older payloads decode them
    ##                empty: relocation within the archive's own prefix and
    ##                one alias at most, which is what every record was
    ##                before. The fingerprint projection writes the block
    ##                only when a field is non-empty, so no fingerprint
    ##                hashed from a record that declares neither moves.
    ## v36: ``InterfaceTarballProvisioning`` retains its gem-closure
    ##                step (``gemClosure``, the inlined ``gemEntries``, the
    ##                ``gemBuildUses`` tool uses resolved at the lift,
    ##                ``gemBuildArgs`` and ``gemSubstitutions``), after
    ##                ``closureEntries``. v35 and older payloads decode a
    ##                record with no gem step, which is what every record
    ##                was. The fingerprint projection writes the block only
    ##                for a record that declares a gem step, so no
    ##                fingerprint or key hashed from any other record moves.
    ## v35: ``InterfaceToolUse`` retains the used package's
    ##                declared ``platforms:`` (``platformsDeclared``,
    ##                ``declaredPlatforms``, ``platformsMessage``), after
    ##                the environment-prefix block, so a recipe's ``uses:``
    ##                applies the declared-platforms gate (PMC-1) as a home
    ##                profile's reference does (reprobuild-pm issue
    ##                2026-10-13-uses-acquisition-skips-the-declared-
    ##                platforms-gate). v34 and older payloads decode it
    ##                undeclared, which is what every use was before. The
    ##                fingerprint projection writes the block only for a
    ##                use whose package declares platforms, so no
    ##                fingerprint or key hashed from an undeclared use moves,
    ##                and leaves out ``platformsMessage`` (prose).
    ## v34: ``InterfaceTarballProvisioning`` retains
    ##                ``closureEntries``, the PARSED content of the
    ##                ``closureManifest`` file (path, sha256, url,
    ##                archiveType, stripComponents per archive), after
    ##                ``detail``. The publisher inlines them so a consumer
    ##                that reads only a catalog's ``published-interfaces/``
    ##                can realize a package with a dependency closure
    ##                without the file, which it does not have
    ##                (Federated-Catalog-Imports.md § Home profiles,
    ##                decided 2026-11-17, option 1). v33 and older
    ##                payloads decode them empty. They bind into every
    ##                fingerprint that binds the record, so a changed
    ##                closure moves the interface fingerprint, the realization
    ##                digest and the contribution fingerprint (``tarballFieldView``
    ##                names it, only when present); the fingerprint projection
    ##                writes the block only when entries exist, so no
    ##                fingerprint hashed from a record without a closure
    ##                moves.
    ## v33: ``TarballArchiveDetail`` retains the ELF relocation of
    ##                a dynamically linked archive (``elfInterpreter``,
    ##                ``elfRunpath``, ``elfPatchDirs``, ``gccLinkSpecs``,
    ##                ``gccSpecDefaults``),
    ##                after ``installerApp``. v32 and older payloads decode
    ##                them empty: an archive realized as shipped, which is
    ##                what every archive was before. The fingerprint
    ##                projection writes the block only when a field is
    ##                non-empty, so no fingerprint or key hashed from one
    ##                moves for a record that declares none.
    ## v32: ``InterfaceNixProvisioning`` retains ``version``, the
    ##                release a ``nixPackage`` record declares, a string
    ##                after ``lockIdentity``. v31 and older payloads decode
    ##                with it empty, a record that names no release, which is
    ##                what every record was before. The fingerprint
    ##                projection writes it only when non-empty, so no
    ##                fingerprint or key hashed from one moves for a record
    ##                that declares none.
    ## v31: the wire payload is v30's. The fingerprint projection
    ##                of a tool use carries no environment-prefix block at
    ##                all, so every interface fingerprint -- and every key
    ##                hashed from one, the tool-identity cache key among
    ##                them -- is the one v29 computed. The realization digest
    ##                appends the block only when non-empty, so a use without
    ##                an arm keeps that digest too.
    ## v30: ``InterfaceToolUse`` retains ``environmentPrefixProvisioning``
    ##                (Package-Model.md §"Environment-provided library
    ##                prefixes"), a count and its records after
    ##                ``scoopProvisioning``. Its fingerprint projection writes
    ##                a zero count for that block in every tool use, so a v30
    ##                fingerprint differs from v29's for any interface with a
    ##                tool use; a v30 envelope is verified against that
    ##                projection.
    ## v29: retains ``InterfaceProvisioningContribution.imported``
    ##                (one byte after ``developInterface``; ReproOS M7
    ##                deliverable 4). Introduced as "v18" on the campaign
    ##                line, it was renumbered at the landing on ``agents``
    ##                above everything ``agents`` had published (v18-v28),
    ##                for the reason the v23 note gives. v28 and older
    ##                payloads decode every record as the project's own,
    ##                which is what their stored fingerprint was computed
    ##                over. The fingerprint projection of an OWN record is
    ##                unchanged, so every artifact without an imported
    ##                record keeps its v28 ``interfaceFingerprint`` to the
    ##                byte.
    ## v28: ``TarballArchiveDetail`` also retains
    ##                ``installerApp``, the installer application of a macOS
    ##                ``installer-silent`` record (Store-And-Installation-
    ##                Layout.md § Installer applications), encoded after
    ##                ``teamId``. v27 and older payloads decode with it
    ##                empty, which is a record that names no installer
    ##                application. (Developed as v23 against an older tip
    ##                and renumbered above v27 before it was published, for
    ##                the reason the v23 note gives.)
    ## v27: a provisioning contribution also carries its Homebrew
    ##                bridge records (``homebrewProvisioning``: kind, token,
    ##                tap; GM5b), encoded after its Scoop records, inside
    ##                the v13 contribution block. v26 and older payloads
    ##                decode with none. They are bridge records for
    ##                consumers outside Reprobuild and are never merged
    ##                into a tool use, so the tool-use encoding is
    ##                unchanged. (Developed as v23 against an older tip
    ##                and renumbered above the services lane before it was
    ##                published, for the reason the v23 note gives.)
    ## v26: Shared-Development-Services D-SS11 (§4.6) retains
    ##                the CONTRIBUTION POINTS each ``publicServices`` row
    ##                converges -- ``contributionPoints``, a counted
    ##                string list appended after ``compatibilityMajor``
    ##                at the row's tail. §4.6 requires the owner's lifted
    ##                interface to carry them, because that is what makes
    ##                a consumer's misspelled contribution a compile
    ##                error in the CONSUMER's recipe rather than a
    ##                contribution that reaches an instance which ignores
    ##                it. An empty list is a service that converges none,
    ##                which is what every pre-v26 row decodes to.
    ## v25:           Shared-Development-Services L6 (§4.3) retains the
    ##                DECLARED MAJOR COMPATIBILITY FIELD on each
    ##                ``publicServices`` row — ``compatibilityMajor``, a
    ##                u32 appended after ``scope`` at the row's tail. The
    ##                SECOND planned use of the extension route L3 left
    ##                behind, taken the same way v24 took it: a field
    ##                plus one version-gated block, appended rather than
    ##                inserted, so a v24 row keeps decoding byte for
    ##                byte and decodes to ``0`` — the undeclared major,
    ##                which compares equal to every definition that
    ##                declares none. See
    ##                ``InterfaceService.compatibilityMajor`` for why 0
    ##                and not 1.
    ##
    ##                The major is SIGNATURE, so it is inside the
    ##                fingerprint projection: a consumer must recompile
    ##                when the generation of the interface it would
    ##                attach to changes. §4.3's refusal is decided on
    ##                this field BEFORE the fingerprint is compared,
    ##                which is why the field has to be retained
    ##                separately rather than merely folded into the
    ##                digest.
    ## v24:           Shared-Development-Services L4 (§4.1 / §4.2) retains
    ##                the DECLARED INSTANCE IDENTITY AND SCOPE on each
    ##                ``publicServices`` row — ``identityMode``
    ##                (``derived`` | ``stable``), ``identityStableId`` and
    ##                ``scope`` (``project`` | ``workspace`` | ``user`` |
    ##                ``system``). This is the first PLANNED use of the
    ##                extension route L3 left behind ("add a field plus
    ##                one version-gated block"), and it is taken exactly
    ##                as described: the three values are appended to the
    ##                tail of the existing service row rather than given a
    ##                block of their own, because the row is already
    ##                length-free and positional. v23 payloads decode with
    ##                ``isimDerived`` / ``""`` / ``issProject``, which are
    ##                §4's own defaults, so a v23 artifact describes the
    ##                same behaviour under the v24 reader.
    ##
    ##                Identity and scope are SIGNATURE, so they are inside
    ##                the fingerprint projection: a consumer resolving a
    ##                shared service has to recompile when the instance it
    ##                would attach to stops being keyed the way it
    ##                compiled against. A producer editing the service's
    ##                ``args`` still re-lifts to the same digest.
    ## v23:           Shared-Development-Services L3 (§3) adds
    ##                ``ProjectInterface.publicServices`` and
    ##                ``ProjectInterface.publicActivities`` — dev-env
    ##                services and activity signatures lifted from
    ##                ``service <name>:`` / ``activity <name>(...)``
    ##                declarations, so a consuming recipe compiles
    ##                against ``<dep>.<service>`` as a typed symbol.
    ##                Encoded as a ``u32`` count + per-entry rows
    ##                appended to the interface payload AFTER the
    ##                ``publicResources`` block and BEFORE the
    ##                ``toolUses`` block, services first and activities
    ##                second, matching the source field order. v22
    ##                readers reject v23 envelopes (the ``version >
    ##                EnvelopeVersion`` check); v23 readers accept v<23
    ##                by treating both seqs as empty
    ##                (``decodeInterfacePayload`` gates the reads on
    ##                ``version >= 23``), mirroring the v11→v12
    ##                ``publicResources`` precedent.
    ##
    ##                The rows carry each export's SIGNATURE only — name,
    ##                handle type, typed parameters, ``config:`` keys with
    ##                their defaults — and no part of a service's
    ##                implementation. That is what makes the fingerprint
    ##                discriminating rather than a hammer: a producer
    ##                editing a service's ``args`` re-lifts to the same
    ##                digest and does not invalidate its consumers.
    ##
    ##                NOTE ON THE NUMBERING, AND WHY IT MOVED. This block
    ##                and the three above it were developed on the
    ##                shared-development-services branch at v21-v24,
    ##                while ``agents`` INDEPENDENTLY published v21
    ##                (``TarballArchiveDetail``) and v22 (the macOS
    ##                application fields) — the two entries below. Both
    ##                sides had consumed 21 and 22 for different
    ##                features. On merging, OUR four blocks were
    ##                renumbered UP to v23-v26 and the published side's
    ##                two kept their meanings, because v21/v22 artifacts
    ##                written by ``agents`` already exist in other
    ##                workspaces and in CI caches: renumbering the
    ##                published side would silently MISREAD them, while
    ##                our numbers were published only on an unmerged
    ##                branch. Had both gates fired at 21/22 an
    ##                upstream-written envelope would have been decoded as
    ##                also carrying our blocks, desynchronizing the byte
    ##                stream with no error raised.
    ##                ``tests/t_envelope_versions_do_not_collide.nim`` is
    ##                the measurement that it does not.
    ## v22:           ``TarballArchiveDetail`` also retains the macOS
    ##                application fields ``appBundle``, ``bundleId`` and
    ##                ``teamId`` (GM4c), encoded after ``cpuFeatures``. v21
    ##                payloads decode with them empty, which is a record
    ##                that delivers no application bundle.
    ## v21:           retains ``detail`` (``TarballArchiveDetail``) on
    ##                tarball provisioning — the archive-realization metadata
    ##                the retired ``VersionedProvisioning`` catalog records
    ##                held (GM4b). Encoded after ``os``, before ``location``.
    ##                v20 payloads decode with an empty detail.
    ## v20:           retains ``closureManifest`` on tarball provisioning —
    ##                the committed list of additional archives realize
    ##                unpacks into the prefix. v19 payloads decode with it
    ##                empty, which is the prior behaviour of a prefix being
    ##                exactly one archive.
    ## v19: retains ``launcher`` on tarball provisioning — the
    ##                interpreter realize runs a script payload through. v18
    ##                payloads decode with it empty, which is the prior
    ##                behaviour of treating every declared path as a program.
    ## v18: retains ``nonRedistributable`` on tarball provisioning
    ##                — the entries a realize must never publish to a
    ##                shared cache. v17 payloads decode with it false, which
    ##                is the prior behaviour of publishing everything.
    ## v17: retains ``prunePaths`` on tarball provisioning — the
    ##                prefix-relative paths realize drops after extraction.
    ##                v16 payloads decode with an empty list, which is the
    ##                pre-pruning behaviour of keeping the archive whole.
    ## v16: retains ``executableAlias`` on tarball provisioning.
    ## v15: retains dependency roles on InterfaceToolUse. Older
    ##      payloads decode with the legacy empty/target role.
    ## v14: retains package runtime dependencies in
    ##                ``ProjectInterface.runtimeToolUses``. The block follows
    ##                ``toolUses`` and precedes provisioning contributions.
    ## v13: adds fingerprint-bound provisioning contributions and
    ##                contributor identity on Nix/tarball/Scoop records. The
    ##                contribution block follows ``toolUses``. Provisioning
    ##                payloads remain serialized but are omitted from the
    ##                target project's semantic fingerprint, so realization
    ##                amendments do not masquerade as public API changes.
    ## v12: RP4 (Provider-Runtime-Protocol-v1 §5) adds
    ##                ``ProjectInterface.publicResources`` — resource
    ##                types lifted from ``resourceType`` declarations.
    ##                Encoded as a ``u32`` count + per-entry
    ##                ``InterfaceResource`` rows appended to the interface
    ##                payload AFTER the ``publicLibraries`` block and
    ##                BEFORE the ``toolUses`` block, matching the source
    ##                field order. v11 readers reject v12 envelopes (the
    ##                ``version > EnvelopeVersion`` check); v12 readers
    ##                accept v<12 by treating ``publicResources`` as an
    ##                empty seq (``decodeInterfacePayload`` gates the read
    ##                on ``version >= 12``), mirroring the v8→v9
    ##                ``publicLibraries`` precedent.
    ## v11: Cross-Repo-Source-Consumption SC-11 (§4.2a.4) adds
    ##                ``InterfaceLibrary.exportedPath`` — the producer-relative
    ##                Nim library source root threaded onto a consumer's
    ##                ``nim c --path:``. Encoded as one string appended AFTER
    ##                ``kind`` and BEFORE ``location`` in ``writeLibrary``. v10
    ##                (and earlier) payloads decode with an empty
    ##                ``exportedPath`` ( = convention default ``"src"``), so
    ##                existing producers round-trip unchanged; ``readLibrary``
    ##                gates the read on ``version >= 11``.
    ## v10: adds ``InterfaceTarballProvisioning.cpu`` /
    ##                ``InterfaceTarballProvisioning.os`` per-platform
    ##                target fields. Encoded as two strings appended
    ##                AFTER ``lockIdentity`` and BEFORE ``location`` in
    ##                ``writeTarballProvisioning``. v9 payloads decode
    ##                with empty cpu/os strings ( = "any" semantics).
    ## v9: adds ``ProjectInterface.publicLibraries`` — the M12
    ##               DSL ``library`` member enumerates here. Encoded as a
    ##               ``u32`` count + per-entry ``InterfaceLibrary`` rows
    ##               appended to the interface payload BEFORE the
    ##               ``toolUses`` block. v8 readers reject v9 envelopes
    ##               (the version > EnvelopeVersion check below). v9
    ##               readers accept v8 by treating ``publicLibraries`` as
    ##               an empty seq — see ``decodeInterfacePayload``.
    ## v8: adds ``ProjectInterface.standardBuildEligible``, a single byte
    ##     at the tail of the interface payload (outside the fingerprint).
    ##     v7 readers reject v8; v8 readers accept v7 by defaulting the
    ##     flag to false.
  ImportedContributionCoordinatesTag =
    "reprobuild.imported-contribution-coordinates.v1"
    ## Opens the imported-coordinate section of a v29 fingerprint payload.
  ImportedContributionMetadataTag =
    "reprobuild.imported-contribution-metadata.v1"
    ## Domain tag of ``importedProvisioningMetadataDigest``.
  PinnedSiblingsTag = "reprobuild.pinned-siblings.v1"
    ## Opens the pinned-siblings section of a v38 fingerprint payload.
  ToolUseRealizationsTag = "reprobuild.tool-use-realizations.v1"
    ## Domain tag of ``toolUseRealizationDigest``.
  GemBuildToolRealizationsTag = "reprobuild.gem-build-tool-realizations.v1"
    ## Frames the gem steps' build-tool digests inside
    ## ``toolUseRealizationDigest``.
  InterfaceExtractionCacheRecordMagic =
    "reprobuild.interfaceExtractionCache.v2"
  ProviderFreshnessCacheRecordMagic =
    "reprobuild.providerFreshnessCache.v2"

proc interfaceEnvelopeVersion*(): uint16 =
  ## The envelope version THIS BUILD writes and is the newest it reads.
  ##
  ## Exists so that a test which needs to be relative to the current
  ## version has a name to be relative to. Before it, every such probe
  ## hard-coded a byte, and the pin had to be hand-edited on every bump
  ## -- v22 -> v23 -> v24 in one campaign, each time silently wrong
  ## first and found by a sweep afterwards rather than by a compiler.
  EnvelopeVersion

proc firstUnknownInterfaceEnvelopeVersion*(): uint16 =
  ## One past `interfaceEnvelopeVersion()`: the LOWEST version number
  ## this build does not know how to read.
  ##
  ## This is the value a "an unknown version is refused rather than
  ## misread" probe wants, and it is given a name of its own rather than
  ## left as `interfaceEnvelopeVersion() + 1` at each call site so that
  ## the probe's INTENT is in the source. A probe written against the
  ## current version measures the opposite property -- the current
  ## version decodes correctly, and must -- which is precisely the way
  ## the L6 probe failed silently when the envelope moved to 24 while
  ## the probe still poked 24.
  ##
  ## AN ACCESSOR RATHER THAN AN EXPORTED CONSTANT, and the hazard it
  ## avoids is LATENT rather than present-day -- stated precisely,
  ## because an earlier wording of this comment overstated it.
  ## `repro_dev_env_artifacts/codec.nim` has a private const named
  ## EXACTLY `EnvelopeVersion` too, and four modules in this tree import
  ## both libraries (`repro_cli_support.nim`,
  ## `t_w2_dev_env_producer_pin_binding.nim`,
  ## `t_dss11_resolutions_reach_the_dev_env_artifact.nim` and
  ## `tests/integration/t_dev_env_artifact.nim`). Exporting the constant
  ## from both would make the bare name ambiguous in all four AT ANY USE
  ## SITE -- but it breaks no build today, and that was measured:
  ## adding `*` to both consts compiles all four modules clean, because
  ## Nim diagnoses ambiguity at the USE site and none of the four
  ## references the bare name. Force a use site into each and all four
  ## fail identically with `Error: ambiguous identifier:
  ## 'EnvelopeVersion'`. So the accessor buys a trap that is not yet
  ## sprung, not four compile errors avoided. It is also the shape
  ## `repro_domain_types/codec.nim` already uses for the same job
  ## (`envelopeVersion()` / `fixedSchemaMagic()`) over its own private
  ## envelope constants, which is the stronger reason of the two.
  ##
  ## `InterfaceFormatVersion` is NOT a substitute for the first half of
  ## this pair: it is a different CONCEPT that happens to be defined as
  ## the same number (the lift's format identity, so a bump re-keys
  ## every lift). A probe about envelope framing should not be the thing
  ## that breaks if those two ever stop coinciding.
  EnvelopeVersion + 1

# ---------------------------------------------------------------------------
# Engine older than the envelope a recipe's SDK writes (Unified-Locking-And-
# Hooks.md §13.5, "An engine older than the interface envelope", amended
# 2026-11-22).
#
# A recipe is compiled against a reprobuild SDK (a checkout, for reprobuild's
# own recipe the repo being pushed) and the program that compile produces
# writes the interface envelope THAT SDK knows. The engine that then reads it
# may be older: a pre-push gate is anchored to whichever build installed the
# hooks (CLI/hooks.md, "Re-anchoring is explicit"). The decode then fails, and
# it used to say only "unsupported interface envelope version", which the gate
# reported as an unreadable recipe. The failure is about the ENGINE, and the
# only remedy is a newer one, so the message carries both numbers and the
# readers below recognise it by them — the format and its parser live here,
# together, so they cannot drift apart.
# ---------------------------------------------------------------------------

const
  UnsupportedInterfaceEnvelopePhrase* = "unsupported interface envelope version"
    ## The stable head of the decode refusal, kept from before the versions
    ## were added so a reader matching it still matches.
  InterfaceEnvelopeReadsThrough = "this engine reads interface envelope " &
    "versions 1 through "

proc unsupportedInterfaceEnvelopeMessage*(found: uint16): string =
  ## The decode refusal for an envelope whose version this build cannot read:
  ## the version found and the newest this build reads.
  UnsupportedInterfaceEnvelopePhrase & " " & $found & " (" &
    InterfaceEnvelopeReadsThrough & $EnvelopeVersion & ")"

proc leadingNumber(text: string; at: int): int =
  ## The decimal number starting at ``at`` in ``text``, or -1 when none does.
  var i = at
  var value = 0
  while i < text.len and text[i] in {'0' .. '9'} and i - at < 9:
    value = value * 10 + (ord(text[i]) - ord('0'))
    inc i
  if i == at: -1 else: value

type HookAdmissionLaneError* = object of EnvelopeError
  ## The artifact declares a hook admission lane outside
  ## ``HookAdmissionNameChars``. A type of its own, so ``repro hooks ensure``
  ## can tell it from an artifact it cannot read.

type InterfaceEnvelopeSkew* = object
  ## An envelope NEWER than the engine that read it, as reported by
  ## ``unsupportedInterfaceEnvelopeMessage``.
  found*: bool       ## the text carries such a refusal
  written*: int      ## the envelope version the recipe's SDK wrote
  readable*: int     ## the newest version the reading engine accepts

proc interfaceEnvelopeSkewIn*(text: string): InterfaceEnvelopeSkew =
  ## The first envelope-too-new refusal anywhere in ``text`` (a diagnostic may
  ## wrap the extraction's output several times over). A version of 0, or one
  ## the reader does accept, is a malformed envelope rather than a newer one,
  ## and is not reported.
  var at = text.find(UnsupportedInterfaceEnvelopePhrase & " ")
  while at >= 0:
    let numberAt = at + UnsupportedInterfaceEnvelopePhrase.len + 1
    let written = leadingNumber(text, numberAt)
    let throughAt = text.find(InterfaceEnvelopeReadsThrough, numberAt)
    if written > 0 and throughAt >= 0 and throughAt - numberAt < 16:
      let readable = leadingNumber(text,
        throughAt + InterfaceEnvelopeReadsThrough.len)
      if readable > 0 and written > readable:
        return InterfaceEnvelopeSkew(found: true, written: written,
          readable: readable)
    at = text.find(UnsupportedInterfaceEnvelopePhrase & " ", at + 1)

const InterfaceArtifactsSourceInSdk* = "libs" / "repro_interface_artifacts" /
  "src" / "repro_interface_artifacts.nim"
  ## This module's place in a reprobuild source tree: where an SDK declares
  ## the envelope version it writes.

proc sdkWrittenInterfaceEnvelopeVersion*(sdkRoot: string): int =
  ## The ``EnvelopeVersion`` the reprobuild SDK at ``sdkRoot`` declares — the
  ## version a recipe compiled against it writes — read from its copy of this
  ## module's source. 0 when ``sdkRoot`` holds no such source or it declares
  ## no version (an installed SDK, say): unknown, never a guess.
  let path = sdkRoot / InterfaceArtifactsSourceInSdk
  if sdkRoot.len == 0 or not fileExists(extendedPath(path)):
    return 0
  try:
    for line in lines(extendedPath(path)):
      let stripped = line.strip()
      if stripped.startsWith("EnvelopeVersion = "):
        let value = leadingNumber(stripped, "EnvelopeVersion = ".len)
        if value > 0 and stripped.contains("'u16"):
          return value
  except CatchableError:
    return 0

var cachedNimCompilerPath = ""
var processWarmInterfaceMetadata =
  initTable[string, WarmInterfaceExtractionCacheRecord]()
var processWarmInterfaceArtifacts =
  initTable[string, WarmProjectInterfaceArtifact]()
var processWarmInterfaceStats: InterfaceArtifactWarmStats

proc consumeInterfaceArtifactWarmStats*(): InterfaceArtifactWarmStats =
  result = processWarmInterfaceStats
  processWarmInterfaceStats = InterfaceArtifactWarmStats()

proc writeByte(outp: var seq[byte]; value: byte) =
  outp.add(value)

proc readByte(bytes: openArray[byte]; pos: var int): byte =
  if pos >= bytes.len:
    raiseEnvelopeError(eeMalformed, "truncated byte")
  result = bytes[pos]
  inc pos

proc writeStringSeq(outp: var seq[byte]; values: openArray[string]) =
  outp.writeU32Le(uint32(values.len))
  for value in values:
    outp.writeString(value)

proc readStringSeq(bytes: openArray[byte]; pos: var int): seq[string] =
  let count = readElementCount(bytes, pos, 4)
  result = newSeq[string](count)
  for i in 0 ..< count:
    result[i] = readString(bytes, pos)

proc writeExecutionResult(outp: var seq[byte];
                          execution: ProviderCompileExecutionResult) =
  outp.writeU32Le(uint32(max(execution.exitCode, 0)))
  outp.writeString(execution.output)

proc readExecutionResult(bytes: openArray[byte]; pos: var int):
    ProviderCompileExecutionResult =
  ProviderCompileExecutionResult(
    exitCode: int(readU32Le(bytes, pos)),
    output: readString(bytes, pos))

proc writeDigest(outp: var seq[byte]; digest: ContentDigest) =
  outp.writeByte(byte(ord(digest.algorithm)))
  outp.writeByte(byte(ord(digest.domain)))
  outp.add(digest.bytes)

proc readDigest(bytes: openArray[byte]; pos: var int): ContentDigest =
  let algorithm = readByte(bytes, pos)
  let domain = readByte(bytes, pos)
  if algorithm > byte(ord(haXxh3_64)):
    raiseEnvelopeError(eeMalformed, "invalid hash algorithm")
  if domain > byte(ord(hdMetadataEnvelope)):
    raiseEnvelopeError(eeMalformed, "invalid hash domain")
  if pos + 32 > bytes.len:
    raiseEnvelopeError(eeMalformed, "truncated content digest")
  result.algorithm = HashAlgorithm(algorithm)
  result.domain = HashDomain(domain)
  for i in 0 ..< 32:
    result.bytes[i] = bytes[pos + i]
  pos += 32

proc digestHexValue(digest: ContentDigest): DynamicValue =
  cborText(toHex(digest.bytes))

proc stableIdFromDigest(digest: ContentDigest): StableId =
  var raw: array[16, byte]
  for i in 0 ..< raw.len:
    raw[i] = digest.bytes[i]
  stableId(raw)

proc actionFingerprintFor*(declaredInputs, declaredOutputs,
                           compilerCommand: openArray[string];
                           interfaceFingerprint,
                           providerFingerprint: ContentDigest): ContentDigest =
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.providerCompile.v1")
  payload.writeStringSeq(declaredInputs)
  payload.writeStringSeq(declaredOutputs)
  payload.writeStringSeq(compilerCommand)
  payload.writeDigest(interfaceFingerprint)
  payload.writeDigest(providerFingerprint)
  blake3DomainDigest(payload, hdActionFingerprint)

proc providerCompileMetadata(
    declaredInputs, declaredOutputs, compilerCommand: openArray[string];
    interfaceFingerprint, providerFingerprint,
    actionFingerprint: ContentDigest): DynamicValue =
  var inputValues: seq[DynamicValue] = @[]
  for value in declaredInputs:
    inputValues.add(cborText(value))
  var outputValues: seq[DynamicValue] = @[]
  for value in declaredOutputs:
    outputValues.add(cborText(value))
  var commandValues: seq[DynamicValue] = @[]
  for value in compilerCommand:
    commandValues.add(cborText(value))
  cborMap([
    entry("kind", cborText("providerCompile")),
    entry("schema", cborUInt(1)),
    entry("declaredInputs", cborArray(inputValues)),
    entry("declaredOutputs", cborArray(outputValues)),
    entry("command", cborArray(commandValues)),
    entry("interfaceFingerprint", digestHexValue(interfaceFingerprint)),
    entry("providerFingerprint", digestHexValue(providerFingerprint)),
    entry("actionFingerprint", digestHexValue(actionFingerprint))
  ])

proc providerCompileEdge*(inputSources: openArray[string];
                          outputBinaryPath: string;
                          compilerCommand: openArray[string];
                          interfaceFingerprint,
                          providerFingerprint: ContentDigest;
                          workDir = getCurrentDir();
                          knownActionFingerprint = none(ContentDigest)):
    ProviderCompileEdge =
  let declaredInputs = @inputSources
  let declaredOutputs = @[outputBinaryPath]
  let fingerprint =
    if knownActionFingerprint.isSome:
      knownActionFingerprint.get()
    else:
      actionFingerprintFor(declaredInputs, declaredOutputs, compilerCommand,
        interfaceFingerprint, providerFingerprint)
  var processArgs: seq[string] = @[]
  for i in 1 ..< compilerCommand.len:
    processArgs.add(compilerCommand[i])
  let process =
    if compilerCommand.len == 0:
      directProcess(corepaths.normalizedPath("nim"), [],
          corepaths.normalizedPath(workDir))
    else:
      directProcess(
        corepaths.normalizedPath(compilerCommand[0]),
        processArgs,
        corepaths.normalizedPath(workDir))
  ProviderCompileEdge(
    actionSpec: ActionSpec(
      actionId: stableIdFromDigest(fingerprint),
      process: process,
      dependencyPolicy: automaticMonitorGatheringPolicy(),
      metadata: providerCompileMetadata(declaredInputs, declaredOutputs,
        compilerCommand, interfaceFingerprint, providerFingerprint,
        fingerprint)),
    declaredInputs: declaredInputs,
    declaredOutputs: declaredOutputs,
    actionFingerprint: fingerprint)

var
  locationBase {.threadvar.}: string
    ## Non-empty while `writeInterfaceArtifactRecipeRelative` /
    ## `readInterfaceArtifactRebased` run: the recipe directory source
    ## locations are named relative to.
  locationAnchors {.threadvar.}: seq[string]
  locationsRelative {.threadvar.}: bool
  skipFingerprintCheck {.threadvar.}: bool
    ## Set by `readInterfaceArtifactRebased` for its second, rebasing decode
    ## only: rebasing legitimately changes the location-bearing values the
    ## stored digest covers, so that decode is verified by the first one.

proc relocatedPathValue(path: string): string =
  ## A path-valued field that is not a `SourceLocation` (a nix
  ## `expressionFile`, absolutised against the declaring file by the DSL)
  ## as the current codec mode writes or reads it: relative to the recipe
  ## outside the anchors while `writeInterfaceArtifactRecipeRelative` runs,
  ## rebased onto the consulting recipe while `readInterfaceArtifactRebased`
  ## runs, unchanged otherwise. It applies in fingerprint mode too, so the
  ## digest a recipe-relative artifact stores covers the relative form.
  ## Hermetic-Builds-And-Path-Independence.md §"Engine-internal recipe
  ## compiles": what the extraction writes is relocatable.
  if locationBase.len == 0:
    path
  elif locationsRelative:
    relocatableName(path, locationBase, locationAnchors)
  else:
    rebasedName(path, locationBase)

proc writeLocation(outp: var seq[byte]; loc: SourceLocation;
                   forFingerprint = false) =
  ## Serialises a ``SourceLocation``. When ``forFingerprint`` is true the
  ## location is normalised to a fixed sentinel (empty file, line 0) so the
  ## InterfaceFingerprint depends only on the SEMANTIC public contract and is
  ## invariant to WHERE a public decl is written. A private-impl edit that
  ## shifts line numbers (a longer driver body, a comment before a
  ## ``resourceType`` block) must not change the fingerprint. The artifact
  ## round-trip path (``encodeProjectInterfaceArtifact``) keeps
  ## ``forFingerprint = false`` so real locations are preserved for
  ## diagnostics.
  if forFingerprint:
    outp.writeString("")
    outp.writeU32Le(0'u32)
  else:
    let file =
      if locationBase.len > 0 and locationsRelative:
        relocatableName(loc.file, locationBase, locationAnchors)
      else:
        loc.file
    outp.writeString(file)
    outp.writeU32Le(uint32(max(loc.line, 0)))

proc readLocation(bytes: openArray[byte]; pos: var int): SourceLocation =
  let file = readString(bytes, pos)
  SourceLocation(
    file:
      if locationBase.len > 0 and not locationsRelative:
        rebasedName(file, locationBase)
      else:
        file,
    line: int(readU32Le(bytes, pos)))

proc writeParam(outp: var seq[byte]; param: InterfaceParam;
                forFingerprint = false) =
  outp.writeString(param.name)
  outp.writeString(param.nimType)
  outp.writeByte(byte(ord(param.kind)))
  outp.writeU32Le(uint32(param.position))
  outp.writeString(param.alias)
  outp.writeByte(if param.required: 1'u8 else: 0'u8)
  outp.writeLocation(param.location, forFingerprint)

proc readParam(bytes: openArray[byte]; pos: var int): InterfaceParam =
  result.name = readString(bytes, pos)
  result.nimType = readString(bytes, pos)
  let kind = readByte(bytes, pos)
  if kind > byte(ord(ipkFlag)):
    raiseEnvelopeError(eeMalformed, "invalid interface parameter kind")
  result.kind = InterfaceParamKind(kind)
  result.position = int(readU32Le(bytes, pos))
  result.alias = readString(bytes, pos)
  result.required = readByte(bytes, pos) == 1'u8
  result.location = readLocation(bytes, pos)

proc writeCommand(outp: var seq[byte]; cmd: InterfaceCommand;
                  forFingerprint = false) =
  outp.writeString(cmd.name)
  outp.writeString(cmd.providerEntrypointId)
  outp.writeLocation(cmd.location, forFingerprint)
  outp.writeU32Le(uint32(cmd.params.len))
  for param in cmd.params:
    outp.writeParam(param, forFingerprint)

proc readCommand(bytes: openArray[byte]; pos: var int): InterfaceCommand =
  result.name = readString(bytes, pos)
  result.providerEntrypointId = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  let count = readElementCount(bytes, pos, 4)
  result.params = newSeq[InterfaceParam](count)
  for i in 0 ..< count:
    result.params[i] = readParam(bytes, pos)

proc writeExecutable(outp: var seq[byte]; exe: InterfaceExecutable;
                     forFingerprint = false) =
  outp.writeString(exe.exportName)
  outp.writeString(exe.binaryName)
  outp.writeLocation(exe.location, forFingerprint)
  outp.writeU32Le(uint32(exe.commands.len))
  for cmd in exe.commands:
    outp.writeCommand(cmd, forFingerprint)

proc readExecutable(bytes: openArray[byte]; pos: var int): InterfaceExecutable =
  result.exportName = readString(bytes, pos)
  result.binaryName = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  let count = readElementCount(bytes, pos, 4)
  result.commands = newSeq[InterfaceCommand](count)
  for i in 0 ..< count:
    result.commands[i] = readCommand(bytes, pos)

const FirstEnvelopeVersionWithSourceGitlinks = 39'u16
  ## The first envelope version whose library rows carry ``sourceGitlinks``.

proc writeLibrary(outp: var seq[byte]; lib: InterfaceLibrary;
                  version = EnvelopeVersion; forFingerprint = false) =
  outp.writeString(lib.name)
  outp.writeByte(byte(ord(lib.kind)))
  # v11 (SC-11): ``exportedPath`` appended AFTER ``kind`` and BEFORE
  # ``location``; v<11 readers never reach it (gated on ``version >= 11``).
  if version >= 11'u16:
    outp.writeString(lib.exportedPath)
  outp.writeLocation(lib.location, forFingerprint)
  # v39 (§4.2a.2a): ``sourceGitlinks`` at the row's tail. A version that
  # cannot carry a nonempty requirement refuses instead of dropping it: the
  # empty default is for a NEW reader decoding an old payload, never for an
  # old payload standing in for a new mandatory requirement.
  if version < FirstEnvelopeVersionWithSourceGitlinks:
    if lib.sourceGitlinks.len > 0:
      raiseEnvelopeError(eeMalformed, "interface library '" & lib.name &
        "' declares sourceGitlinks, which interface envelope version " &
        $version & " cannot carry (they need version " &
        $FirstEnvelopeVersionWithSourceGitlinks & " or later)")
  elif not forFingerprint or lib.sourceGitlinks.len > 0:
    outp.writeU32Le(uint32(lib.sourceGitlinks.len))
    for req in lib.sourceGitlinks:
      outp.writeString(req.relativePath)

proc readLibrary(bytes: openArray[byte]; pos: var int;
                 version = EnvelopeVersion): InterfaceLibrary =
  result.name = readString(bytes, pos)
  let kind = readByte(bytes, pos)
  if kind > byte(ord(lkHeaderOnly)):
    raiseEnvelopeError(eeMalformed, "invalid interface library kind")
  result.kind = LibraryKind(kind)
  # v11 (SC-11): ``exportedPath``. v<11 envelopes have no such field — leave
  # it empty (the splice seam then applies the ``"src"`` convention default).
  if version >= 11'u16:
    result.exportedPath = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  # v39 (§4.2a.2a). v<39 rows have none: decode the empty default.
  if version >= FirstEnvelopeVersionWithSourceGitlinks:
    let count = readElementCount(bytes, pos, 4)
    result.sourceGitlinks = newSeq[GitlinkSourceRequirement](count)
    for i in 0 ..< count:
      result.sourceGitlinks[i] = GitlinkSourceRequirement(
        relativePath: readString(bytes, pos))

proc writeResource(outp: var seq[byte]; res: InterfaceResource;
                   forFingerprint = false) =
  outp.writeString(res.typeId)
  outp.writeByte(byte(ord(res.determinism)))
  outp.writeString(res.entrypoints.identity)
  outp.writeString(res.entrypoints.digest)
  outp.writeString(res.entrypoints.observe)
  outp.writeString(res.entrypoints.plan)
  outp.writeString(res.entrypoints.apply)
  outp.writeLocation(res.location, forFingerprint)
  outp.writeU32Le(uint32(res.attributes.len))
  for attr in res.attributes:
    outp.writeString(attr.name)
    outp.writeString(attr.nimType)
    outp.writeLocation(attr.location, forFingerprint)

proc readResource(bytes: openArray[byte]; pos: var int): InterfaceResource =
  result.typeId = readString(bytes, pos)
  let determinism = readByte(bytes, pos)
  if determinism > byte(ord(irdVolatile)):
    raiseEnvelopeError(eeMalformed, "invalid interface resource determinism")
  result.determinism = InterfaceResourceDeterminism(determinism)
  result.entrypoints.identity = readString(bytes, pos)
  result.entrypoints.digest = readString(bytes, pos)
  result.entrypoints.observe = readString(bytes, pos)
  result.entrypoints.plan = readString(bytes, pos)
  result.entrypoints.apply = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  let attrCount = readElementCount(bytes, pos, 4)
  result.attributes = newSeq[InterfaceResourceAttr](attrCount)
  for i in 0 ..< attrCount:
    result.attributes[i] = InterfaceResourceAttr(
      name: readString(bytes, pos),
      nimType: readString(bytes, pos),
      location: readLocation(bytes, pos))

proc writeService(outp: var seq[byte]; svc: InterfaceService;
                  version: uint16; forFingerprint = false) =
  ## Shared-Development-Services L3. Field order matches
  ## ``InterfaceService``; ``readService`` reads it back in the same
  ## order, and the payload tail guard in ``decodeInterfacePayload``
  ## catches a mis-pairing.
  ##
  ## v24 (L4) appends the declared identity and scope AFTER
  ## ``location``, which is the row's tail — the same append-not-insert
  ## rule every earlier retained field followed (``exportedPath`` on a
  ## library at v11, ``launcher`` on tarball provisioning at v19), so a
  ## v23 row keeps decoding byte for byte.
  outp.writeString(svc.name)
  outp.writeString(svc.activityName)
  outp.writeString(svc.handleType)
  outp.writeLocation(svc.location, forFingerprint)
  if version >= 24'u16:
    outp.writeByte(byte(ord(svc.identityMode)))
    outp.writeString(svc.identityStableId)
    outp.writeByte(byte(ord(svc.scope)))
  ## v25 (L6) appends the declared MAJOR COMPATIBILITY FIELD after
  ## ``scope``, at the row's new tail — the same append-not-insert rule,
  ## so a v24 row keeps decoding byte for byte.
  if version >= 25'u16:
    outp.writeU32Le(svc.compatibilityMajor)
  ## v26 (D-SS11) appends the CONTRIBUTION POINTS after the major, at the
  ## row's new tail -- the same append-not-insert rule, so a v25 row
  ## keeps decoding byte for byte.
  if version >= 26'u16:
    outp.writeU32Le(uint32(svc.contributionPoints.len))
    for point in svc.contributionPoints:
      outp.writeString(point)

proc readService(bytes: openArray[byte]; pos: var int;
                 version: uint16): InterfaceService =
  result.name = readString(bytes, pos)
  result.activityName = readString(bytes, pos)
  result.handleType = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  # v<24 rows carry no identity block. The zero values — ``isimDerived``
  # / ``issProject`` — are §4's own defaults, so such a row decodes to
  # the behaviour it described rather than to an invented "unset".
  if version >= 24'u16:
    let mode = readByte(bytes, pos)
    if mode > byte(ord(isimStable)):
      raiseEnvelopeError(eeMalformed,
        "invalid interface service identity mode")
    result.identityMode = InterfaceServiceIdentityMode(mode)
    result.identityStableId = readString(bytes, pos)
    let scope = readByte(bytes, pos)
    if scope > byte(ord(issSystem)):
      raiseEnvelopeError(eeMalformed, "invalid interface service scope")
    result.scope = InterfaceServiceScope(scope)
  # v<25 rows carry no major. 0 — the zero value — is §4.3's UNDECLARED
  # major, so such a row compares equal to every definition that declares
  # none rather than refusing it over a format boundary. There is no
  # range check because every u32 is a legal major: the DSL refuses 0 at
  # the DECLARATION site, and a 0 that arrives here is the legitimate
  # "declared nothing" case a v24 artifact must still produce.
  if version >= 25'u16:
    result.compatibilityMajor = readU32Le(bytes, pos)
  # v<26 rows carry no contribution points. The empty seq -- the zero
  # value -- is "this service converges none", which is what a pre-D-SS11
  # service really did, so such a row decodes to the behaviour it
  # described. A consumer resolving it is then told, by name at compile
  # time, that it converges no points at all, which is true.
  if version >= 26'u16:
    let pointCount = readElementCount(bytes, pos, 4)
    result.contributionPoints = newSeq[string](pointCount)
    for i in 0 ..< pointCount:
      result.contributionPoints[i] = readString(bytes, pos)

proc writeActivity(outp: var seq[byte]; act: InterfaceActivity;
                   forFingerprint = false) =
  ## Shared-Development-Services L3. ``forFingerprint`` is threaded into
  ## every ``writeLocation`` below — including the per-param and per-key
  ## ones — so TI3 holds for this block too: moving an activity
  ## declaration down a few lines must not shift the interface
  ## fingerprint.
  outp.writeString(act.name)
  outp.writeString(act.handleType)
  outp.writeLocation(act.location, forFingerprint)
  outp.writeU32Le(uint32(act.params.len))
  for param in act.params:
    outp.writeString(param.name)
    outp.writeString(param.nimType)
    outp.writeLocation(param.location, forFingerprint)
  outp.writeU32Le(uint32(act.config.len))
  for key in act.config:
    outp.writeString(key.name)
    outp.writeString(key.nimType)
    outp.writeString(key.defaultRepr)
    outp.writeByte(if key.hasDefault: 1'u8 else: 0'u8)
    outp.writeString(key.description)
    outp.writeLocation(key.location, forFingerprint)
  outp.writeU32Le(uint32(act.services.len))
  for name in act.services:
    outp.writeString(name)

proc readActivity(bytes: openArray[byte]; pos: var int): InterfaceActivity =
  result.name = readString(bytes, pos)
  result.handleType = readString(bytes, pos)
  result.location = readLocation(bytes, pos)
  let paramCount = readElementCount(bytes, pos, 4)
  result.params = newSeq[InterfaceActivityParam](paramCount)
  for i in 0 ..< paramCount:
    result.params[i] = InterfaceActivityParam(
      name: readString(bytes, pos),
      nimType: readString(bytes, pos),
      location: readLocation(bytes, pos))
  let configCount = readElementCount(bytes, pos, 4)
  result.config = newSeq[InterfaceConfigKey](configCount)
  for i in 0 ..< configCount:
    var key = InterfaceConfigKey(
      name: readString(bytes, pos),
      nimType: readString(bytes, pos),
      defaultRepr: readString(bytes, pos))
    key.hasDefault = readByte(bytes, pos) == 1'u8
    key.description = readString(bytes, pos)
    key.location = readLocation(bytes, pos)
    result.config[i] = key
  let serviceCount = readElementCount(bytes, pos, 4)
  result.services = newSeq[string](serviceCount)
  for i in 0 ..< serviceCount:
    result.services[i] = readString(bytes, pos)

proc writeNixProvisioning(outp: var seq[byte];
                          provisioning: InterfaceNixProvisioning;
                          version = EnvelopeVersion;
                          forFingerprint = false) =
  outp.writeString(provisioning.packageName)
  if version >= 13'u16:
    outp.writeString(provisioning.contributor)
  outp.writeString(provisioning.selector)
  outp.writeString(provisioning.executablePath)
  outp.writeString(relocatedPathValue(provisioning.expressionFile))
  outp.writeString(provisioning.nixpkgsRef)
  outp.writeString(provisioning.nixpkgsRev)
  outp.writeString(provisioning.nixpkgsNarHash)
  outp.writeString(provisioning.packageId)
  outp.writeString(provisioning.lockIdentity)
  # v32: the declared release. The fingerprint projection carries it only
  # when a record names one, so every record that names none -- all of them
  # before v32 -- keeps its projection, and nothing hashed from it (the
  # interface fingerprint through a contribution record, the tool-use
  # realization digest) moves.
  if version >= 32'u16 and
      (not forFingerprint or provisioning.version.len > 0):
    outp.writeString(provisioning.version)
  outp.writeLocation(provisioning.location, forFingerprint)

proc readNixProvisioning(bytes: openArray[byte]; pos: var int;
                         version: uint16): InterfaceNixProvisioning =
  result.packageName = readString(bytes, pos)
  if version >= 13'u16:
    result.contributor = readString(bytes, pos)
  result.selector = readString(bytes, pos)
  result.executablePath = readString(bytes, pos)
  if version >= 3'u16:
    result.expressionFile = relocatedPathValue(readString(bytes, pos))
  if version >= 7'u16:
    result.nixpkgsRef = readString(bytes, pos)
    result.nixpkgsRev = readString(bytes, pos)
    result.nixpkgsNarHash = readString(bytes, pos)
  result.packageId = readString(bytes, pos)
  result.lockIdentity = readString(bytes, pos)
  if version >= 32'u16:
    result.version = readString(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeTarballArchiveDetail(outp: var seq[byte];
                               detail: TarballArchiveDetail;
                               version: uint16; forFingerprint = false) =
  ## GM4b (v21), GM4c (v22), installer applications (v28). Field order is
  ## the declaration order of ``TarballArchiveDetail``;
  ## ``readTarballArchiveDetail`` mirrors it.
  outp.writeString(detail.version)
  outp.writeString(detail.sha512)
  outp.writeString(detail.sha1)
  outp.writeString(detail.installMethod)
  outp.writeString(detail.extractPath)
  outp.writeStringSeq(detail.extraExecutables)
  outp.writeStringSeq(detail.installerArgs)
  outp.writeStringSeq(detail.pacmanPackages)
  outp.writeStringSeq(detail.bootstrapArgv)
  outp.writeStringSeq(detail.env)
  outp.writeByte(if detail.nested7z: 1'u8 else: 0'u8)
  outp.writeByte(if detail.msiAdminInstall: 1'u8 else: 0'u8)
  outp.writeStringSeq(detail.preInstall)
  outp.writeStringSeq(detail.preInstallUnrecognized)
  outp.writeStringSeq(detail.launcherEmit)
  outp.writeString(detail.cpuLevel)
  outp.writeString(detail.cpuFeatures)
  if version >= 22'u16:
    outp.writeString(detail.appBundle)
    outp.writeString(detail.bundleId)
    outp.writeString(detail.teamId)
  if version >= 28'u16:
    outp.writeString(detail.installerApp)
  if version >= 33'u16:
    let declaresElfRelocation = detail.elfInterpreter.len > 0 or
      detail.elfRunpath.len > 0 or detail.elfPatchDirs.len > 0 or
      detail.gccLinkSpecs.len > 0 or detail.gccSpecDefaults.len > 0
    # The fingerprint projection omits an all-empty block (see the v33 note
    # on ``EnvelopeVersion``); the wire payload always carries it, since the
    # reader decodes a fixed layout.
    if not forFingerprint or declaresElfRelocation:
      outp.writeString(detail.elfInterpreter)
      outp.writeStringSeq(detail.elfRunpath)
      outp.writeStringSeq(detail.elfPatchDirs)
      outp.writeString(detail.gccLinkSpecs)
      outp.writeStringSeq(detail.gccSpecDefaults)
  if version >= 37'u16:
    # Omitted from the fingerprint projection when empty, as the v33 block
    # is (see the v37 note on ``EnvelopeVersion``).
    if not forFingerprint or detail.elfRuntimePackage.len > 0 or
        detail.executableExtraAliases.len > 0:
      outp.writeString(detail.elfRuntimePackage)
      outp.writeStringSeq(detail.executableExtraAliases)

proc readTarballArchiveDetail(bytes: openArray[byte]; pos: var int;
                              version: uint16): TarballArchiveDetail =
  result.version = readString(bytes, pos)
  result.sha512 = readString(bytes, pos)
  result.sha1 = readString(bytes, pos)
  result.installMethod = readString(bytes, pos)
  result.extractPath = readString(bytes, pos)
  result.extraExecutables = readStringSeq(bytes, pos)
  result.installerArgs = readStringSeq(bytes, pos)
  result.pacmanPackages = readStringSeq(bytes, pos)
  result.bootstrapArgv = readStringSeq(bytes, pos)
  result.env = readStringSeq(bytes, pos)
  result.nested7z = readByte(bytes, pos) != 0'u8
  result.msiAdminInstall = readByte(bytes, pos) != 0'u8
  result.preInstall = readStringSeq(bytes, pos)
  result.preInstallUnrecognized = readStringSeq(bytes, pos)
  result.launcherEmit = readStringSeq(bytes, pos)
  result.cpuLevel = readString(bytes, pos)
  result.cpuFeatures = readString(bytes, pos)
  if version >= 22'u16:
    result.appBundle = readString(bytes, pos)
    result.bundleId = readString(bytes, pos)
    result.teamId = readString(bytes, pos)
  if version >= 28'u16:
    result.installerApp = readString(bytes, pos)
  if version >= 33'u16:
    result.elfInterpreter = readString(bytes, pos)
    result.elfRunpath = readStringSeq(bytes, pos)
    result.elfPatchDirs = readStringSeq(bytes, pos)
    result.gccLinkSpecs = readString(bytes, pos)
    result.gccSpecDefaults = readStringSeq(bytes, pos)
  if version >= 37'u16:
    result.elfRuntimePackage = readString(bytes, pos)
    result.executableExtraAliases = readStringSeq(bytes, pos)

const FirstEnvelopeVersionWithTarballDetail = 21'u16
  ## The envelope version that introduced ``TarballArchiveDetail`` (GM4b).

proc writeTaggedTarballArchiveDetail*(outp: var seq[byte];
                                      detail: TarballArchiveDetail) =
  ## Write ``detail`` for a message other than the interface artifact -- the
  ## store daemon's tarball realize frame -- so a tarball record crosses that
  ## boundary through the one codec that already writes it as a unit and
  ## cannot drift from it field by field.
  ##
  ## The bytes start with the envelope version they were written at. That
  ## version moves whenever a detail field is added, and the message carrying
  ## these bytes has its own version that a contributor can forget to bump
  ## alongside; the tag lets the reader refuse a detail newer than it knows
  ## instead of reading the new field's bytes as the next one.
  outp.writeU16Le(EnvelopeVersion)
  outp.writeTarballArchiveDetail(detail, EnvelopeVersion)

proc readTaggedTarballArchiveDetail*(bytes: openArray[byte];
                                     pos: var int): TarballArchiveDetail =
  ## Read what ``writeTaggedTarballArchiveDetail`` wrote, at any envelope
  ## version from the one that introduced the detail up to this build's.
  let version = readU16Le(bytes, pos)
  if version < FirstEnvelopeVersionWithTarballDetail or
      version > EnvelopeVersion:
    raise newException(ValueError,
      "unsupported tarball archive detail version " & $version &
      " (this build reads " & $FirstEnvelopeVersionWithTarballDetail &
      " through " & $EnvelopeVersion & ")")
  readTarballArchiveDetail(bytes, pos, version)

proc writeToolUse(outp: var seq[byte]; useDef: InterfaceToolUse;
                  version = EnvelopeVersion;
                  forFingerprint = false)
proc readToolUse(bytes: openArray[byte]; pos: var int;
                 version: uint16): InterfaceToolUse

proc hasGemClosureStep*(provisioning: InterfaceTarballProvisioning): bool =
  ## Whether the record declares a gem-closure post-extraction step.
  provisioning.gemClosure.len > 0 or provisioning.gemEntries.len > 0

proc writeTarballProvisioning(outp: var seq[byte];
                              provisioning: InterfaceTarballProvisioning;
                              version = EnvelopeVersion;
                              forFingerprint = false) =
  outp.writeString(provisioning.packageName)
  if version >= 13'u16:
    outp.writeString(provisioning.contributor)
  outp.writeString(provisioning.url)
  outp.writeStringSeq(provisioning.mirrors)
  outp.writeString(provisioning.sha256)
  outp.writeString(provisioning.archiveType)
  outp.writeString(provisioning.executablePath)
  if version >= 16'u16:
    outp.writeString(provisioning.executableAlias)
  if version >= 17'u16:
    outp.writeStringSeq(provisioning.prunePaths)
  if version >= 18'u16:
    outp.writeByte(if provisioning.nonRedistributable: 1'u8 else: 0'u8)
  if version >= 19'u16:
    outp.writeString(provisioning.launcher)
  if version >= 20'u16:
    outp.writeString(provisioning.closureManifest)
  outp.writeU32Le(uint32(max(provisioning.stripComponents, 0)))
  outp.writeString(provisioning.packageId)
  outp.writeString(provisioning.lockIdentity)
  outp.writeString(provisioning.cpu)
  outp.writeString(provisioning.os)
  if version >= 21'u16:
    outp.writeTarballArchiveDetail(provisioning.detail, version,
      forFingerprint)
  if version >= 34'u16:
    # The fingerprint projection omits an empty block (see the v34 note on
    # ``EnvelopeVersion``); the wire payload always carries the count, since
    # the reader decodes a fixed layout.
    if not forFingerprint or provisioning.closureEntries.len > 0:
      outp.writeU32Le(uint32(provisioning.closureEntries.len))
      for entry in provisioning.closureEntries:
        outp.writeString(entry.path)
        outp.writeString(entry.sha256)
        outp.writeString(entry.url)
        outp.writeString(entry.archiveType)
        outp.writeU32Le(uint32(max(entry.stripComponents, 0)))
  if version >= 36'u16 and (not forFingerprint or
      hasGemClosureStep(provisioning)):
    # The gem step (v36). Projected for a fingerprint only when the record
    # declares one, so every other record projects exactly as at v35. The
    # manifest PATH is a local detail and is left out of the projection;
    # the inlined entries are what the record realizes.
    if not forFingerprint:
      outp.writeString(provisioning.gemClosure)
    outp.writeU32Le(uint32(provisioning.gemEntries.len))
    for entry in provisioning.gemEntries:
      outp.writeString(entry.name)
      outp.writeString(entry.version)
      outp.writeString(entry.platform)
      outp.writeString(entry.sha256)
      outp.writeString(entry.url)
    outp.writeU32Le(uint32(provisioning.gemBuildUses.len))
    for use in provisioning.gemBuildUses:
      outp.writeToolUse(use, version, forFingerprint)
    outp.writeU32Le(uint32(provisioning.gemBuildArgs.len))
    for item in provisioning.gemBuildArgs:
      outp.writeString(item.gem)
      outp.writeStringSeq(item.args)
    outp.writeStringSeq(provisioning.gemSubstitutions)
  outp.writeLocation(provisioning.location, forFingerprint)

proc readTarballProvisioning(bytes: openArray[byte]; pos: var int;
                             version: uint16): InterfaceTarballProvisioning =
  result.packageName = readString(bytes, pos)
  if version >= 13'u16:
    result.contributor = readString(bytes, pos)
  result.url = readString(bytes, pos)
  result.mirrors = readStringSeq(bytes, pos)
  result.sha256 = readString(bytes, pos)
  result.archiveType = readString(bytes, pos)
  result.executablePath = readString(bytes, pos)
  if version >= 16'u16:
    result.executableAlias = readString(bytes, pos)
  if version >= 17'u16:
    result.prunePaths = readStringSeq(bytes, pos)
  if version >= 18'u16:
    result.nonRedistributable = readByte(bytes, pos) != 0'u8
  if version >= 19'u16:
    result.launcher = readString(bytes, pos)
  if version >= 20'u16:
    result.closureManifest = readString(bytes, pos)
  result.stripComponents = int(readU32Le(bytes, pos))
  result.packageId = readString(bytes, pos)
  result.lockIdentity = readString(bytes, pos)
  if version >= 10'u16:
    # v10: per-platform target fields. v9 payloads have no cpu/os —
    # the empty defaults are semantically "any", matching the
    # any-host behaviour the single-platform v9 schema implied.
    result.cpu = readString(bytes, pos)
    result.os = readString(bytes, pos)
  if version >= 21'u16:
    result.detail = readTarballArchiveDetail(bytes, pos, version)
  if version >= 34'u16:
    # Bounded before the loop: a count the payload cannot hold is refused
    # as malformed here, not after entries have been decoded and appended.
    # An entry is at least four string length prefixes and one u32.
    let count = readElementCount(bytes, pos, 20)
    for _ in 0 ..< count:
      var entry: ClosureEntry
      entry.path = readString(bytes, pos)
      entry.sha256 = readString(bytes, pos)
      entry.url = readString(bytes, pos)
      entry.archiveType = readString(bytes, pos)
      entry.stripComponents = int(readU32Le(bytes, pos))
      result.closureEntries.add(entry)
  if version >= 36'u16:
    result.gemClosure = readString(bytes, pos)
    # Each count is bounded before its loop, as the closure block's is: a
    # gem line is at least five string length prefixes, a tool use and a
    # build-argument item at least a few.
    let gemCount = readElementCount(bytes, pos, 20)
    for _ in 0 ..< gemCount:
      var entry: GemClosureEntry
      entry.name = readString(bytes, pos)
      entry.version = readString(bytes, pos)
      entry.platform = readString(bytes, pos)
      entry.sha256 = readString(bytes, pos)
      entry.url = readString(bytes, pos)
      result.gemEntries.add(entry)
    let useCount = readElementCount(bytes, pos, 16)
    for _ in 0 ..< useCount:
      result.gemBuildUses.add(readToolUse(bytes, pos, version))
    let argCount = readElementCount(bytes, pos, 8)
    for _ in 0 ..< argCount:
      var item: GemBuildArgs
      item.gem = readString(bytes, pos)
      item.args = readStringSeq(bytes, pos)
      result.gemBuildArgs.add(item)
    result.gemSubstitutions = readStringSeq(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeScoopProvisioning(outp: var seq[byte];
                            provisioning: InterfaceScoopProvisioning;
                            version = EnvelopeVersion;
                            forFingerprint = false) =
  outp.writeString(provisioning.packageName)
  if version >= 13'u16:
    outp.writeString(provisioning.contributor)
  outp.writeString(provisioning.bucket)
  outp.writeString(provisioning.app)
  outp.writeString(provisioning.version)
  outp.writeString(provisioning.preferredVersion)
  outp.writeString(provisioning.manifestChecksum)
  outp.writeString(provisioning.manifestUrl)
  outp.writeString(provisioning.executablePath)
  outp.writeByte(byte(ord(provisioning.requiresExecutionProfileChecksum)))
  outp.writeString(provisioning.packageId)
  outp.writeString(provisioning.lockIdentity)
  outp.writeLocation(provisioning.location, forFingerprint)

proc readScoopProvisioning(bytes: openArray[byte]; pos: var int;
                           version: uint16):
    InterfaceScoopProvisioning =
  result.packageName = readString(bytes, pos)
  if version >= 13'u16:
    result.contributor = readString(bytes, pos)
  result.bucket = readString(bytes, pos)
  result.app = readString(bytes, pos)
  result.version = readString(bytes, pos)
  result.preferredVersion = readString(bytes, pos)
  result.manifestChecksum = readString(bytes, pos)
  result.manifestUrl = readString(bytes, pos)
  result.executablePath = readString(bytes, pos)
  result.requiresExecutionProfileChecksum = readByte(bytes, pos) != 0
  result.packageId = readString(bytes, pos)
  result.lockIdentity = readString(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeHomebrewProvisioning(outp: var seq[byte];
                               provisioning: InterfaceHomebrewProvisioning;
                               forFingerprint = false) =
  outp.writeString(provisioning.packageName)
  outp.writeString(provisioning.contributor)
  outp.writeString(provisioning.kind)
  outp.writeString(provisioning.token)
  outp.writeString(provisioning.tap)
  outp.writeLocation(provisioning.location, forFingerprint)

proc readHomebrewProvisioning(bytes: openArray[byte]; pos: var int):
    InterfaceHomebrewProvisioning =
  result.packageName = readString(bytes, pos)
  result.contributor = readString(bytes, pos)
  result.kind = readString(bytes, pos)
  result.token = readString(bytes, pos)
  result.tap = readString(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeEnvironmentPrefixProvisioning(outp: var seq[byte];
    provisioning: InterfaceEnvironmentPrefixProvisioning;
    forFingerprint = false) =
  outp.writeString(provisioning.packageName)
  outp.writeString(provisioning.variable)
  outp.writeStringSeq(provisioning.libraries)
  outp.writeStringSeq(provisioning.headers)
  outp.writeLocation(provisioning.location, forFingerprint)

proc readEnvironmentPrefixProvisioning(bytes: openArray[byte]; pos: var int):
    InterfaceEnvironmentPrefixProvisioning =
  result.packageName = readString(bytes, pos)
  result.variable = readString(bytes, pos)
  result.libraries = readStringSeq(bytes, pos)
  result.headers = readStringSeq(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeToolUse(outp: var seq[byte]; useDef: InterfaceToolUse;
                  version = EnvelopeVersion;
                  forFingerprint = false) =
  outp.writeString(useDef.rawConstraint)
  outp.writeString(useDef.packageSelector)
  outp.writeString(useDef.executableName)
  outp.writeStringSeq(useDef.policyPath)
  if version >= 15'u16:
    outp.writeString(useDef.depKind)
  let omitRealizations = forFingerprint and version >= 13'u16
  outp.writeU32Le(uint32(if omitRealizations: 0 else:
    useDef.nixProvisioning.len))
  if not omitRealizations:
    for provisioning in useDef.nixProvisioning:
      outp.writeNixProvisioning(provisioning, version, forFingerprint)
  outp.writeU32Le(uint32(if omitRealizations: 0 else:
    useDef.tarballProvisioning.len))
  if not omitRealizations:
    for provisioning in useDef.tarballProvisioning:
      outp.writeTarballProvisioning(provisioning, version, forFingerprint)
  outp.writeU32Le(uint32(if omitRealizations: 0 else:
    useDef.scoopProvisioning.len))
  if not omitRealizations:
    for provisioning in useDef.scoopProvisioning:
      outp.writeScoopProvisioning(provisioning, version, forFingerprint)
  # The environment-prefix block (v30). From v31 the fingerprint projection
  # leaves it out entirely -- not even a zero count -- so the projection of
  # every tool use is the v29 one and no fingerprint (nor any key hashed
  # from one) moves with the arm's arrival. v30's projection carried the
  # zero count and still does here: the fingerprint stored in a v30 envelope
  # was computed over it, and the decoder recomputes it at the envelope's
  # own version.
  let envPrefixBlock = version >= 30'u16 and
    (not forFingerprint or version == 30'u16)
  if envPrefixBlock:
    outp.writeU32Le(uint32(if omitRealizations: 0 else:
      useDef.environmentPrefixProvisioning.len))
    if not omitRealizations:
      for provisioning in useDef.environmentPrefixProvisioning:
        outp.writeEnvironmentPrefixProvisioning(provisioning, forFingerprint)
  # The declared-platforms block (v35). The wire payload always carries it;
  # the fingerprint projection only for a use that declares platforms, so an
  # undeclared use projects exactly as at v34. Availability is an interface
  # fact, not a realization, so ``omitRealizations`` does not drop it.
  if version >= 35'u16 and (not forFingerprint or useDef.platformsDeclared):
    outp.writeByte(byte(ord(useDef.platformsDeclared)))
    outp.writeU32Le(uint32(useDef.declaredPlatforms.len))
    for platform in useDef.declaredPlatforms:
      outp.writeString(platform.cpu)
      outp.writeString(platform.os)
    # The author's reason is prose for the refusal, not an interface fact:
    # rewording it moves no consumer's fingerprint.
    if not forFingerprint:
      outp.writeString(useDef.platformsMessage)
  outp.writeLocation(useDef.location, forFingerprint)

proc readToolUse(bytes: openArray[byte]; pos: var int;
                 version: uint16): InterfaceToolUse =
  result.rawConstraint = readString(bytes, pos)
  result.packageSelector = readString(bytes, pos)
  result.executableName = readString(bytes, pos)
  result.policyPath = readStringSeq(bytes, pos)
  if version >= 15'u16:
    result.depKind = readString(bytes, pos)
  if version >= 2'u16:
    let provisioningCount = readElementCount(bytes, pos, 4)
    result.nixProvisioning = newSeq[InterfaceNixProvisioning](
      provisioningCount)
    for i in 0 ..< provisioningCount:
      result.nixProvisioning[i] = readNixProvisioning(bytes, pos, version)
  if version >= 4'u16:
    let tarballCount = readElementCount(bytes, pos, 4)
    result.tarballProvisioning = newSeq[InterfaceTarballProvisioning](
      tarballCount)
    for i in 0 ..< tarballCount:
      result.tarballProvisioning[i] = readTarballProvisioning(bytes, pos,
        version)
  if version >= 5'u16:
    let scoopCount = readElementCount(bytes, pos, 4)
    result.scoopProvisioning = newSeq[InterfaceScoopProvisioning](scoopCount)
    for i in 0 ..< scoopCount:
      result.scoopProvisioning[i] = readScoopProvisioning(bytes, pos, version)
  if version >= 30'u16:
    let envCount = readElementCount(bytes, pos, 4)
    result.environmentPrefixProvisioning =
      newSeq[InterfaceEnvironmentPrefixProvisioning](envCount)
    for i in 0 ..< envCount:
      result.environmentPrefixProvisioning[i] =
        readEnvironmentPrefixProvisioning(bytes, pos)
  if version >= 35'u16:
    result.platformsDeclared = readByte(bytes, pos) != 0'u8
    let platformCount = readElementCount(bytes, pos, 8)
    result.declaredPlatforms = newSeq[InterfaceDeclaredPlatform](platformCount)
    for i in 0 ..< platformCount:
      result.declaredPlatforms[i].cpu = readString(bytes, pos)
      result.declaredPlatforms[i].os = readString(bytes, pos)
    result.platformsMessage = readString(bytes, pos)
  result.location = readLocation(bytes, pos)

proc writeProvisioningContribution(outp: var seq[byte];
    contribution: InterfaceProvisioningContribution;
    version = EnvelopeVersion; forFingerprint = false) =
  outp.writeString(contribution.targetPackage)
  outp.writeString(contribution.targetInterfaceFingerprint)
  outp.writeString(contribution.contributor)
  outp.writeByte(byte(ord(contribution.developInterface)))
  # v29: the ownership flag is part of the ARTIFACT, never of a fingerprint
  # payload -- an own record's fingerprint bytes are the v28 bytes, and an
  # imported record does not reach this writer in fingerprint mode at all
  # (``encodeInterfacePayload`` projects it to its coordinate instead).
  if version >= 29'u16 and not forFingerprint:
    outp.writeByte(byte(ord(contribution.imported)))
  outp.writeLocation(contribution.location, forFingerprint)
  outp.writeU32Le(uint32(contribution.nixProvisioning.len))
  for provisioning in contribution.nixProvisioning:
    outp.writeNixProvisioning(provisioning, version, forFingerprint)
  outp.writeU32Le(uint32(contribution.tarballProvisioning.len))
  for provisioning in contribution.tarballProvisioning:
    outp.writeTarballProvisioning(provisioning, version, forFingerprint)
  outp.writeU32Le(uint32(contribution.scoopProvisioning.len))
  for provisioning in contribution.scoopProvisioning:
    outp.writeScoopProvisioning(provisioning, version, forFingerprint)
  if version >= 27'u16:
    outp.writeU32Le(uint32(contribution.homebrewProvisioning.len))
    for provisioning in contribution.homebrewProvisioning:
      outp.writeHomebrewProvisioning(provisioning, forFingerprint)

proc readProvisioningContribution(bytes: openArray[byte]; pos: var int;
    version: uint16): InterfaceProvisioningContribution =
  result.targetPackage = readString(bytes, pos)
  result.targetInterfaceFingerprint = readString(bytes, pos)
  result.contributor = readString(bytes, pos)
  result.developInterface = readByte(bytes, pos) != 0
  if version >= 29'u16:
    let imported = readByte(bytes, pos)
    if imported > 1'u8:
      raiseEnvelopeError(eeMalformed,
        "invalid provisioning contribution ownership flag")
    result.imported = imported == 1'u8
  result.location = readLocation(bytes, pos)
  let nixCount = readElementCount(bytes, pos, 4)
  result.nixProvisioning = newSeq[InterfaceNixProvisioning](nixCount)
  for i in 0 ..< nixCount:
    result.nixProvisioning[i] = readNixProvisioning(bytes, pos, version)
  let tarballCount = readElementCount(bytes, pos, 4)
  result.tarballProvisioning =
    newSeq[InterfaceTarballProvisioning](tarballCount)
  for i in 0 ..< tarballCount:
    result.tarballProvisioning[i] =
      readTarballProvisioning(bytes, pos, version)
  let scoopCount = readElementCount(bytes, pos, 4)
  result.scoopProvisioning = newSeq[InterfaceScoopProvisioning](scoopCount)
  for i in 0 ..< scoopCount:
    result.scoopProvisioning[i] =
      readScoopProvisioning(bytes, pos, version)
  if version >= 27'u16:
    let homebrewCount = readElementCount(bytes, pos, 4)
    result.homebrewProvisioning =
      newSeq[InterfaceHomebrewProvisioning](homebrewCount)
    for i in 0 ..< homebrewCount:
      result.homebrewProvisioning[i] = readHomebrewProvisioning(bytes, pos)

proc bytesAsKey(bytes: openArray[byte]): string =
  ## Bytes as a string, so byte sequences sort with ``cmp``.
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

proc encodeInterfacePayload*(value: ProjectInterface;
                             version = EnvelopeVersion;
                             forFingerprint = false): seq[byte] =
  ## Encodes the fingerprinted portion of the project-interface payload.
  ##
  ## When ``forFingerprint`` is true every ``SourceLocation`` is normalised to
  ## a fixed sentinel (see ``writeLocation``) so the InterfaceFingerprint is
  ## invariant to WHERE the public surface is written — a private-impl edit
  ## that only shifts line numbers must not change the fingerprint. The
  ## on-disk artifact round-trip path leaves ``forFingerprint = false`` so real
  ## locations are preserved for diagnostics and decode.
  ## ``standardBuildEligible`` is deliberately NOT serialised here so it
  ## does NOT contribute to ``interfaceFingerprint``: the flag is a
  ## function of the DSL source's structural shape (presence of a
  ## ``build:`` block), and the source-file digest is already part of
  ## the interface-extraction cache key. Keeping the flag out of the
  ## interface fingerprint also means existing v<8 artifacts on disk
  ## continue to round-trip cleanly under the v8 codec — their stored
  ## fingerprints match what ``interfaceFingerprint`` recomputes.
  result.writeString(value.projectName)
  result.writeString(value.packageName)
  result.writeString(if forFingerprint and version >= 13'u16: "" else:
    value.defaultToolProvisioning)
  result.writeStringSeq(value.publicSignatureDependencies)
  result.writeLocation(value.location, forFingerprint)
  result.writeU32Le(uint32(value.publicExecutables.len))
  for exe in value.publicExecutables:
    result.writeExecutable(exe, forFingerprint)
  # v9: publicLibraries are encoded AFTER publicExecutables and BEFORE
  # toolUses so the field order matches the source-of-truth in the
  # ``ProjectInterface`` object literal above. v8 envelopes encode no
  # libraries block at all; ``decodeInterfacePayload`` gates this read
  # on ``version >= 9'u16`` so v8 on-disk artifacts load cleanly under
  # the v9 reader.
  if version >= 9'u16:
    result.writeU32Le(uint32(value.publicLibraries.len))
    for lib in value.publicLibraries:
      result.writeLibrary(lib, version, forFingerprint)
  # v12 (RP4): publicResources are encoded AFTER publicLibraries and
  # BEFORE toolUses so the field order matches the ``ProjectInterface``
  # object literal. v<12 envelopes encode no resources block at all;
  # ``decodeInterfacePayload`` gates this read on ``version >= 12'u16``
  # so v11 on-disk artifacts load cleanly under the v12 reader.
  if version >= 12'u16:
    result.writeU32Le(uint32(value.publicResources.len))
    for res in value.publicResources:
      result.writeResource(res, forFingerprint)
  # v23 (Shared-Development-Services L3): publicServices then
  # publicActivities, AFTER publicResources and BEFORE toolUses, matching
  # the ``ProjectInterface`` object literal. v<23 envelopes encode no
  # services or activities block at all; ``decodeInterfacePayload`` gates
  # both reads on ``version >= 23'u16`` so v22 on-disk artifacts load
  # cleanly under the v23 reader. (This block was v21 before the merge
  # with ``agents``, which had published v21/v22 for the tarball archive
  # detail; see ``EnvelopeVersion``'s note on the numbering.)
  if version >= 23'u16:
    result.writeU32Le(uint32(value.publicServices.len))
    for svc in value.publicServices:
      result.writeService(svc, version, forFingerprint)
    result.writeU32Le(uint32(value.publicActivities.len))
    for act in value.publicActivities:
      result.writeActivity(act, forFingerprint)
  result.writeU32Le(uint32(value.toolUses.len))
  for useDef in value.toolUses:
    result.writeToolUse(useDef, version, forFingerprint)
  if version >= 14'u16:
    result.writeU32Le(uint32(value.runtimeToolUses.len))
    for useDef in value.runtimeToolUses:
      result.writeToolUse(useDef, version, forFingerprint)
  if version >= 13'u16:
    if forFingerprint and version >= 29'u16:
      # M7 deliverable 4. OWN records enter the fingerprint in full, with
      # exactly their v28 bytes; IMPORTED records enter only as their
      # coordinate, in a separately tagged, sorted section that is written
      # only when there is one -- so an artifact with no imported record
      # hashes to its v28 fingerprint, and no own record can be confused
      # with an imported coordinate (the two sections are self-delimiting
      # and the second one starts with its own tag). See
      # ``InterfaceProvisioningContribution.imported``.
      var own: seq[InterfaceProvisioningContribution] = @[]
      var coordinates: seq[string] = @[]
      for contribution in value.provisioningContributions:
        if contribution.imported:
          var coordinate: seq[byte] = @[]
          coordinate.writeString(contribution.targetPackage)
          coordinate.writeString(contribution.targetInterfaceFingerprint)
          coordinate.writeString(contribution.contributor)
          coordinate.writeByte(byte(ord(contribution.developInterface)))
          coordinates.add(bytesAsKey(coordinate))
        else:
          own.add(contribution)
      result.writeU32Le(uint32(own.len))
      for contribution in own:
        result.writeProvisioningContribution(contribution, version,
          forFingerprint)
      if coordinates.len > 0:
        # Sorted, NOT de-duplicated: two imports of one coordinate stay
        # two, and import order is not observable.
        coordinates.sort(cmp)
        result.writeString(ImportedContributionCoordinatesTag)
        result.writeU32Le(uint32(coordinates.len))
        for coordinate in coordinates:
          for ch in coordinate:
            result.add(byte(ord(ch)))
    else:
      result.writeU32Le(uint32(value.provisioningContributions.len))
      for contribution in value.provisioningContributions:
        result.writeProvisioningContribution(contribution, version,
          forFingerprint)
  if version >= 38'u16:
    # The ``pinned:`` block. The wire form always carries the list (a count
    # of zero for a recipe that pins nothing); the fingerprint form carries
    # it only when there is one, under a tag, so an interface that pins
    # nothing hashes to the fingerprint v37 computed for it. Sorted in the
    # fingerprint: the order a recipe lists its pins in is not observable.
    if forFingerprint:
      if value.pinnedSiblings.len > 0:
        var sorted = value.pinnedSiblings
        sorted.sort(cmp)
        result.writeString(PinnedSiblingsTag)
        result.writeStringSeq(sorted)
    else:
      result.writeStringSeq(value.pinnedSiblings)
  if version >= 40'u16 and not forFingerprint:
    # The hook admission clauses. Wire form only: it is not part of what the
    # package builds or exports, so the fingerprint never sees it.
    result.writeU32Le(uint32(value.vcsHookAdmissions.len))
    for admission in value.vcsHookAdmissions:
      result.writeString(admission.stage)
      result.writeU32Le(uint32(admission.minSlots))
      result.writeU32Le(uint32(admission.preferredSlots))
      result.writeU32Le(uint32(admission.expectMemMiB))
      result.writeString(admission.lane)

proc importedProvisioningMetadataDigest*(value: ProjectInterface): string =
  ## The realization metadata of the IMPORTED contribution records that
  ## ``interfaceFingerprint`` leaves out (M7 deliverable 4): 64 lower-case
  ## hex over each imported record's full fingerprint-mode encoding --
  ## exactly the bytes the v28 fingerprint hashed for it -- sorted; empty
  ## when the artifact carries no imported record.
  ##
  ## Anything that READS this artifact's realizations and caches the result
  ## keyed on ``interfaceFingerprint`` must also key on this, or a
  ## realization-only change of an imported contribution would be served
  ## the stale result. ``repro_cli_support``'s tool-identity cache key is
  ## such a reader and binds it. The tool uses' OWN realization lists are
  ## bound there by ``toolUseRealizationDigest``.
  var blobs: seq[string] = @[]
  for contribution in value.provisioningContributions:
    if contribution.imported:
      var blob: seq[byte] = @[]
      blob.writeProvisioningContribution(contribution, EnvelopeVersion,
        forFingerprint = true)
      blobs.add(bytesAsKey(blob))
  if blobs.len == 0:
    return ""
  blobs.sort(cmp)
  var payload: seq[byte] = @[]
  payload.writeString(ImportedContributionMetadataTag)
  payload.writeU32Le(uint32(blobs.len))
  for blob in blobs:
    payload.writeString(blob)
  toHex(blake3DomainDigest(payload, hdMetadataEnvelope).bytes).toLowerAscii()

proc toolUseRealizationDigest*(useDef: InterfaceToolUse): string =
  ## Every realization ``useDef`` carries, as 64 lower-case hex: the Nix,
  ## then the tarball, then the Scoop entries, each list in declaration
  ## order, each entry in the codec's fingerprint-mode encoding -- every
  ## field the artifact serialises, with the source location normalised
  ## away.
  ##
  ## ``interfaceFingerprint`` leaves tool-use realizations out (since v13:
  ## a realization change is not an interface change), so anything that
  ## RESOLVES a use and caches the result keyed on the fingerprint must bind
  ## this as well, or a realization-only change of the tool package --
  ## its own ``provisioning``, with no contribution record behind it -- is
  ## served the stale result. ``repro_cli_support``'s tool-identity cache
  ## key is such a reader and binds it (and through it the lowered-graph
  ## key).
  ##
  ## Taken from the encoding rather than from a list of fields so a field
  ## the codec gains is bound without anyone remembering to add it here:
  ## the list this replaces had missed eight (``packageName``, the nixpkgs
  ## ref / rev / NAR hash, ``executableAlias``, ``prunePaths``, ``cpu`` and
  ## ``os``). Declaration order IS bound: the planners take the first
  ## eligible entry of a family, so two orders can realize different
  ## archives. The location is not: moving a declaration realizes nothing
  ## different. The resolution-time ``provisioningPin`` is not either -- it
  ## is not part of the artifact, and callers that pin bind the pins
  ## themselves.
  ##
  ## A tarball record's gem step (v36) names its build tools as tool uses
  ## of their own (``gemBuildUses``), and a tool use's fingerprint
  ## projection omits its realizations, so the record's bytes above carry
  ## each build tool without what it realizes. Those realizations decide
  ## the bytes the step compiles into the prefix (another pkg-config or C
  ## library archive builds another extension), so they are bound here
  ## too, by this same digest of each build tool.
  var payload: seq[byte] = @[]
  payload.writeString(ToolUseRealizationsTag)
  payload.writeU32Le(uint32(useDef.nixProvisioning.len))
  for provisioning in useDef.nixProvisioning:
    payload.writeNixProvisioning(provisioning, EnvelopeVersion,
      forFingerprint = true)
  payload.writeU32Le(uint32(useDef.tarballProvisioning.len))
  for provisioning in useDef.tarballProvisioning:
    payload.writeTarballProvisioning(provisioning, EnvelopeVersion,
      forFingerprint = true)
  payload.writeU32Le(uint32(useDef.scoopProvisioning.len))
  for provisioning in useDef.scoopProvisioning:
    payload.writeScoopProvisioning(provisioning, EnvelopeVersion,
      forFingerprint = true)
  # Appended only when present, so a use without one keeps its digest.
  if useDef.environmentPrefixProvisioning.len > 0:
    payload.writeU32Le(uint32(useDef.environmentPrefixProvisioning.len))
    for provisioning in useDef.environmentPrefixProvisioning:
      payload.writeEnvironmentPrefixProvisioning(provisioning,
        forFingerprint = true)
  # The gem steps' build tools, by their own realization digests: for each
  # tarball entry, in order, whose record declares a step with build tools,
  # its index and each tool's digest in declaration order. Appended only
  # when some entry has one, so every other use keeps its digest. Only a
  # declared step counts (``hasGemClosureStep``): without one, realization
  # never provisions the build tools, and they realize nothing.
  var gemBuildTools: seq[(int, seq[string])] = @[]
  for index, provisioning in useDef.tarballProvisioning:
    if hasGemClosureStep(provisioning) and
        provisioning.gemBuildUses.len > 0:
      var digests: seq[string] = @[]
      for tool in provisioning.gemBuildUses:
        digests.add(toolUseRealizationDigest(tool))
      gemBuildTools.add((index, digests))
  if gemBuildTools.len > 0:
    payload.writeString(GemBuildToolRealizationsTag)
    payload.writeU32Le(uint32(gemBuildTools.len))
    for (index, digests) in gemBuildTools:
      payload.writeU32Le(uint32(index))
      payload.writeStringSeq(digests)
  toHex(blake3DomainDigest(payload, hdMetadataEnvelope).bytes).toLowerAscii()

proc decodeInterfacePayload*(bytes: openArray[byte];
                             version = EnvelopeVersion): ProjectInterface =
  var pos = 0
  result.projectName = readString(bytes, pos)
  result.packageName = readString(bytes, pos)
  if version >= 6'u16:
    result.defaultToolProvisioning = readString(bytes, pos)
  result.publicSignatureDependencies = readStringSeq(bytes, pos)
  result.location = readLocation(bytes, pos)
  let count = readElementCount(bytes, pos, 4)
  result.publicExecutables = newSeq[InterfaceExecutable](count)
  for i in 0 ..< count:
    result.publicExecutables[i] = readExecutable(bytes, pos)
  # v9 added publicLibraries between executables and toolUses. v<9
  # envelopes have no library block — leave the seq empty.
  if version >= 9'u16:
    let libCount = readElementCount(bytes, pos, 4)
    result.publicLibraries = newSeq[InterfaceLibrary](libCount)
    for i in 0 ..< libCount:
      result.publicLibraries[i] = readLibrary(bytes, pos, version)
  # v12 added publicResources between libraries and toolUses. v<12
  # envelopes have no resource block — leave the seq empty.
  if version >= 12'u16:
    let resCount = readElementCount(bytes, pos, 4)
    result.publicResources = newSeq[InterfaceResource](resCount)
    for i in 0 ..< resCount:
      result.publicResources[i] = readResource(bytes, pos)
  # v23 added publicServices + publicActivities between resources and
  # toolUses. v<23 envelopes have neither block — leave both seqs empty.
  if version >= 23'u16:
    let svcCount = readElementCount(bytes, pos, 4)
    result.publicServices = newSeq[InterfaceService](svcCount)
    for i in 0 ..< svcCount:
      result.publicServices[i] = readService(bytes, pos, version)
    let actCount = readElementCount(bytes, pos, 4)
    result.publicActivities = newSeq[InterfaceActivity](actCount)
    for i in 0 ..< actCount:
      result.publicActivities[i] = readActivity(bytes, pos)
  let useCount = readElementCount(bytes, pos, 4)
  result.toolUses = newSeq[InterfaceToolUse](useCount)
  for i in 0 ..< useCount:
    result.toolUses[i] = readToolUse(bytes, pos, version)
  if version >= 14'u16:
    let runtimeUseCount = readElementCount(bytes, pos, 4)
    result.runtimeToolUses = newSeq[InterfaceToolUse](runtimeUseCount)
    for i in 0 ..< runtimeUseCount:
      result.runtimeToolUses[i] = readToolUse(bytes, pos, version)
  if version >= 13'u16:
    let contributionCount = readElementCount(bytes, pos, 4)
    result.provisioningContributions =
      newSeq[InterfaceProvisioningContribution](contributionCount)
    for i in 0 ..< contributionCount:
      result.provisioningContributions[i] =
        readProvisioningContribution(bytes, pos, version)
  # v38 added pinnedSiblings after the contributions; v<38 payloads have no
  # such block, which is a recipe that pins nothing.
  if version >= 38'u16:
    result.pinnedSiblings = readStringSeq(bytes, pos)
  # v40 added the hook admission clauses after the pins.
  if version >= 40'u16:
    let admissionCount = readElementCount(bytes, pos, 4)
    result.vcsHookAdmissions = newSeq[VcsHookAdmissionDef](admissionCount)
    for i in 0 ..< admissionCount:
      result.vcsHookAdmissions[i].stage = readString(bytes, pos)
      result.vcsHookAdmissions[i].minSlots = int(readU32Le(bytes, pos))
      result.vcsHookAdmissions[i].preferredSlots = int(readU32Le(bytes, pos))
      result.vcsHookAdmissions[i].expectMemMiB = int(readU32Le(bytes, pos))
      result.vcsHookAdmissions[i].lane = readString(bytes, pos)
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed, "trailing interface payload bytes")

proc interfaceFingerprint(value: ProjectInterface;
                          version: uint16): ContentDigest =
  # TI3: the InterfaceFingerprint is a projection over the SEMANTIC public
  # contract only. ``forFingerprint = true`` normalises every SourceLocation
  # to a fixed sentinel so a private-impl edit that merely shifts line numbers
  # (a longer driver body, a comment before a ``resourceType`` block) leaves
  # the fingerprint UNCHANGED. The on-disk artifact serialisation
  # (``encodeProjectInterfaceArtifact``) keeps real locations for diagnostics.
  blake3DomainDigest(
    encodeInterfacePayload(value, version, forFingerprint = true),
    hdMetadataEnvelope)

proc interfaceFingerprint*(value: ProjectInterface): ContentDigest =
  interfaceFingerprint(value, EnvelopeVersion)

proc artifactFor*(value: ProjectInterface): ProjectInterfaceArtifact =
  ProjectInterfaceArtifact(
    projectInterface: value,
    interfaceFingerprint: interfaceFingerprint(value))

proc writeEnvelopeHeader(outp: var seq[byte]; kind: InterfaceEnvelopeKind;
                         payloadLength: int) =
  outp.add(EnvelopeMagic)
  outp.writeU16Le(EnvelopeVersion)
  outp.writeU16Le(uint16(ord(kind) + 101))
  outp.writeU32Le(uint32(payloadLength))

proc encodeProjectInterfaceArtifact*(artifact: ProjectInterfaceArtifact): seq[byte] =
  var payload = encodeInterfacePayload(artifact.projectInterface)
  payload.writeDigest(artifact.interfaceFingerprint)
  # v8: ``standardBuildEligible`` lives in the envelope tail, NOT in the
  # fingerprinted payload — see ``encodeInterfacePayload`` for why. v8
  # readers decoding a v7 envelope skip this byte and leave the field
  # as ``false`` (the conservative slow-path default), keeping existing
  # on-disk artifacts loadable without re-extraction.
  payload.writeByte(
    if artifact.projectInterface.standardBuildEligible: 1'u8 else: 0'u8)
  result.writeEnvelopeHeader(iekProjectInterface, payload.len)
  result.add(payload)

proc decodeProjectInterfaceArtifact*(bytes: openArray[
    byte]): ProjectInterfaceArtifact =
  if bytes.len < 12:
    raiseEnvelopeError(eeMalformed, "truncated interface artifact envelope")
  for i in 0 ..< 4:
    if bytes[i] != EnvelopeMagic[i]:
      raiseEnvelopeError(eeUnknownMagic, "unknown interface artifact envelope magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version < 1'u16 or version > EnvelopeVersion:
    # Both versions in the message: a reader newer than this engine wrote the
    # envelope, and the caller that has to say so (the pre-push gate, `repro
    # lock refresh`) only sees this text (`interfaceEnvelopeSkewIn`).
    raiseEnvelopeError(eeUnsupportedVersion,
      unsupportedInterfaceEnvelopeMessage(version))
  let typeId = readU16Le(bytes, pos)
  if typeId != uint16(ord(iekProjectInterface) + 101):
    raiseEnvelopeError(eeUnknownType, "not a project interface artifact")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raiseEnvelopeError(eeMalformed, "interface envelope payload length mismatch")
  # v8 envelopes carry an extra trailing byte for standardBuildEligible
  # past the 34-byte interface fingerprint; older envelopes do not.
  let standardBuildEligibleBytes = if version >= 8'u16: 1 else: 0
  let interfacePayloadLen = payloadLength - 34 - standardBuildEligibleBytes
  if interfacePayloadLen < 0:
    raiseEnvelopeError(eeMalformed, "truncated interface fingerprint")
  let interfacePayloadStart = pos
  result.projectInterface =
    decodeInterfacePayload(bytes.toOpenArray(pos, pos + interfacePayloadLen - 1),
      version)
  pos += interfacePayloadLen
  result.interfaceFingerprint = readDigest(bytes, pos)
  let semanticFingerprint = interfaceFingerprint(result.projectInterface, version)
  # TI3 made interface fingerprints location-independent without changing the
  # v12 wire version. Artifacts written before TI3 therefore carry the digest
  # of the exact (location-bearing) interface payload, while current artifacts
  # carry the normalized semantic digest. Accept either authentic shape so
  # existing caches remain readable; a digest matching neither still fails
  # closed. Hashing the original payload bytes (rather than a re-encoding) also
  # preserves compatibility with every older supported envelope version.
  let legacyWireFingerprint = blake3DomainDigest(
    bytes.toOpenArray(interfacePayloadStart,
      interfacePayloadStart + interfacePayloadLen - 1),
    hdMetadataEnvelope)
  if not skipFingerprintCheck and
      result.interfaceFingerprint != semanticFingerprint and
      result.interfaceFingerprint != legacyWireFingerprint:
    raiseEnvelopeError(eeMalformed, "interface fingerprint mismatch")
  if version >= 8'u16:
    result.projectInterface.standardBuildEligible =
      readByte(bytes, pos) != 0'u8
  # Last, so that a damaged artifact fails as one and only a whole artifact
  # is refused for its lane.
  for admission in result.projectInterface.vcsHookAdmissions:
    if not isHookAdmissionLane(admission.lane):
      var refused = newException(HookAdmissionLaneError,
        "the hook admission lane " & strutils.escape(admission.lane) &
        " may hold letters, digits, '-', '_' and '.' only")
      refused.kind = eeMalformed
      raise refused

proc encodeProviderCompileArtifact*(artifact: ProviderCompileArtifact): seq[byte] =
  var payload: seq[byte] = @[]
  payload.writeStringSeq(artifact.inputSources)
  payload.writeString(artifact.outputBinaryPath)
  payload.writeStringSeq(artifact.compilerCommand)
  payload.writeString($artifact.compileEdge.actionSpec.process.cwd)
  payload.writeStringSeq(artifact.compileEdge.declaredInputs)
  payload.writeStringSeq(artifact.compileEdge.declaredOutputs)
  payload.writeDigest(artifact.compileEdge.actionFingerprint)
  payload.writeExecutionResult(artifact.executionResult)
  payload.writeDigest(artifact.interfaceFingerprint)
  payload.writeDigest(artifact.providerFingerprint)
  payload.writeDigest(artifact.outputBinaryFingerprint)
  result.writeEnvelopeHeader(iekProviderCompile, payload.len)
  result.add(payload)

proc decodeProviderCompileArtifact*(bytes: openArray[
    byte]): ProviderCompileArtifact =
  if bytes.len < 12:
    raiseEnvelopeError(eeMalformed, "truncated provider compile envelope")
  for i in 0 ..< 4:
    if bytes[i] != EnvelopeMagic[i]:
      raiseEnvelopeError(eeUnknownMagic, "unknown provider compile envelope magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version < 12'u16 or version > EnvelopeVersion:
    raiseEnvelopeError(eeUnsupportedVersion, "unsupported provider compile envelope version")
  let typeId = readU16Le(bytes, pos)
  if typeId != uint16(ord(iekProviderCompile) + 101):
    raiseEnvelopeError(eeUnknownType, "not a provider compile artifact")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raiseEnvelopeError(eeMalformed, "provider compile payload length mismatch")
  result.inputSources = readStringSeq(bytes, pos)
  result.outputBinaryPath = readString(bytes, pos)
  result.compilerCommand = readStringSeq(bytes, pos)
  let processCwd = readString(bytes, pos)
  let declaredInputs = readStringSeq(bytes, pos)
  let declaredOutputs = readStringSeq(bytes, pos)
  let actionFingerprint = readDigest(bytes, pos)
  result.executionResult = readExecutionResult(bytes, pos)
  result.interfaceFingerprint = readDigest(bytes, pos)
  result.providerFingerprint = readDigest(bytes, pos)
  result.outputBinaryFingerprint = readDigest(bytes, pos)
  result.compileEdge = providerCompileEdge(
    result.inputSources,
    result.outputBinaryPath,
    result.compilerCommand,
    result.interfaceFingerprint,
    result.providerFingerprint,
    workDir = processCwd,
    knownActionFingerprint = some(actionFingerprint))
  result.compileEdge.declaredInputs = declaredInputs
  result.compileEdge.declaredOutputs = declaredOutputs
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed, "trailing provider compile payload bytes")

proc toByteString(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

proc fromByteString(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i, ch in text:
    result[i] = byte(ord(ch))

proc writeInterfaceArtifact*(path: string; artifact: ProjectInterfaceArtifact) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), toByteString(encodeProjectInterfaceArtifact(artifact)))

proc readInterfaceArtifact*(path: string): ProjectInterfaceArtifact =
  decodeProjectInterfaceArtifact(fromByteString(readFile(extendedPath(path))))

proc writeInterfaceArtifactRecipeRelative*(path: string;
    artifact: ProjectInterfaceArtifact; recipeDir: string;
    anchors: openArray[string]) =
  ## Write `artifact` with every source location outside `anchors` named
  ## relative to `recipeDir` (`repro_core/relocation`). This is the form the
  ## recipe-relative extraction edge produces, so the bytes it caches
  ## describe whichever copy of the recipe restores them; a reader rebases
  ## them with `readInterfaceArtifactRebased`.
  ##
  ## The stored interface fingerprint is recomputed over the relative form.
  ## `SourceLocation`s never reach it, but a nix `expressionFile` does (the
  ## DSL absolutises it against the declaring file), so the digest the
  ## runner computed names the PRODUCING copy; the relative form's digest is
  ## the same at every copy and verifies a plain decode of these bytes.
  locationBase = absolutePath(recipeDir)
  locationAnchors = effectiveAnchors(locationBase, anchors)
  locationsRelative = true
  try:
    var relative = artifact
    relative.interfaceFingerprint =
      interfaceFingerprint(artifact.projectInterface)
    writeInterfaceArtifact(path, relative)
  finally:
    locationBase = ""
    locationAnchors = @[]
    locationsRelative = false

proc readInterfaceArtifactRebased*(path, recipeDir: string):
    ProjectInterfaceArtifact =
  ## Read an artifact written by `writeInterfaceArtifactRecipeRelative`,
  ## resolving its relative source locations (and relative nix
  ## `expressionFile`s) against `recipeDir` — the recipe as it lies at THIS
  ## location.
  ##
  ## The bytes are decoded twice. The first, plain decode verifies the
  ## stored fingerprint against the form it was computed over (the relative
  ## one, `writeInterfaceArtifactRecipeRelative`). The second rebases, and
  ## the result carries the fingerprint of the rebased interface: the one a
  ## plain extraction at this location computes, and the one a plain decode
  ## of the caller's re-encoded copy verifies.
  let bytes = fromByteString(readFile(extendedPath(path)))
  discard decodeProjectInterfaceArtifact(bytes)
  locationBase = absolutePath(recipeDir)
  locationsRelative = false
  skipFingerprintCheck = true
  try:
    result = decodeProjectInterfaceArtifact(bytes)
  finally:
    locationBase = ""
    skipFingerprintCheck = false
  result.interfaceFingerprint = interfaceFingerprint(result.projectInterface)

proc writeProviderCompileArtifact*(path: string;
    artifact: ProviderCompileArtifact) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), toByteString(encodeProviderCompileArtifact(artifact)))

proc readProviderCompileArtifact*(path: string): ProviderCompileArtifact =
  decodeProviderCompileArtifact(fromByteString(readFile(extendedPath(path))))

proc writeFileStamp(outp: var seq[byte]; stamp: FileStamp) =
  outp.writeString(stamp.path)
  outp.writeByte(byte(ord(stamp.kind)))
  outp.writeU64Le(stamp.sizeBytes)
  outp.writeU64Le(stamp.mtimeNs)

proc readFileStamp(bytes: openArray[byte]; pos: var int): FileStamp =
  result.path = readString(bytes, pos)
  let kind = readByte(bytes, pos)
  if kind > byte(ord(fskOther)):
    raiseEnvelopeError(eeMalformed, "invalid file stamp kind")
  result.kind = FileStampKind(kind)
  result.sizeBytes = readU64Le(bytes, pos)
  result.mtimeNs = readU64Le(bytes, pos)

proc writeFileStamps(outp: var seq[byte]; stamps: openArray[FileStamp]) =
  outp.writeU32Le(uint32(stamps.len))
  for stamp in stamps:
    outp.writeFileStamp(stamp)

proc readFileStamps(bytes: openArray[byte]; pos: var int): seq[FileStamp] =
  let count = readElementCount(bytes, pos, 4)
  result = newSeq[FileStamp](count)
  for i in 0 ..< count:
    result[i] = readFileStamp(bytes, pos)

proc writeInterfaceContext(outp: var seq[byte];
                           context: InterfaceExtractionContext) =
  outp.writeString(context.modulePath)
  outp.writeString(context.workDir)
  outp.writeString(context.nimCompiler)
  outp.writeStringSeq(context.libPathFlags)
  outp.writeString(context.reproLibFingerprint)
  outp.writeStringSeq(context.sources)

proc readInterfaceContext(bytes: openArray[byte]; pos: var int):
    InterfaceExtractionContext =
  result.modulePath = readString(bytes, pos)
  result.workDir = readString(bytes, pos)
  result.nimCompiler = readString(bytes, pos)
  result.libPathFlags = readStringSeq(bytes, pos)
  result.reproLibFingerprint = readString(bytes, pos)
  result.sources = readStringSeq(bytes, pos)

proc encodeInterfaceExtractionCacheRecord(
    record: InterfaceExtractionCacheRecord): seq[byte] =
  result.writeString(InterfaceExtractionCacheRecordMagic)
  result.writeInterfaceContext(record.context)
  result.writeFileStamps(record.sourceStamps)
  result.writeFileStamps(record.reproLibStamps)
  result.writeDigest(record.inputFingerprint)

proc decodeInterfaceExtractionCacheRecord(bytes: openArray[byte]):
    InterfaceExtractionCacheRecord =
  var pos = 0
  let magic = readString(bytes, pos)
  if magic != InterfaceExtractionCacheRecordMagic:
    raiseEnvelopeError(eeUnknownType, "not an interface extraction cache record")
  result.context = readInterfaceContext(bytes, pos)
  result.sourceStamps = readFileStamps(bytes, pos)
  result.reproLibStamps = readFileStamps(bytes, pos)
  result.inputFingerprint = readDigest(bytes, pos)
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed,
      "trailing interface extraction cache bytes")

proc encodeProviderFreshnessCacheRecord(
    record: ProviderFreshnessCacheRecord): seq[byte] =
  result.writeString(ProviderFreshnessCacheRecordMagic)
  result.writeString(record.modulePath)
  result.writeString(record.workDir)
  result.writeString(record.outputBinaryPath)
  result.writeFileStamps(record.sourceStamps)
  result.writeFileStamps(record.reproLibStamps)
  result.writeFileStamp(record.outputBinaryStamp)
  result.writeDigest(record.interfaceFingerprint)
  result.writeDigest(record.providerFingerprint)
  result.writeString(record.reproLibFingerprint)
  result.writeDigest(record.outputBinaryFingerprint)

proc decodeProviderFreshnessCacheRecord(bytes: openArray[byte]):
    ProviderFreshnessCacheRecord =
  var pos = 0
  let magic = readString(bytes, pos)
  if magic != ProviderFreshnessCacheRecordMagic:
    raiseEnvelopeError(eeUnknownType, "not a provider freshness cache record")
  result.modulePath = readString(bytes, pos)
  result.workDir = readString(bytes, pos)
  result.outputBinaryPath = readString(bytes, pos)
  result.sourceStamps = readFileStamps(bytes, pos)
  result.reproLibStamps = readFileStamps(bytes, pos)
  result.outputBinaryStamp = readFileStamp(bytes, pos)
  result.interfaceFingerprint = readDigest(bytes, pos)
  result.providerFingerprint = readDigest(bytes, pos)
  result.reproLibFingerprint = readString(bytes, pos)
  result.outputBinaryFingerprint = readDigest(bytes, pos)
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed, "trailing provider freshness cache bytes")

proc toInterfaceParam(param: CliParamDef): InterfaceParam =
  InterfaceParam(
    name: param.name,
    nimType: param.nimType,
    kind: if param.kind == cpkPositional: ipkPositional else: ipkFlag,
    position: param.position,
    alias: param.alias,
    required: param.required,
    location: SourceLocation(file: param.ext.sourceFile, line: param.ext.sourceLine))

proc toInterfaceNixProvisioning(packageName: string;
                                provisioning: NixPackageProvisioningDef;
                                contributor = ""):
    InterfaceNixProvisioning =
  InterfaceNixProvisioning(
    packageName: packageName,
    contributor: contributor,
    selector: provisioning.selector,
    executablePath: provisioning.executablePath,
    expressionFile: provisioning.expressionFile,
    nixpkgsRef: provisioning.nixpkgsRef,
    nixpkgsRev: provisioning.nixpkgsRev,
    nixpkgsNarHash: provisioning.nixpkgsNarHash,
    packageId: provisioning.packageId,
    lockIdentity: provisioning.lockIdentity,
    version: provisioning.version,
    location: SourceLocation(file: provisioning.sourceFile,
      line: provisioning.sourceLine))

proc inlinedClosureEntries(provisioning: TarballProvisioningDef):
    seq[ClosureEntry] =
  ## The parsed content of ``provisioning``'s closure manifest, for the
  ## record that will be PUBLISHED (envelope v34): a consumer of the artifact
  ## cannot open the file, so the entries must travel in the record.
  ##
  ## A def that already carries inlined lines (it was rebuilt from a
  ## published artifact) is parsed from them and the file is never opened. A
  ## def with a manifest path reads the file, resolved the way realization
  ## resolves it: absolute as written, else beside the declaring file, else
  ## against the working directory. A missing file yields no entries here; the
  ## publisher refuses such a record.
  if provisioning.closureEntries.len > 0:
    return parseClosureManifestText(provisioning.closureEntries.join("\n"),
      "inlined closure entries of " & provisioning.url)
  if provisioning.closureManifest.len == 0:
    return @[]
  let declared = provisioning.closureManifest
  let path =
    if declared.isAbsolute: declared
    elif provisioning.sourceFile.len > 0:
      parentDir(provisioning.sourceFile) / declared
    else: declared
  # A lift that cannot see the file (a prebuilt provider read away from its
  # checkout) leaves the entries empty and keeps the realize-time error it
  # always had; the PUBLISHER refuses such a record instead, because a
  # published record without its entries cannot be realized by a consumer
  # (``catalog_publication``).
  if not fileExists(extendedPath(path)):
    return @[]
  parseClosureManifestText(readFile(extendedPath(path)), path)

proc declaredManifestPath(provisioning: TarballProvisioningDef;
                          declared: string): string =
  ## A manifest a record names, resolved the way realization resolves it:
  ## absolute as written, else beside the declaring file, else as written.
  if declared.isAbsolute: declared
  elif provisioning.sourceFile.len > 0:
    parentDir(provisioning.sourceFile) / declared
  else: declared

proc inlinedGemEntries(provisioning: TarballProvisioningDef):
    seq[GemClosureEntry] =
  ## The parsed content of ``provisioning``'s gem manifest, inlined into the
  ## record as ``inlinedClosureEntries`` inlines a closure: a consumer of the
  ## artifact cannot open the file. A malformed manifest is refused here,
  ## naming the file and line, so a recipe that would fail to realize fails
  ## to compile instead. A missing file yields no entries; realization then
  ## reports it.
  if provisioning.gemClosure.len == 0:
    return @[]
  let path = declaredManifestPath(provisioning, provisioning.gemClosure)
  if not fileExists(extendedPath(path)):
    return @[]
  parseGemClosureManifestText(readFile(extendedPath(path)), path)

proc toInterfaceToolUse(useDef: PackageUseDef;
                        packages: openArray[PackageDef];
                        depth: int): InterfaceToolUse

proc gemBuildToolUses(provisioning: TarballProvisioningDef;
                      packages: openArray[PackageDef];
                      depth: int): seq[InterfaceToolUse] =
  ## The gem step's build tools, each resolved into a tool use carrying its
  ## package's own realizations, as a ``uses:`` entry is. A build tool whose
  ## own record declares another gem step is refused: a step's tools are
  ## provisioned packages, not further SDKs built by steps.
  for selector in provisioning.gemBuildUses:
    if depth > 0:
      raise newException(ValueError, "tool-resolution failed: the gem " &
        "build tool " & selector & " itself declares a gem-closure step " &
        "(" & provisioning.sourceFile & ":" & $provisioning.sourceLine &
        "); a gem step's build tools are plain provisioned packages")
    result.add(toInterfaceToolUse(PackageUseDef(rawConstraint: selector,
      packageSelector: selector, executableName: selector,
      sourceFile: provisioning.sourceFile,
      sourceLine: provisioning.sourceLine), packages, depth + 1))

proc toInterfaceTarballProvisioning(packageName: string;
                                    provisioning: TarballProvisioningDef;
                                    contributor = "";
                                    packages: openArray[PackageDef] = [];
                                    depth = 0):
    InterfaceTarballProvisioning =
  result = InterfaceTarballProvisioning(
    packageName: packageName,
    contributor: contributor,
    url: provisioning.url,
    mirrors: provisioning.mirrors,
    sha256: provisioning.sha256,
    archiveType: provisioning.archiveType,
    executablePath: provisioning.executablePath,
    executableAlias: provisioning.executableAlias,
    prunePaths: provisioning.prunePaths,
    nonRedistributable: provisioning.nonRedistributable,
    launcher: provisioning.launcher,
    closureManifest: provisioning.closureManifest,
    closureEntries: inlinedClosureEntries(provisioning),
    gemClosure: provisioning.gemClosure,
    gemEntries: inlinedGemEntries(provisioning),
    gemSubstitutions: provisioning.gemSubstitutions,
    detail: provisioning.detail,
    stripComponents: provisioning.stripComponents,
    packageId: provisioning.packageId,
    lockIdentity: provisioning.lockIdentity,
    cpu: provisioning.cpu,
    os: provisioning.os,
    location: SourceLocation(file: provisioning.sourceFile,
      line: provisioning.sourceLine))
  for item in provisioning.gemBuildArgs:
    result.gemBuildArgs.add(GemBuildArgs(gem: item[0], args: item[1]))
  if provisioning.gemBuildUses.len > 0:
    result.gemBuildUses = gemBuildToolUses(provisioning, packages, depth)

proc toInterfaceScoopProvisioning(packageName: string;
                                  provisioning: ScoopProvisioningDef;
                                  contributor = ""):
    InterfaceScoopProvisioning =
  InterfaceScoopProvisioning(
    packageName: packageName,
    contributor: contributor,
    bucket: provisioning.bucket,
    app: provisioning.app,
    version: provisioning.version,
    preferredVersion: provisioning.preferredVersion,
    manifestChecksum: provisioning.manifestChecksum,
    manifestUrl: provisioning.manifestUrl,
    executablePath: provisioning.executablePath,
    requiresExecutionProfileChecksum:
      provisioning.requiresExecutionProfileChecksum,
    packageId: provisioning.packageId,
    lockIdentity: provisioning.lockIdentity,
    location: SourceLocation(file: provisioning.sourceFile,
      line: provisioning.sourceLine))

proc toInterfaceHomebrewProvisioning(packageName: string;
    provisioning: HomebrewProvisioningDef; contributor: string):
    InterfaceHomebrewProvisioning =
  InterfaceHomebrewProvisioning(
    packageName: packageName,
    contributor: contributor,
    kind: provisioning.kind,
    token: provisioning.token,
    tap: provisioning.tap,
    location: SourceLocation(file: provisioning.sourceFile,
      line: provisioning.sourceLine))

proc toInterfaceToolUse(useDef: PackageUseDef;
                        packages: openArray[PackageDef];
                        depth: int): InterfaceToolUse =
  result = InterfaceToolUse(
    rawConstraint: useDef.rawConstraint,
    packageSelector: useDef.packageSelector,
    executableName: useDef.executableName,
    policyPath: useDef.policyPath,
    depKind: useDef.depKind,
    location: SourceLocation(file: useDef.sourceFile, line: useDef.sourceLine))
  for pkg in packages:
    if pkg.packageName == useDef.packageSelector:
      if pkg.platformsDeclared and not result.platformsDeclared:
        result.platformsDeclared = true
        result.platformsMessage = pkg.platformsMessage
        for constraint in pkg.declaredPlatforms:
          result.declaredPlatforms.add(InterfaceDeclaredPlatform(
            cpu: constraint.cpu, os: constraint.os))
      for provisioning in pkg.nixProvisioning:
        result.nixProvisioning.add(toInterfaceNixProvisioning(pkg.packageName,
          provisioning))
      for provisioning in pkg.tarballProvisioning:
        result.tarballProvisioning.add(toInterfaceTarballProvisioning(
          pkg.packageName, provisioning, packages = packages,
          depth = depth))
      for provisioning in pkg.scoopProvisioning:
        result.scoopProvisioning.add(toInterfaceScoopProvisioning(
          pkg.packageName, provisioning))
      for provisioning in pkg.environmentPrefixProvisioning:
        result.environmentPrefixProvisioning.add(
          InterfaceEnvironmentPrefixProvisioning(
            packageName: pkg.packageName,
            variable: provisioning.variable,
            libraries: provisioning.libraries,
            headers: provisioning.headers,
            location: SourceLocation(file: provisioning.sourceFile,
                                     line: provisioning.sourceLine)))
      # When the package declares an ``executable`` whose exportName
      # matches the use selector and renames the binary via ``name:``
      # (e.g. ``package foundry: executable foundry: name: "forge"``),
      # propagate that binary basename as the use's executableName so
      # path-mode tool resolution probes for ``forge[.exe]`` instead of
      # the non-existent ``foundry[.exe]`` derived from the selector.
      # The default executableName (= selector) is preserved when no
      # such executable is declared, keeping existing single-binary
      # packages (cargo, gcc, nim, ...) unchanged.
      for exe in pkg.executables:
        if exe.exportName == useDef.executableName and
            exe.binaryName.len > 0 and
            exe.binaryName != useDef.executableName:
          result.executableName = exe.binaryName
          break

proc toInterfaceToolUse(useDef: PackageUseDef;
                        packages: openArray[PackageDef]): InterfaceToolUse =
  toInterfaceToolUse(useDef, packages, 0)

proc normalizedInterfaceFingerprint(value: string): string =
  result = value.strip().toLowerAscii()
  for prefix in ["blake3-256:", "blake3:", "b3:"]:
    if result.startsWith(prefix):
      return result[prefix.len .. ^1]

proc toInterfaceProvisioningContribution(contribution:
    ProvisioningContributionDef; targetFingerprint: string):
    InterfaceProvisioningContribution =
  result = InterfaceProvisioningContribution(
    targetPackage: contribution.targetPackage,
    targetInterfaceFingerprint: targetFingerprint,
    contributor: contribution.contributor,
    developInterface: contribution.developInterface,
    location: SourceLocation(file: contribution.sourceFile,
      line: contribution.sourceLine))
  for provisioning in contribution.nixProvisioning:
    result.nixProvisioning.add(toInterfaceNixProvisioning(
      contribution.targetPackage, provisioning, contribution.contributor))
  for provisioning in contribution.tarballProvisioning:
    # A gem-closure step is declared on a package's own tarball record. A
    # contribution reaches a consumer through a stub that reconstructs the
    # record field by field (``emitLiftedExtensionTypes``), and its build tools
    # would have to be resolved against the consumer's packages; neither is
    # done, so the declaration is refused rather than carried half-way.
    if provisioning.gemClosure.len > 0 or provisioning.gemBuildUses.len > 0:
      raise newException(ValueError, "tool-resolution failed: the " &
        "provisioning contribution of " & contribution.targetPackage &
        " by " & contribution.contributor & " (" & provisioning.sourceFile &
        ":" & $provisioning.sourceLine & ") declares a gem-closure step; " &
        "declare it on the package's own tarball record instead")
    result.tarballProvisioning.add(toInterfaceTarballProvisioning(
      contribution.targetPackage, provisioning, contribution.contributor))
  for provisioning in contribution.scoopProvisioning:
    result.scoopProvisioning.add(toInterfaceScoopProvisioning(
      contribution.targetPackage, provisioning, contribution.contributor))
  for provisioning in contribution.homebrewProvisioning:
    result.homebrewProvisioning.add(toInterfaceHomebrewProvisioning(
      contribution.targetPackage, provisioning, contribution.contributor))

proc toProjectInterface*(pkg: PackageDef;
                         packages: openArray[PackageDef] = [];
                         contributions:
                           openArray[ProvisioningContributionDef] = []):
    ProjectInterface =
  result.projectName = pkg.packageName
  result.packageName = pkg.packageName
  result.defaultToolProvisioning = pkg.defaultToolProvisioning
  result.publicSignatureDependencies = pkg.publicSignatureDependencies
  result.pinnedSiblings = pkg.pinnedSiblings
  result.vcsHookAdmissions = pkg.vcsHookAdmissions
  result.location = SourceLocation(file: pkg.sourceFile, line: pkg.sourceLine)
  # NLF-M8 — `PackageDef.toolUses` is no longer the concatenation of the
  # three dependency lists (`allToolUses` is), so the union is taken HERE.
  # `ProjectInterface.toolUses` keeps exactly the content it had, byte for
  # byte and in the same order, because the ~14 tool-PATH sites downstream
  # read it and this change is not theirs.
  for useDef in pkg.allToolUses():
    result.toolUses.add(toInterfaceToolUse(useDef, packages))
  for useDef in pkg.runtimeDeps:
    result.runtimeToolUses.add(toInterfaceToolUse(useDef, packages))
  for exe in pkg.executables:
    var normalizedExe = InterfaceExecutable(
      exportName: exe.exportName,
      binaryName: exe.binaryName,
      location: SourceLocation(file: exe.sourceFile, line: exe.sourceLine))
    for cmd in exe.commands:
      var normalizedCmd = InterfaceCommand(
        name: cmd.name,
        providerEntrypointId: cmd.ext.providerEntrypointId,
        location: SourceLocation(file: cmd.ext.sourceFile, line: cmd.ext.sourceLine))
      for param in cmd.params:
        normalizedCmd.params.add(toInterfaceParam(param))
      normalizedExe.commands.add(normalizedCmd)
    result.publicExecutables.add(normalizedExe)
  for lib in pkg.libraries:
    result.publicLibraries.add(InterfaceLibrary(
      name: lib.name,
      kind: lib.kind,
      exportedPath: lib.exportedPath,
      location: SourceLocation(file: lib.sourceFile, line: lib.sourceLine),
      sourceGitlinks: lib.sourceGitlinks))
  # RP4 (Provider-Runtime-Protocol-v1 §5): fold every ``resourceType``
  # declaration into the interface. Resource types are declared at
  # module scope (like ``registerResourceProvider``), not lexically
  # inside a ``package`` block, so they live in a module-global registry
  # rather than on ``PackageDef``; the extractor attributes the whole
  # set to the (single) project being lifted. ``determinismOrd`` maps
  # ordinal-for-ordinal onto ``InterfaceResourceDeterminism`` (both
  # enums share the rdStrong=0 … rdVolatile=3 ordering).
  for rt in registeredResourceTypeInterfaces():
    var res = InterfaceResource(
      typeId: rt.typeId,
      determinism: InterfaceResourceDeterminism(rt.determinismOrd),
      entrypoints: InterfaceResourceEntrypoints(
        identity: rt.identityEntrypoint,
        digest: rt.digestEntrypoint,
        observe: rt.observeEntrypoint,
        plan: rt.planEntrypoint,
        apply: rt.applyEntrypoint),
      location: SourceLocation(file: rt.sourceFile, line: rt.sourceLine))
    for attr in rt.attributes:
      res.attributes.add(InterfaceResourceAttr(
        name: attr.name,
        nimType: attr.nimType,
        location: SourceLocation(file: attr.sourceFile,
          line: attr.sourceLine)))
    result.publicResources.add(res)
  # Shared-Development-Services L3 (§3): fold this package's dev-env
  # service and activity SIGNATURES into the interface.
  #
  # Filtered on ``packageName``, unlike the resource fold above. A
  # ``resourceType`` is declared at module scope and cannot be attributed
  # to a package, so the extractor hands the whole registry to whichever
  # project is being lifted; a ``service``/``activity`` is declared
  # lexically INSIDE a ``package`` block, the registration carries the
  # declaring package, and attributing it exactly is both possible and
  # necessary — a test module (or a sibling shim ``include``) that expands
  # two ``package`` blocks must not lift one package's services onto the
  # other's contract.
  for svc in registeredServiceInterfaces():
    if svc.packageName != pkg.packageName:
      continue
    result.publicServices.add(InterfaceService(
      name: svc.name,
      activityName: svc.activityName,
      handleType: svc.handleType,
      # L4: ordinal-for-ordinal, the way ``determinismOrd`` is mapped
      # above. The two enum pairs are kept in step by the static asserts
      # beside ``InterfaceServiceIdentityMode``'s declaration, so a
      # reorder of either is a build error rather than a silently
      # re-mapped identity.
      identityMode: InterfaceServiceIdentityMode(ord(svc.identityKind)),
      identityStableId: svc.identityStableId,
      scope: InterfaceServiceScope(ord(svc.scope)),
      # L6: carried verbatim. No enum mapping and so no drift assert —
      # it is a number the author declared, and 0 means undeclared on
      # both sides.
      compatibilityMajor: svc.compatibilityMajor,
      # D-SS11: carried verbatim, like the major. Bare names, so the
      # consumer's spelling at the resolver and the owner's spelling at
      # `converge` are the same string and a refusal can name it back.
      contributionPoints: svc.contributionPoints,
      location: SourceLocation(file: svc.sourceFile, line: svc.sourceLine)))
  for act in registeredActivityInterfaces():
    if act.packageName != pkg.packageName:
      continue
    var lifted = InterfaceActivity(
      name: act.name,
      handleType: act.handleType,
      services: act.services,
      location: SourceLocation(file: act.sourceFile, line: act.sourceLine))
    for param in act.params:
      lifted.params.add(InterfaceActivityParam(
        name: param.name,
        nimType: param.nimType,
        location: SourceLocation(file: param.sourceFile,
          line: param.sourceLine)))
    for key in act.config:
      lifted.config.add(InterfaceConfigKey(
        name: key.name,
        nimType: key.nimType,
        defaultRepr: key.defaultRepr,
        hasDefault: key.hasDefault,
        description: key.description,
        location: SourceLocation(file: key.sourceFile,
          line: key.sourceLine)))
    result.publicActivities.add(lifted)

  if contributions.len > 0:
    for contribution in contributions:
      var targetFound = false
      var targetFingerprint = ""
      var activeFingerprints: seq[string] = @[]
      let pinnedFingerprint = normalizedInterfaceFingerprint(
        contribution.targetInterfaceFingerprint)
      for targetPkg in packages:
        if targetPkg.packageName == contribution.targetPackage:
          targetFound = true
          let targetInterface = toProjectInterface(targetPkg, packages, [])
          let candidateFingerprint = toHex(
            interfaceFingerprint(targetInterface).bytes).toLowerAscii()
          if activeFingerprints.find(candidateFingerprint) < 0:
            activeFingerprints.add(candidateFingerprint)
          if contribution.developInterface:
            if targetFingerprint.len == 0:
              targetFingerprint = candidateFingerprint
          elif candidateFingerprint == pinnedFingerprint:
            targetFingerprint = candidateFingerprint
      if not targetFound:
        # A thin catalog may be inspected before its target repository is
        # materialized. Preserve the pinned identity; the consuming resolver
        # validates it once the canonical package interface is present.
        targetFingerprint = pinnedFingerprint
      elif contribution.developInterface and activeFingerprints.len > 1:
        raise newException(ValueError,
          "ambiguous package interface for development contribution \"" &
          contribution.targetPackage & "\" from \"" &
          contribution.contributor & "\": active fingerprints " &
          activeFingerprints.join(", ") &
          "; publish an explicit interfaceFingerprint")
      elif not contribution.developInterface and targetFingerprint.len == 0:
        raise newException(ValueError,
          "provisioning contribution interface mismatch for package \"" &
          contribution.targetPackage & "\" from \"" &
          contribution.contributor & "\": expected " &
          contribution.targetInterfaceFingerprint & ", active " &
          activeFingerprints.join(", "))
      let projected = toInterfaceProvisioningContribution(contribution,
        targetFingerprint)
      result.provisioningContributions.add(projected)
      for useDef in result.toolUses.mitems:
        if useDef.packageSelector != contribution.targetPackage:
          continue
        useDef.nixProvisioning.add(projected.nixProvisioning)
        useDef.tarballProvisioning.add(projected.tarballProvisioning)
        useDef.scoopProvisioning.add(projected.scoopProvisioning)
        # ``projected.homebrewProvisioning`` is deliberately NOT added: a
        # Homebrew record is a bridge record for consumers that install
        # through Homebrew themselves (the Nix helper library), not a way
        # Reprobuild realizes the package. Leaving it out of the tool use is
        # what keeps every selection policy from picking it
        # (Provisioning-Contributions.md §"Homebrew bridge records").

proc canonicalPackageInterfaceFingerprint*(pkg: PackageDef;
    packages: openArray[PackageDef] = []): string =
  toHex(interfaceFingerprint(toProjectInterface(pkg, packages, [])).bytes).
    toLowerAscii()

proc sameSourceFile(a, b: string): bool =
  if a.len == 0 or b.len == 0:
    return false
  try:
    if sameFile(a, b):
      return true
  except CatchableError:
    discard
  let rawA = a.replace('\\', '/')
  let rawB = b.replace('\\', '/')
  if rawA == rawB or rawA.endsWith("/" & rawB) or rawB.endsWith("/" & rawA):
    return true
  try:
    os.normalizedPath(expandFilename(a)) ==
      os.normalizedPath(expandFilename(b))
  except CatchableError:
    a == b

proc sourceFileWithinProject(sourceFile, rootSourceFile: string): bool =
  ## Package modules imported from below the root recipe are part of the same
  ## project interface. Imported stdlib and sibling-repository packages are
  ## deliberately excluded.
  if sourceFile.len == 0 or rootSourceFile.len == 0:
    return false
  try:
    let projectRoot = os.normalizedPath(absolutePath(
      parentDir(rootSourceFile))).replace('\\', '/')
    let candidate = os.normalizedPath(
      absolutePath(sourceFile)).replace('\\', '/')
    let rootPrefix = projectRoot.strip(
      leading = false, trailing = true, chars = {'/'}) & "/"
    when defined(windows):
      candidate.toLowerAscii().startsWith(rootPrefix.toLowerAscii())
    else:
      candidate.startsWith(rootPrefix)
  except CatchableError:
    false

const
  RegisteredStandardConventionToolchains* = ["nim", "rust", "rustc", "cargo",
    "go",
    "python3", "python", "uv",
    "node", "typescript", "tsx", "swc", "esbuild",
    "gcc", "clang", "make", "ar", "autoconf", "automake",
    "cmake", "ninja", "meson",
    "java", "jdk", "javac", "mvn", "maven",
    "gradle", "kotlin",
    "dotnet", "dotnet-sdk", "csharp",
    "swift", "swiftc", "swiftpm",
    "gfortran", "fortran",
    "zig",
    "d", "dmd", "ldc2", "gdc",
    "ada", "gnat", "gnatmake",
    "pascal", "fpc", "freepascal",
    "crystal", "shards",
    "erlang", "erl", "rebar3",
    "elixir", "mix",
    "ocaml", "ocamlc", "ocamlopt", "ocamlfind", "dune",
    "haskell", "ghc", "cabal", "cabal-install",
    "ruby", "bundler",
    "php", "composer"]
    ## Toolchain names whose presence in ``uses:`` makes a package
    ## ``executable``/``library`` declaration safe to route through the
    ## Tier 2b standard provider. This list MUST stay in sync with the
    ## conventions registered in
    ## ``apps/repro-standard-provider/repro_standard_provider.nim``.
    ## ``"rust"`` and ``"cargo"`` both route to the same Rust convention
    ## plugin (M4) — the Rust convention's ``recognize`` matches either
    ## token in ``uses:``. ``"go"`` (M5) routes to the Go convention plugin
    ## which keys on the ``go.mod`` + ``main.go`` layout. ``"python3"`` /
    ## ``"python"`` / ``"uv"`` (M15) route to the Python convention plugin
    ## which keys on ``pyproject.toml`` + a recognised PEP 517 build
    ## backend (hatchling / flit_core / setuptools). ``"gcc"`` / ``"clang"``
    ## / ``"make"`` / ``"ar"`` (M17) route to the C/C++ Make convention;
    ## ``"autoconf"`` / ``"automake"`` (M17) route to the C/C++ Autotools
    ## convention which keys on ``configure.ac`` + ``Makefile.am`` at the
    ## project root. ``"cmake"`` (M38) routes to the C/C++ CMake (Tier 2b)
    ## convention which keys on ``CMakeLists.txt`` at the project root.
    ## ``"meson"`` (M39) routes to the C/C++ Meson (Tier 2b) convention
    ## which keys on ``meson.build`` at the project root.
    ## ``"java"`` / ``"jdk"`` / ``"javac"`` / ``"mvn"`` / ``"maven"`` (M40)
    ## route to the Java + Maven (Tier 2b) convention which keys on
    ## ``pom.xml`` at the project root; recognition additionally requires
    ## both halves (a JDK token AND a Maven token) in ``uses:``.
    ## ``"gradle"`` / ``"kotlin"`` (M41) route to the Kotlin + Gradle
    ## (Tier 2b) convention which keys on ``build.gradle.kts`` (or
    ## ``build.gradle``) at the project root; recognition additionally
    ## requires both halves (a JDK token AND a Gradle/Kotlin token) in
    ## ``uses:`` AND the absence of ``pom.xml`` at the root (defers to
    ## the M40 Maven convention when both manifests coexist).
    ## ``"dotnet"`` / ``"dotnet-sdk"`` / ``"csharp"`` (M42) route to the
    ## C# + .NET (Tier 2b) convention which keys on a single ``*.csproj``
    ## at the project root + a ``packages.lock.json`` (HARD precondition).
    ## ``"swift"`` / ``"swiftc"`` / ``"swiftpm"`` (M43) route to the
    ## Swift + SwiftPM (Tier 2b) convention which keys on ``Package.swift``
    ## at the project root.
    ## ``"ocaml"`` / ``"ocamlc"`` / ``"ocamlopt"`` / ``"ocamlfind"`` /
    ## ``"dune"`` (M46) route to the OCaml + Dune (Tier 2b) convention
    ## which keys on ``dune-project`` at the project root; recognition
    ## additionally requires BOTH halves (an OCaml token AND ``dune``)
    ## in ``uses:`` — mirrors M40 java-maven's strict "both required"
    ## pattern because Dune isn't a built-in part of the OCaml
    ## distribution (it's a separate ``opam install dune``).
    ## Mismatches break in the engine-side fall-back path:
    ## the engine will dispatch to the provider, the provider will reply
    ## "no convention matched", and the build fails loudly — preferable to
    ## silently routing through the slow path when the user expects the
    ## fast path.

proc usesIncludesRegisteredConvention(sourceFile: string): bool =
  ## Heuristic line scan of ``reprobuild.nim`` for any toolchain in
  ## ``RegisteredStandardConventionToolchains`` appearing inside a
  ## ``uses:`` block. Mirrors the line-scan in
  ## ``libs/repro_standard_provider/src/repro_standard_provider/project_intro.nim``
  ## (no DSL evaluator), kept here rather than imported because
  ## ``repro_interface_artifacts`` is upstream of ``repro_standard_provider``
  ## in the library dep graph. Conservative: returns ``false`` on any
  ## read error or malformed block.
  if sourceFile.len == 0:
    return false
  var content: string
  try:
    content = readFile(extendedPath(sourceFile))
  except CatchableError:
    return false
  var inBlock = false
  for rawLine in content.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if stripped.len == 0:
      if inBlock:
        inBlock = false
      continue
    var payload = ""
    if inBlock:
      let leading = line.len > 0 and line[0] in {' ', '\t'}
      if not leading:
        inBlock = false
      else:
        payload = stripped
    if payload.len == 0 and stripped.startsWith("uses:"):
      let p = stripped[5 .. ^1].strip()
      if p.len == 0:
        inBlock = true
      else:
        payload = p
    if payload.len == 0:
      continue
    var clean = payload
    if clean.startsWith("["):
      clean = clean[1 .. ^1]
    if clean.endsWith("]"):
      clean = clean[0 ..< ^1]
    for raw in clean.split({',', ' ', '\t'}):
      let entry = raw.strip(chars = {' ', '\t', '"', '\'', ',', ';'})
      if entry.len == 0:
        continue
      let firstToken = entry.split({' ', '\t', '>', '<', '='})[0]
      for toolchain in RegisteredStandardConventionToolchains:
        if firstToken == toolchain:
          return true
  false

proc detectStandardBuildEligible(sourceFile: string;
                                  pkg: PackageDef): bool =
  ## A package is eligible for the Tier 2b ``repro-standard-provider``
  ## fast path when the DSL body declares NO ``build:`` block AND one
  ## of two things is true:
  ##   1. zero ``executable`` / ``library`` members (pure metadata or
  ##      "no-build" package — let the standard provider decide what to
  ##      do; missing match still fails loudly), OR
  ##   2. ``uses:`` includes a toolchain name listed in
  ##      ``RegisteredStandardConventionToolchains`` (i.e. the standard
  ##      provider ships a convention plugin for it).
  ##
  ## Conservatively excluding executable-bearing packages whose ``uses:``
  ## doesn't reference any registered convention keeps tool-wrapper
  ## packages (``executable foo`` with no ``build:``, expecting the slow
  ## path's typed-tool resolution to materialise a launcher) on the
  ## traditional path — bypassing them through the standard provider
  ## would mean every such package hits a "no convention matched" error.
  ##
  ## The ``build:`` check is a heuristic line-scan of the source file,
  ## mirroring ``moduleHasBuildBlock`` in ``repro_cli_support``: a
  ## stripped-equal-to-``build:`` line under either the top-level
  ## package body or a nested ``executable`` block disqualifies. Empty
  ## or unreadable source file → not eligible (conservative default).
  if sourceFile.len == 0:
    return false
  var content: string
  try:
    content = readFile(extendedPath(sourceFile))
  except CatchableError:
    return false
  for line in content.splitLines:
    if line.strip() == "build:":
      return false
  if pkg.executables.len == 0 and pkg.libraries.len == 0:
    return true
  # Library-only packages (no executable members) need the same
  # registered-convention gate as executable-bearing packages: routing a
  # ``library foo`` declaration through the standard provider only makes
  # sense when the convention plugin in question knows how to emit a
  # library link action. The Nim convention's M12 ``emitFragment`` covers
  # ``lkStatic``/``lkShared``/``lkBoth``/``lkHeaderOnly`` — see
  # ``conventions/nim.nim``.
  usesIncludesRegisteredConvention(sourceFile)

proc mergeProjectInterfaces(matches: openArray[PackageDef];
                            packages: openArray[PackageDef];
                            contributions:
                              openArray[ProvisioningContributionDef] = []):
    ProjectInterface =
  ## Combine the ``ProjectInterface`` projections of every package
  ## declared in the same Nim project file into a single envelope.
  ##
  ## Background: the on-disk interface artifact carries ONE
  ## ``ProjectInterface`` per project file (one ``ProjectInterfaceArtifact``
  ## per ``repro.nim``). When multiple ``package`` blocks share a file —
  ## the "one workspace, many packages, single file" Mode 3 shape —
  ## downstream consumers (the engine, ``repro-standard-provider``, the
  ## CMake generator) still expect a single envelope. We project the
  ## multi-package shape into the single-envelope shape by:
  ##
  ##   * keeping the FIRST package's ``projectName`` /
  ##     ``packageName`` / ``defaultToolProvisioning`` /
  ##     ``location`` as the "root" — preserving the
  ##     single-package shape byte-for-byte when ``matches.len == 1``;
  ##   * concatenating ``publicExecutables`` and ``publicLibraries``
  ##     across every package in source order (the DSL itself
  ##     guarantees member-name uniqueness within a package, and
  ##     multi-package files almost always partition members one per
  ##     package, so duplicates are not expected here);
  ##   * retaining each module-global ``publicResources`` contract once,
  ##     deduplicated by ``typeId`` (each package projection sees the same
  ##     resource registry);
  ##   * CONCATENATING ``publicServices`` and ``publicActivities`` (L3) —
  ##     these are per-package, so no projection repeats another's, and
  ##     §3 makes a same-named activity across two packages a union;
  ##   * deduplicating ``toolUses`` by
  ##     ``(packageSelector, executableName)`` so a constraint listed in
  ##     two ``uses:`` blocks (typical for shared toolchains like
  ##     ``"nim >=2.2 <3.0"``) doesn't surface twice;
  ##   * unioning ``publicSignatureDependencies``.
  ##
  ## The per-target ``packageName`` distinction is preserved at the
  ## DSL level (each ``InterfaceExecutable.binaryName`` /
  ## ``InterfaceLibrary.name`` plus its source location still maps
  ## back to its owning package); the merged envelope just doesn't
  ## carry the per-target package label in the v9 wire format. The
  ## scanner, ``repro show-conventions``, ``repro deps refresh``, and
  ## the multi-package unit tests all consult ``registeredPackages()``
  ## directly so they retain full per-package attribution.
  result.projectName = matches[0].packageName
  result.packageName = matches[0].packageName
  result.defaultToolProvisioning = matches[0].defaultToolProvisioning
  result.location = SourceLocation(
    file: matches[0].sourceFile,
    line: matches[0].sourceLine)
  var seenToolUses: seq[string] = @[]
  var seenRuntimeToolUses: seq[string] = @[]
  var seenSigDeps: seq[string] = @[]
  var seenResourceTypeIds: seq[string] = @[]
  for pkg in matches:
    let projection = toProjectInterface(pkg, packages, contributions)
    if result.provisioningContributions.len == 0:
      result.provisioningContributions = projection.provisioningContributions
    for exe in projection.publicExecutables:
      result.publicExecutables.add(exe)
    for lib in projection.publicLibraries:
      result.publicLibraries.add(lib)
    for resource in projection.publicResources:
      if seenResourceTypeIds.find(resource.typeId) >= 0:
        continue
      seenResourceTypeIds.add(resource.typeId)
      result.publicResources.add(resource)
    # Shared-Development-Services L3: CONCATENATED, like executables and
    # libraries, and deliberately not deduplicated like resources. The
    # resource fold needs a dedup because every per-package projection
    # re-reads one module-global registry and therefore repeats it;
    # ``toProjectInterface`` filters services and activities on the
    # declaring package, so N projections of N packages already yield
    # each export exactly once and a dedup by name would instead DROP a
    # second package's same-named activity — which §3 says is a union
    # ("Where two packages declare the same bare activity name, the
    # project-scoped activity is the union of their contributions"), not
    # a collision.
    for svc in projection.publicServices:
      result.publicServices.add(svc)
    for act in projection.publicActivities:
      result.publicActivities.add(act)
    for use in projection.toolUses:
      let key = use.packageSelector & "\x1f" & use.executableName &
        "\x1f" & use.depKind
      if seenToolUses.find(key) >= 0:
        continue
      seenToolUses.add(key)
      result.toolUses.add(use)
    for use in projection.runtimeToolUses:
      let key = use.packageSelector & "\x1f" & use.executableName
      if seenRuntimeToolUses.find(key) >= 0:
        continue
      seenRuntimeToolUses.add(key)
      result.runtimeToolUses.add(use)
    for dep in projection.publicSignatureDependencies:
      if seenSigDeps.find(dep) >= 0:
        continue
      seenSigDeps.add(dep)
      result.publicSignatureDependencies.add(dep)
    # ``pinned:`` — unioned across the file's packages, in source order.
    for sibling in projection.pinnedSiblings:
      if sibling notin result.pinnedSiblings:
        result.pinnedSiblings.add(sibling)
    # Hook admission: one admission per stage for the repository. The DSL refuses
    # a stage declared twice in one package; across packages of one recipe
    # the first declaration of a stage wins, in package order.
    for admission in projection.vcsHookAdmissions:
      var seen = false
      for existing in result.vcsHookAdmissions:
        if existing.stage == admission.stage:
          seen = true
      if not seen:
        result.vcsHookAdmissions.add(admission)
    # ``defaultToolProvisioning`` resolution: the first non-empty wins.
    # An explicit value on a later package overrides a default-empty
    # earlier one, matching the "first explicit declaration in source
    # order" rule the spec hints at.
    if result.defaultToolProvisioning.len == 0 and
        pkg.defaultToolProvisioning.len > 0:
      result.defaultToolProvisioning = pkg.defaultToolProvisioning

proc markImportedContributions*(pi: var ProjectInterface;
                                rootSourceFile: string) =
  ## M7 deliverable 4: mark each contribution record this project did NOT
  ## declare -- one whose declaring source file is neither the root recipe
  ## nor below the root recipe's directory, the same "within the project"
  ## rule that decides which PACKAGE modules belong to it -- as
  ## ``imported``. See ``InterfaceProvisioningContribution.imported`` for
  ## what that changes in ``interfaceFingerprint``.
  ##
  ## Fail-safe direction: a record whose source file is unknown (empty), or
  ## an artifact extracted with no root hint, stays OWN, which keeps its
  ## realization metadata in the fingerprint -- over-invalidation, never a
  ## stale typecheck.
  if rootSourceFile.len == 0:
    return
  for contribution in pi.provisioningContributions.mitems:
    let file = contribution.location.file
    contribution.imported = file.len > 0 and
      not sameSourceFile(file, rootSourceFile) and
      not sourceFileWithinProject(file, rootSourceFile)

proc artifactFromRegisteredDsl*(rootSourceFile = ""): ProjectInterfaceArtifact =
  let packages = registeredPackages()
  let contributions = registeredProvisioningContributions()
  if rootSourceFile.len > 0:
    var rootPackages: seq[PackageDef] = @[]
    var localPackageModules: seq[PackageDef] = @[]
    for pkg in packages:
      if sameSourceFile(pkg.sourceFile, rootSourceFile):
        rootPackages.add(pkg)
      elif sourceFileWithinProject(pkg.sourceFile, rootSourceFile):
        localPackageModules.add(pkg)
    let matches =
      if rootPackages.len > 0: rootPackages & localPackageModules
      else: newSeq[PackageDef]()
    proc rootedArtifact(pi: var ProjectInterface): ProjectInterfaceArtifact =
      # M7 deliverable 4: a rooted extraction knows which contribution
      # records its project declared; the rest are imported.
      markImportedContributions(pi, rootSourceFile)
      artifactFor(pi)
    if matches.len == 1:
      var pi = toProjectInterface(matches[0], packages, contributions)
      pi.standardBuildEligible =
        detectStandardBuildEligible(rootSourceFile, matches[0])
      return rootedArtifact(pi)
    if matches.len > 1:
      # Root packages own the project identity and default provisioning;
      # imported local modules contribute public members and tool requirements.
      var pi = mergeProjectInterfaces(matches, packages, contributions)
      var allEligible = true
      for pkg in rootPackages:
        if not detectStandardBuildEligible(rootSourceFile, pkg):
          allEligible = false
          break
      pi.standardBuildEligible = allEligible
      return rootedArtifact(pi)
  if packages.len != 1:
    # Same multi-package fallback as the rootSourceFile branch above,
    # for callers that don't pass a root hint. The merge preserves the
    # ``packages.len == 1`` shape exactly (single-element ``matches`` →
    # ``mergeProjectInterfaces`` reproduces the legacy
    # ``toProjectInterface`` output), so this branch only kicks in when
    # two or more packages were registered without an explicit root.
    var pi = mergeProjectInterfaces(packages, packages, contributions)
    var allEligible = true
    for pkg in packages:
      if not detectStandardBuildEligible(pkg.sourceFile, pkg):
        allEligible = false
        break
    pi.standardBuildEligible = allEligible
    return artifactFor(pi)
  var pi = toProjectInterface(packages[0], packages, contributions)
  pi.standardBuildEligible =
    detectStandardBuildEligible(packages[0].sourceFile, packages[0])
  artifactFor(pi)

proc nimDefault(nimType: string): string =
  case nimType.normalize
  of "string":
    "\"\""
  of "int":
    "0"
  of "bool":
    "false"
  of "seq[string]":
    "@[]"
  else:
    "default(" & nimType & ")"

proc escForCode(text: string): string =
  text.escape()

proc argBuilder(param: InterfaceParam): string =
  let kindCode =
    if param.kind == ipkPositional:
      "cpkPositional"
    else:
      "cpkFlag"
  let metaArgs = ", " & kindCode & ", " & $param.position & ", " &
    escForCode(param.alias)
  if param.nimType.normalize == "seq[string]":
    "cliArgSeq(\"" & param.name & "\", " & param.name & metaArgs & ")"
  else:
    "cliArg(\"" & param.name & "\", " & param.name & metaArgs & ")"

proc titleIdent(text: string): string =
  if text.len == 0:
    "Package"
  else:
    text[0].toUpperAscii() & text.substr(1) & "Package"

proc validGeneratedIdent(text: string): bool =
  const keywords = [
    "addr", "and", "as", "asm", "bind", "block", "break", "case", "cast",
    "concept", "const", "continue", "converter", "defer", "discard", "distinct",
    "div", "do", "elif", "else", "end", "enum", "except", "export", "finally",
    "for", "from", "func", "if", "import", "in", "include", "interface", "is",
    "isnot", "iterator", "let", "macro", "method", "mixin", "mod", "nil", "not",
    "notin", "object", "of", "or", "out", "proc", "ptr", "raise", "ref",
    "return", "shl", "shr", "static", "template", "try", "tuple", "type",
    "using", "var", "when", "while", "xor", "yield"
  ]
  if text.len == 0 or text.normalize in keywords:
    return false
  if not (text[0].isAlphaAscii() or text[0] == '_'):
    return false
  for ch in text:
    if not (ch.isAlphaNumeric() or ch == '_'):
      return false
  true

proc commandProcName(cmdName: string): string =
  if validGeneratedIdent(cmdName):
    return cmdName
  result = "subcmd"
  for ch in cmdName:
    if ch.isAlphaNumeric():
      result.add("_" & $ch)
    else:
      result.add("_" & toHex(ord(ch), 2).toLowerAscii())

proc liftedAttrsTypeName(typeId: string): string =
  ## M1b: the generated name of the consumer-importable attribute record type
  ## for a lifted ``resourceType``. The producer's OWN attrs type name never
  ## crosses the boundary (it is private to the producer module); the consumer
  ## imports THIS regenerated type, whose field set (name + type, in
  ## declaration order) is a structural mirror of the producer's — enough for
  ## the ``attr_ssz`` codec, which is purely field-shaped. Derived from the
  ## stable ``typeId`` so two producers of the same resource type converge on
  ## the same generated name and a consumer can name it deterministically.
  result = ""
  for ch in typeId:
    if ch.isAlphaNumeric():
      result.add(if result.len == 0: ch.toUpperAscii() else: ch)
    elif result.len > 0 and result[^1] != '_':
      result.add('_')
  if result.len == 0 or not (result[0].isAlphaAscii() or result[0] == '_'):
    result = "R" & result
  result.add("Attrs")

proc regenerableAttrType(nimType: string): string =
  ## M1b: the consumer-side field type to regenerate for a lifted attribute,
  ## or ``""`` when the declared type cannot be reconstructed structurally from
  ## the interface schema alone. Only the flat SSZ-clean field kinds the
  ## ``attr_ssz`` envelope supports AND whose spelling is self-contained
  ## (needs no producer-private type definition) round-trip here: ``string``,
  ## ``seq[string]``, and the integer / ``bool`` scalars. An ``enum`` attribute
  ## names a producer-private enum type, so it is NOT regenerable in the
  ## consumer (its type name is undefined there) — such a resource is lifted as
  ## a typed CONTRACT (schema in ``publicResources``) but no consumer-side codec
  ## is emitted for it.
  case nimType.normalize
  of "string": "string"
  of "seq[string]": "seq[string]"
  of "bool": "bool"
  of "int", "int8", "int16", "int32", "int64",
     "uint", "uint8", "uint16", "uint32", "uint64": nimType.strip()
  else: ""

proc emitLiftedExtensionTypes(code: var string;
                              resources: seq[InterfaceResource]) =
  ## M1b (Typed-Extension-Interfaces §2 capstone unblock): for each lifted
  ## ``resourceType``, emit into the consumer stub (a) a regenerated attribute
  ## record type whose fields mirror the producer's, and (b) a module-init
  ## ``registerExtension[<T>](typeId)`` so the CONSUMING compilation installs
  ## the SSZ codec (M1a) in its OWN process WITHOUT linking the producer's
  ## provider/driver module. This is what lets ``unmarshalAttrs`` re-hydrate an
  ## out-of-tree provider's attrs box: the marshaller now exists because the
  ## attrs TYPE crossed the interface boundary (like a typed tool), not the
  ## implementation. A resource with a non-regenerable attribute (e.g. an
  ## ``enum`` naming a producer-private type) is skipped — it still ships as a
  ## typed contract in the artifact, just without a consumer-side codec.
  var typeBlock = ""
  var regBody = ""
  for res in resources:
    var fields = ""
    var regenerable = true
    for attr in res.attributes:
      let fieldType = regenerableAttrType(attr.nimType)
      if fieldType.len == 0 or not validGeneratedIdent(attr.name):
        regenerable = false
        break
      fields.add("    " & attr.name & "*: " & fieldType & "\n")
    if not regenerable:
      continue
    let attrsName = liftedAttrsTypeName(res.typeId)
    typeBlock.add("  " & attrsName & "* = object\n")
    if fields.len == 0:
      typeBlock.add("    discard\n")
    else:
      typeBlock.add(fields)
    regBody.add("  registerExtension[" & attrsName & "](" &
      escForCode(res.typeId) & ")\n")
  if typeBlock.len == 0:
    return
  code.add("type\n" & typeBlock & "\n")
  code.add("proc registerLiftedExtensions*() =\n")
  code.add("  ## M1b: install the SSZ codecs for this dependency's lifted\n")
  code.add("  ## resource attribute types in the CONSUMING compilation, so\n")
  code.add("  ## ``unmarshalAttrs`` can round-trip their attrs boxes without\n")
  code.add("  ## linking the producer's provider module.\n")
  code.add(regBody)
  # Run once at module init so a mere ``import`` of the lifted interface is
  # enough to make the dependency's resource attrs marshallable — matching how
  # importing the producer module used to run its ``registerExtension`` side
  # effect. The explicit proc above is also exported for callers that register
  # into a freshly-cleared registry (e.g. per-test isolation).
  code.add("\nregisterLiftedExtensions()\n\n")

proc tarballArchiveDetailValueLiteral(detail: TarballArchiveDetail): string =
  ## GM4b: the ``TarballArchiveDetail(...)`` literal for a RUNTIME detail
  ## (values, not expression source), for the thin-interface stub. A field
  ## left out here would silently reconstruct a different realization than
  ## the contributor declared — the hazard the comment below describes for
  ## the other tarball fields.
  proc listLit(items: openArray[string]): string =
    result = "@["
    for i, item in items:
      if i > 0: result.add(", ")
      result.add(escForCode(item))
    result.add("]")
  "TarballArchiveDetail(version: " & escForCode(detail.version) &
    ", sha512: " & escForCode(detail.sha512) &
    ", sha1: " & escForCode(detail.sha1) &
    ", installMethod: " & escForCode(detail.installMethod) &
    ", extractPath: " & escForCode(detail.extractPath) &
    ", extraExecutables: " & listLit(detail.extraExecutables) &
    ", installerArgs: " & listLit(detail.installerArgs) &
    ", pacmanPackages: " & listLit(detail.pacmanPackages) &
    ", bootstrapArgv: " & listLit(detail.bootstrapArgv) &
    ", env: " & listLit(detail.env) &
    ", nested7z: " & $detail.nested7z &
    ", msiAdminInstall: " & $detail.msiAdminInstall &
    ", preInstall: " & listLit(detail.preInstall) &
    ", preInstallUnrecognized: " & listLit(detail.preInstallUnrecognized) &
    ", launcherEmit: " & listLit(detail.launcherEmit) &
    ", cpuLevel: " & escForCode(detail.cpuLevel) &
    ", cpuFeatures: " & escForCode(detail.cpuFeatures) &
    ", appBundle: " & escForCode(detail.appBundle) &
    ", bundleId: " & escForCode(detail.bundleId) &
    ", teamId: " & escForCode(detail.teamId) &
    ", installerApp: " & escForCode(detail.installerApp) &
    ", elfInterpreter: " & escForCode(detail.elfInterpreter) &
    ", elfRunpath: " & listLit(detail.elfRunpath) &
    ", elfPatchDirs: " & listLit(detail.elfPatchDirs) &
    ", gccLinkSpecs: " & escForCode(detail.gccLinkSpecs) &
    ", gccSpecDefaults: " & listLit(detail.gccSpecDefaults) &
    ", elfRuntimePackage: " & escForCode(detail.elfRuntimePackage) &
    ", executableExtraAliases: " & listLit(detail.executableExtraAliases) &
    ")"

proc emitProvisioningContributionRegistrations(code: var string;
    contributions: seq[InterfaceProvisioningContribution]) =
  for contribution in contributions:
    code.add("registerProvisioningContributionDef(" &
      "ProvisioningContributionDef(targetPackage: " &
      escForCode(contribution.targetPackage) &
      ", targetInterfaceFingerprint: " &
      escForCode(contribution.targetInterfaceFingerprint) &
      ", contributor: " & escForCode(contribution.contributor) &
      ", developInterface: " & $contribution.developInterface &
      ", nixProvisioning: @[")
    for i, provisioning in contribution.nixProvisioning:
      if i > 0: code.add(", ")
      code.add("NixPackageProvisioningDef(selector: " &
        escForCode(provisioning.selector) &
        ", executablePath: " & escForCode(provisioning.executablePath) &
        ", expressionFile: " & escForCode(provisioning.expressionFile) &
        ", nixpkgsRef: " & escForCode(provisioning.nixpkgsRef) &
        ", nixpkgsRev: " & escForCode(provisioning.nixpkgsRev) &
        ", nixpkgsNarHash: " & escForCode(provisioning.nixpkgsNarHash) &
        ", packageId: " & escForCode(provisioning.packageId) &
        ", lockIdentity: " & escForCode(provisioning.lockIdentity) &
        ", version: " & escForCode(provisioning.version) &
        ", sourceFile: " & escForCode(provisioning.location.file) &
        ", sourceLine: " & $provisioning.location.line & ")")
    code.add("], tarballProvisioning: @[")
    for i, provisioning in contribution.tarballProvisioning:
      if i > 0: code.add(", ")
      code.add("TarballProvisioningDef(url: " & escForCode(provisioning.url) &
        ", mirrors: @[")
      for j, mirror in provisioning.mirrors:
        if j > 0: code.add(", ")
        code.add(escForCode(mirror))
      code.add("], prunePaths: @[")
      for j, prunePath in provisioning.prunePaths:
        if j > 0: code.add(", ")
        code.add(escForCode(prunePath))
      # ``executableAlias``, ``prunePaths``, ``nonRedistributable`` and
      # ``launcher`` are emitted here for the same reason every other field
      # is: this stub is
      # the ONLY description of a contributed provisioning that a consuming
      # compilation sees. A field missing here does not fail to compile —
      # it silently reconstructs a DIFFERENT provisioning than the
      # contributor declared, which for ``prunePaths`` also moves the cache
      # key, for ``executableAlias`` loses the only name the tool is
      # invocable under, for ``nonRedistributable`` republishes a payload
      # the contributor said must not be republished, and for ``launcher``
      # yields a prefix whose declared command is a script nothing can
      # execute. The first two were
      # absent until this emitter was audited against
      # ``macros_a.packageLiteral`` and ``macros_b``'s contribution emitter;
      # the three must stay in step.
      code.add("], sha256: " & escForCode(provisioning.sha256) &
        ", nonRedistributable: " & $provisioning.nonRedistributable &
        ", launcher: " & escForCode(provisioning.launcher) &
        ", closureManifest: " & escForCode(provisioning.closureManifest) &
        ", closureEntries: @[" & provisioning.closureEntries.mapIt(
          escForCode(canonicalClosureLine(it))).join(", ") & "]" &
        ", archiveType: " & escForCode(provisioning.archiveType) &
        ", executablePath: " & escForCode(provisioning.executablePath) &
        ", executableAlias: " & escForCode(provisioning.executableAlias) &
        ", detail: " & tarballArchiveDetailValueLiteral(provisioning.detail) &
        ", stripComponents: " & $provisioning.stripComponents &
        ", packageId: " & escForCode(provisioning.packageId) &
        ", lockIdentity: " & escForCode(provisioning.lockIdentity) &
        ", cpu: " & escForCode(provisioning.cpu) &
        ", os: " & escForCode(provisioning.os) &
        ", sourceFile: " & escForCode(provisioning.location.file) &
        ", sourceLine: " & $provisioning.location.line & ")")
    code.add("], scoopProvisioning: @[")
    for i, provisioning in contribution.scoopProvisioning:
      if i > 0: code.add(", ")
      code.add("ScoopProvisioningDef(bucket: " &
        escForCode(provisioning.bucket) &
        ", app: " & escForCode(provisioning.app) &
        ", version: " & escForCode(provisioning.version) &
        ", preferredVersion: " & escForCode(provisioning.preferredVersion) &
        ", manifestChecksum: " & escForCode(provisioning.manifestChecksum) &
        ", manifestUrl: " & escForCode(provisioning.manifestUrl) &
        ", executablePath: " & escForCode(provisioning.executablePath) &
        ", requiresExecutionProfileChecksum: " &
        $provisioning.requiresExecutionProfileChecksum &
        ", packageId: " & escForCode(provisioning.packageId) &
        ", lockIdentity: " & escForCode(provisioning.lockIdentity) &
        ", sourceFile: " & escForCode(provisioning.location.file) &
        ", sourceLine: " & $provisioning.location.line & ")")
    code.add("], homebrewProvisioning: @[")
    for i, provisioning in contribution.homebrewProvisioning:
      if i > 0: code.add(", ")
      code.add("HomebrewProvisioningDef(kind: " &
        escForCode(provisioning.kind) &
        ", token: " & escForCode(provisioning.token) &
        ", tap: " & escForCode(provisioning.tap) &
        ", sourceFile: " & escForCode(provisioning.location.file) &
        ", sourceLine: " & $provisioning.location.line & ")")
    code.add("], sourceFile: " & escForCode(contribution.location.file) &
      ", sourceLine: " & $contribution.location.line & "))\n")
  if contributions.len > 0:
    code.add("\n")

proc emitLiftedServiceSymbols(code: var string; packageName: string;
                              services: seq[InterfaceService];
                              activities: seq[InterfaceActivity]) =
  ## Shared-Development-Services L3 (§3): emit this dependency's lifted
  ## service and activity surface into the consumer stub — one handle
  ## type per activity, a ``<Title>PackageExports`` reflection object
  ## carrying every export, and the accessor procs that make
  ## ``<dep>.<service>`` a typed symbol in the CONSUMING compilation.
  ##
  ## This is the lift's consumer half, the analog of
  ## ``emitLiftedExtensionTypes`` for resource attrs: the type crosses the
  ## interface boundary, not the implementation. A consumer gets the
  ## member set and nothing that would drag the producer's executables,
  ## argv or triggers in.
  ##
  ## IT MUST STAY IN STEP WITH ``l3LiftedExportSurface``
  ## (``macros_b.nim``), which emits the same three things from the
  ## producer's own macro expansion for the workspace-sibling import path
  ## (``usesImportCode`` Branch C). Two emitters, one surface: a
  ## divergence would mean a consumer compiling against a different
  ## member set depending on how it reached the producer, and nothing
  ## would fail. ``t_l3_lifted_symbols_compile_in_a_consumer.nim`` checks
  ## the same consumer source against BOTH routes for exactly that
  ## reason.
  ##
  ## A member whose declared TYPE cannot be regenerated here is NOT
  ## skipped. Unlike a resource attr — where a skipped codec still leaves
  ## a usable typed contract — a dropped handle member would make a
  ## correct consumer reference fail with ``undeclared field``, which is
  ## the silent-drop failure this campaign keeps finding. The author's own
  ## type expression is emitted verbatim and resolved in the consumer's
  ## scope; when it does not resolve there, the consumer is told so by
  ## name.
  ##
  ## A member whose NAME is not a legal Nim identifier IS skipped, and
  ## only because it cannot be spelled: L1 accepts ``service
  ## "renamed-api":`` and §3 keeps dot access and the CLI's
  ## ``<package>:<name>`` apart, so such a service is reachable at the CLI
  ## and not by dot access. The producer-side emitter
  ## (``l3Exportable`` in ``macros_b.nim``) warns at the DECLARATION
  ## site, which is the only place that can name a line the author wrote;
  ## here there is nothing but the artifact.
  if services.len == 0 and activities.len == 0:
    return
  let typeName = titleIdent(packageName)
  let exportsType = typeName & "Exports"
  var typeBlock = ""
  for act in activities:
    if not validGeneratedIdent(act.name):
      continue
    typeBlock.add("  " & act.handleType & "* = object\n")
    typeBlock.add("    ## L3: the lifted handle type for activity `" &
      act.name & "` of\n    ## package `" & packageName &
      "`. Field VALUES belong to a resolved instance\n" &
      "    ## and are L7's work.\n")
    var fieldCount = 0
    for key in act.config:
      if not validGeneratedIdent(key.name):
        continue
      typeBlock.add("    " & key.name & "*: " & key.nimType & "\n")
      inc fieldCount
    for svcName in act.services:
      if not validGeneratedIdent(svcName):
        continue
      typeBlock.add("    " & svcName & "*: LiftedServiceHandle\n")
      inc fieldCount
    if fieldCount == 0:
      typeBlock.add("    discard\n")
  typeBlock.add("  " & exportsType & "* = object\n")
  typeBlock.add("    ## L3: every service and activity package `" &
    packageName & "` exports.\n")
  var exportCount = 0
  for act in activities:
    if not validGeneratedIdent(act.name):
      continue
    typeBlock.add("    " & act.name & "*: " & act.handleType & "\n")
    inc exportCount
  for svc in services:
    if svc.activityName.len == 0 and validGeneratedIdent(svc.name):
      typeBlock.add("    " & svc.name & "*: LiftedServiceHandle\n")
      inc exportCount
  if exportCount == 0:
    typeBlock.add("    discard\n")
  code.add("type\n" & typeBlock & "\n")
  code.add("proc liftedExports*(pkg: " & typeName & "): " & exportsType &
    " =\n")
  code.add("  discard pkg\n")
  for act in activities:
    if not validGeneratedIdent(act.name):
      continue
    for svcName in act.services:
      if not validGeneratedIdent(svcName):
        continue
      code.add("  result." & act.name & "." & svcName &
        " = LiftedServiceHandle(packageName: " & escForCode(packageName) &
        ", activityName: " & escForCode(act.name) & ", serviceName: " &
        escForCode(svcName) & ")\n")
  for svc in services:
    if svc.activityName.len == 0 and validGeneratedIdent(svc.name):
      code.add("  result." & svc.name &
        " = LiftedServiceHandle(packageName: " & escForCode(packageName) &
        ", activityName: \"\", serviceName: " & escForCode(svc.name) &
        ")\n")
  code.add("\n")
  for act in activities:
    if not validGeneratedIdent(act.name):
      continue
    code.add("proc " & act.name & "*(pkg: " & typeName & "): " &
      act.handleType & " =\n  pkg.liftedExports." & act.name & "\n")
  for svc in services:
    if svc.activityName.len == 0 and validGeneratedIdent(svc.name):
      code.add("proc " & svc.name & "*(pkg: " & typeName &
        "): LiftedServiceHandle =\n  pkg.liftedExports." & svc.name & "\n")
  code.add("\n")
  # Shared-Development-Services D-SS11 (§4.6): the RESOLVER's two
  # generated consts, the stub half of what `l3LiftedExportSurface`
  # emits from the producer's own expansion. Two emitters, one surface:
  # a consumer reaching `infra` through a stub and a consumer reaching it
  # through a sibling import must get the SAME resolver, or
  # `infra.sso.shared(...)` would compile in one and not the other and
  # nothing would fail.
  #
  # EMITTED FOR A SERVICE THE LIFT SAYS IS SHARED. The artifact carries
  # no `instance:` flag of its own -- that block is implementation, not
  # signature -- so the discriminant here is the one signature fact
  # D-SS11 added: a service that converges contribution points. A shared
  # service that converges NONE therefore gets no resolver const through
  # this route and is refused by name by `sharedServiceNotResolvable`,
  # which is a STATED LIMIT of the stub route rather than a silent drop,
  # and it is recorded in this milestone's report. The sibling-import
  # route reads `instance:` directly and has no such limit.
  for svc in services:
    if svc.contributionPoints.len == 0:
      continue
    if not validGeneratedIdent(svc.name):
      continue
    if svc.activityName.len > 0 and not validGeneratedIdent(svc.activityName):
      continue
    # ONE derivation, called -- not a second copy. See
    # `sharedServiceConstBase`'s own comment for why.
    let base = sharedServiceConstBase(packageName, svc.activityName,
      svc.name)
    var points: seq[string] = @[]
    for point in svc.contributionPoints:
      points.add(escForCode(point))
    let pointsList = points.join(", ")
    code.add("const " & base & "SharedPoints* = @[" & pointsList & "]\n")
    code.add("const " & base & "SharedService* = " &
      "SharedServiceDeclarationDef(ownerPackage: " &
      escForCode(packageName) & ", serviceName: " & escForCode(svc.name) &
      ", activityName: " & escForCode(svc.activityName) &
      ", ownerRecipeDir: " &
      escForCode(parentDir(svc.location.file)) &
      ", contributionPoints: @[" & pointsList & "])\n")
  code.add("\n")

proc nimInterfaceStubText*(artifact: ProjectInterfaceArtifact): string =
  ## The Nim stub of `artifact` (see `writeNimInterfaceStub`). It embeds the
  ## artifact's source sites and nix `expressionFile`s verbatim, so a caller
  ## that rebased an artifact regenerates the stub from it rather than
  ## copying one written at another location.
  let pkg = artifact.projectInterface
  var code = "import repro_project_dsl\n\n"
  emitLiftedExtensionTypes(code, pkg.publicResources)
  emitProvisioningContributionRegistrations(code,
    pkg.provisioningContributions)
  let typeName = titleIdent(pkg.packageName)
  let exeTypeName = typeName & "Executable"
  code.add("type\n  " & typeName & "* = object\n")
  code.add("  " & exeTypeName & "* = object\n")
  code.add("    value*: SelectedExecutable\n\n")
  code.add("const " & pkg.packageName & "* = " & typeName & "()\n\n")
  code.add("proc executable*(pkg: " & typeName & "; name: string): " &
    exeTypeName & " =\n")
  code.add("  discard pkg\n")
  code.add("  " & exeTypeName & "(value: selectedExecutable(\"" &
    pkg.packageName & "\", name))\n\n")
  # Shared-Development-Services L3 (§3): the lifted service/activity
  # symbols. Emitted AFTER the package type + const they are accessors
  # on, and after the resource types so a handle member typed by a lifted
  # attrs record resolves.
  emitLiftedServiceSymbols(code, pkg.packageName, pkg.publicServices,
    pkg.publicActivities)
  var selectedCommands: seq[string] = @[]
  for exe in pkg.publicExecutables:
    for cmd in exe.commands:
      var params: seq[string] = @["exe: " & exeTypeName]
      var argCalls: seq[string] = @[]
      let procName = commandProcName(cmd.name)
      var signature = procName & "|" & cmd.name
      for param in cmd.params:
        var spec = param.name & ": " & param.nimType
        if not param.required:
          spec.add(" = " & nimDefault(param.nimType))
        params.add(spec)
        signature.add("|" & spec)
        argCalls.add(argBuilder(param))
      if selectedCommands.find(signature) >= 0:
        continue
      selectedCommands.add(signature)
      code.add("proc " & procName & "*( " & params.join("; ") &
        "): PublicCliCall =\n")
      code.add("  publicCliCall(exe.value.packageName, " &
        "exe.value.executableName, \"" & cmd.name &
        "\", exe.value.packageName & \".\" & exe.value.executableName & " &
        "\"." & cmd.name & "\", @[" & argCalls.join(", ") & "])\n\n")
  if pkg.publicExecutables.len == 1:
    let exe = pkg.publicExecutables[0]
    for cmd in exe.commands:
      var params: seq[string] = @["pkg: " & typeName]
      var argCalls: seq[string] = @[]
      for param in cmd.params:
        var spec = param.name & ": " & param.nimType
        if not param.required:
          spec.add(" = " & nimDefault(param.nimType))
        params.add(spec)
        argCalls.add(argBuilder(param))
      let procName = commandProcName(cmd.name)
      code.add("proc " & procName & "*( " & params.join("; ") &
        "): PublicCliCall =\n")
      code.add("  discard pkg\n")
      code.add("  publicCliCall(\"" & pkg.packageName & "\", \"" &
        exe.binaryName &
        "\", \"" & cmd.name & "\", \"" & cmd.providerEntrypointId &
        "\", @[" & argCalls.join(", ") & "])\n\n")
  code

proc writeNimInterfaceStub*(path: string; artifact: ProjectInterfaceArtifact) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), nimInterfaceStubText(artifact))

when compileOption("threads"):
  import std/locks

  var spawnWorkingDirLock: Lock
  spawnWorkingDirLock.initLock()

template withSpawnWorkingDir(body: untyped) =
  ## Serialise `startProcess(workingDir = ...)` against itself.
  ##
  ## On POSIX, `osproc.startProcess` applies `workingDir` by calling
  ## `setCurrentDir` in the PARENT, spawning, and then restoring the old
  ## directory (`startProcessAuxSpawn`; the posix_spawn path has no
  ## per-spawn chdir file action). The current directory is a
  ## process-global, so two threads spawning concurrently with different
  ## `workingDir` values race: whichever chdir lands last wins for BOTH
  ## children, and the second spawn's child silently inherits the first
  ## one's directory.
  ##
  ## `compileProviderBinary` allocates a private compiler CWD per provider
  ## compile precisely because `nim` writes its linker response files
  ## (`*_linkerArgs.txt`) relative to the current directory — two compiles
  ## landing in one directory clobber each other's response file. Holding
  ## this lock across the whole `startProcess` call keeps the chdir /
  ## spawn / restore triple atomic, so the private CWD is exclusive in
  ## fact and not merely by luck. Only the spawn itself is serialised;
  ## the compiles that follow still run concurrently.
  when compileOption("threads"):
    withLock spawnWorkingDirLock:
      body
  else:
    body

proc shellQuote(value: string): string =
  "'" & value.replace("'", "'\\''") & "'"

proc cmdExeShellEscape(value: string): string =
  ## cmd.exe quoting: wrap in double quotes; escape embedded double quotes.
  "\"" & value.replace("\"", "\\\"") & "\""

proc powerShellSingleQuote(value: string): string =
  "'" & value.replace("'", "''") & "'"

proc powerShellRunCommandScript*(command: openArray[string];
    sinkPath: string): string =
  ## Materialise a long argv as a PowerShell array so Windows does not route
  ## the child command through cmd.exe's ~8191-character command-line limit.
  if command.len == 0:
    raise newException(ValueError, "PowerShell command script requires argv")
  result = "$ErrorActionPreference = 'Continue'\r\n"
  result.add("if (Test-Path variable:global:PSNativeCommandUseErrorActionPreference) {\r\n")
  result.add("  $global:PSNativeCommandUseErrorActionPreference = $false\r\n")
  result.add("}\r\n")
  result.add("$exe = " & powerShellSingleQuote(command[0]) & "\r\n")
  result.add("$argv = @(\r\n")
  for i in 1 ..< command.len:
    result.add("  " & powerShellSingleQuote(command[i]))
    if i + 1 < command.len:
      result.add(",")
    result.add("\r\n")
  result.add(")\r\n")
  result.add("try {\r\n")
  result.add("  & $exe @argv > " & powerShellSingleQuote(sinkPath) & " 2>&1\r\n")
  result.add("  if ($null -eq $LASTEXITCODE) {\r\n")
  result.add("    exit 1\r\n")
  result.add("  }\r\n")
  result.add("  exit $LASTEXITCODE\r\n")
  result.add("} catch {\r\n")
  result.add("  [System.IO.File]::AppendAllText(" & powerShellSingleQuote(sinkPath) & ", [Environment]::NewLine + $_.Exception.ToString() + [Environment]::NewLine)\r\n")
  result.add("  exit 1\r\n")
  result.add("}\r\n")

proc abnormalTerminationName*(exitCode: int): string =
  ## Name the status of a child that DIED, or "" for an ordinary exit --
  ## including an ordinary FAILING one.
  ##
  ## The two call for opposite responses, which is why they are worth telling
  ## apart. A compiler that exits 1 has told us something about the code, and
  ## running it again says the same thing. A compiler that takes an access
  ## violation has told us nothing about the code at all: the fault is a
  ## property of that run, and the only evidence about the input is whatever
  ## it managed to print before dying.
  when defined(windows):
    # An unhandled fault is delivered AS the process exit code, carrying the
    # NTSTATUS whose top nibble is the `error` severity. `getExitCodeProcess`
    # fills an `int32`, so these reach us already sign-extended -- 0xC0000005
    # arrives as -1073741819, which is why a plain `$exitCode` in a diagnostic
    # reads as an arbitrary negative number rather than as a crash.
    let status = cast[uint32](int32(exitCode))
    if (status and 0xF000_0000'u32) != 0xC000_0000'u32:
      return ""
    case status
    of 0xC000_0005'u32: "0xC0000005 access violation"
    of 0xC000_001D'u32: "0xC000001D illegal instruction"
    of 0xC000_0025'u32: "0xC0000025 noncontinuable exception"
    of 0xC000_008C'u32: "0xC000008C array bounds exceeded"
    of 0xC000_008E'u32: "0xC000008E float divide by zero"
    of 0xC000_0094'u32: "0xC0000094 integer divide by zero"
    of 0xC000_00FD'u32: "0xC00000FD stack overflow"
    of 0xC000_0135'u32: "0xC0000135 a required DLL was not found"
    of 0xC000_0139'u32: "0xC0000139 an entry point was not found"
    of 0xC000_013A'u32: "0xC000013A terminated by Ctrl+C"
    of 0xC000_0142'u32: "0xC0000142 a DLL failed to initialise"
    of 0xC000_0409'u32: "0xC0000409 stack buffer overrun (fast fail)"
    else: "0x" & toHex(status, 8) & " abnormal termination"
  else:
    # `osproc.waitForExit` reports a signalled child as 128 + signal. A shell
    # that genuinely exits 130 is indistinguishable from one killed by SIGINT
    # through this API; the ambiguity is inherent to the interface and is
    # acceptable here because the callers below only ever run a COMPILER,
    # which does not use the 129..191 range as a result.
    if exitCode <= 128 or exitCode > 128 + 64:
      return ""
    case exitCode - 128
    of 2: "SIGINT"
    of 4: "SIGILL"
    of 6: "SIGABRT"
    of 7: "SIGBUS"
    of 8: "SIGFPE"
    of 9: "SIGKILL"
    of 11: "SIGSEGV"
    of 15: "SIGTERM"
    else: "signal " & $(exitCode - 128)

proc compilerCrashIsRetryable*(exitCode: int): bool =
  ## Whether a died-rather-than-answered status is worth ONE more attempt.
  ##
  ## Deliberately narrower than `abnormalTerminationName`. Three kinds of
  ## abnormal exit are excluded because a second attempt is not merely
  ## wasteful but wrong:
  ##
  ##   * EXTERNAL termination -- Ctrl+C, SIGINT, SIGTERM, SIGKILL. Somebody or
  ##     something asked this to stop. Restarting it overrides that, and in the
  ##     SIGKILL case usually re-enters whatever ran the machine out of memory.
  ##   * LOAD-TIME failures -- a missing DLL or a failed DLL init. These are
  ##     deterministic properties of the installation, so a retry buys a
  ##     guaranteed second failure at the cost of doubling the wait before the
  ##     operator sees the real diagnostic.
  ##   * ordinary exits, abnormal or not, which this is not asked about.
  ##
  ## What remains is the set that is nondeterministic in practice: a fault
  ## inside a compile that had otherwise completed.
  if abnormalTerminationName(exitCode).len == 0:
    return false
  when defined(windows):
    let status = cast[uint32](int32(exitCode))
    status notin [0xC000_013A'u32, 0xC000_0135'u32, 0xC000_0139'u32,
      0xC000_0142'u32]
  else:
    (exitCode - 128) notin [2, 9, 15]

proc commandFailure(command: openArray[string];
    res: ProviderCompileExecutionResult; priorNote: string): ref OSError =
  ## Build the diagnostic for a command that did not succeed, naming a crash
  ## AS a crash. "command failed (-1073741819)" reads as an arbitrary number
  ## and sends the reader looking for a compile error that was never emitted.
  let quoted = command.mapIt(shellQuote(it)).join(" ")
  let crash = abnormalTerminationName(res.exitCode)
  let what =
    if crash.len > 0:
      "command terminated abnormally (" & crash & ")"
    else:
      "command failed (" & $res.exitCode & ")"
  newException(OSError, what & ": " & quoted & "\n" & priorNote &
    res.output & injectedLibraryNote(res.output))

proc runCommand*(command: openArray[string];
    cwd = ""; raiseOnFailure = true;
    withoutEnv: openArray[string] = [];
    withEnv: openArray[(string, string)] = []): ProviderCompileExecutionResult =
  ## Run ``command`` and capture its merged output.
  ##
  ## ``withoutEnv`` names variables the CHILD must not inherit. They are left
  ## out of the environment handed to the child, never removed from this
  ## process: compiles run concurrently on several threads, and a variable
  ## withdrawn from the process for one child would also be missing from
  ## every other child spawned meanwhile (and `setenv` racing `getenv` is
  ## undefined behaviour in C).
  ##
  ## ``withEnv`` sets variables in the CHILD's environment only, by the same
  ## rule: a value one compile needs must not reach another compile, nor the
  ## environment this process later hands a user's command.
  if command.len == 0:
    raise newException(OSError, "runCommand requires a non-empty argv")
  when defined(windows):
    # Capture the child's merged stdout+stderr through a temp-file sink
    # rather than draining an inherited OS pipe. The pipe variant deadlocks
    # on Windows whenever the child (typically `nim c`) spawns a sub-process
    # (gcc) that inherits the pipe write handle: when `nim` exits but gcc
    # is still running, the pipe never EOFs and the parent's `readAll()`
    # blocks forever.
    # We spawn the process directly via CreateProcessW with an inheritable
    # file handle for hStdOutput and hStdError:
    # 1. Bypasses cmd.exe's ~8191 character limit (CreateProcessW handles up to 32767 chars).
    # 2. Avoids spawning PowerShell or cmd.exe under process monitoring (io-mon),
    #    preventing .NET CLR initialization crashes / access violations (0xC0000005)
    #    and CFG fast-fail hazards (0xC0000409).
    # 3. Ensures native UTF-8 output capture without PowerShell UTF-16 BOM or
    #    null-byte corruption, and guarantees exact exit codes without
    #    NativeCommandError interference.
    let sinkDir = getTempDir()
    createDir(extendedPath(sinkDir))
    let nonce = $getCurrentProcessId() & "-" &
      $int64(epochTime() * 1_000_000.0)
    let sinkPath = sinkDir / ("repro-runcommand-" & nonce & ".log")

    var sa = WinSecurityAttributes(
      nLength: ProviderLockDword(sizeof(WinSecurityAttributes)),
      lpSecurityDescriptor: nil,
      bInheritHandle: 1)
    let sinkW = newWideCString(extendedPath(sinkPath))
    let sinkHandle = providerLockCreateFileW(sinkW, ProviderLockGenericWrite,
      WinFileShareRead or WinFileShareWrite, addr sa, WinCreateAlways,
      ProviderLockFileAttributeNormal, nil)
    if sinkHandle == ProviderLockInvalidHandle or sinkHandle == nil:
      raise newException(OSError, "failed to create sink file: " & sinkPath)

    var si = WinStartupInfoW(
      cb: ProviderLockDword(sizeof(WinStartupInfoW)),
      dwFlags: WinStartfUseStdHandles,
      hStdInput: winGetStdHandle(WinStdInputHandle),
      hStdOutput: sinkHandle,
      hStdError: sinkHandle)
    var pi: WinProcessInformation

    var commandLine = ""
    for i, arg in command:
      if i > 0:
        commandLine.add(' ')
      commandLine.add(quoteShellWindows(arg))

    var cmdW = newWideCString(commandLine)
    var cwdW = if cwd.len > 0: newWideCString(cwd) else: newWideCString("")
    let pCmd = addr cmdW[0]
    let pCwd = if cwd.len > 0: addr cwdW[0] else: nil
    # The child's environment: inherited, unless names are withdrawn. A
    # Windows environment block is `NAME=value` strings, each NUL-terminated,
    # with one more NUL at the end; `newWideCString` converts the embedded
    # NULs and appends the final one. CREATE_UNICODE_ENVIRONMENT (0x400) says
    # the block is UTF-16.
    # https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-createprocessw
    var envW = newWideCString("")
    var pEnv: pointer = nil
    var creationFlags = 0'u32
    if withoutEnv.len > 0 or withEnv.len > 0:
      var blockText = ""
      for key, value in envPairs():
        if key.len == 0 or key in withoutEnv:
          continue
        var overridden = false
        for (name, _) in withEnv:
          if cmpIgnoreCase(name, key) == 0: overridden = true
        if overridden: continue
        blockText.add(key & "=" & value & '\0')
      for (name, value) in withEnv:
        blockText.add(name & "=" & value & '\0')
      if blockText.len == 0:
        blockText.add('\0')
      envW = newWideCString(blockText)
      pEnv = addr envW[0]
      creationFlags = 0x00000400'u32
    let created = winCreateProcessW(nil, pCmd, nil, nil, 1,
      ProviderLockDword(creationFlags), pEnv, pCwd, addr si, addr pi)
    # Read at once: the next two calls (CreateFileW, CloseHandle) are
    # successful Win32 calls, which are free to reset the thread's last-error
    # value, and the failure below then reported "(0)" for a CreateProcessW
    # that really failed with 206 (ERROR_FILENAME_EXCED_RANGE,
    # https://learn.microsoft.com/windows/win32/debug/system-error-codes--0-499-),
    # so a >32,767-unit command line no longer said why it was refused.
    let createError = if created == 0: providerLockGetLastError() else: 0
    # Progress is read through a SECOND handle to the sink: read-only and
    # NOT inheritable. The inheritable write handle is closed at once, as
    # before; kept open for the whole wait, every child that a concurrent
    # `runCommand` on another thread spawns meanwhile would inherit it too,
    # hold this sink open, and make its removal below fail.
    let probeHandle = providerLockCreateFileW(sinkW, ProviderLockGenericRead,
      WinFileShareRead or WinFileShareWrite, nil, WinOpenExisting,
      ProviderLockFileAttributeNormal, nil)
    discard providerLockCloseHandle(sinkHandle)

    if created == 0:
      let err = createError
      if probeHandle != ProviderLockInvalidHandle and probeHandle != nil:
        discard providerLockCloseHandle(probeHandle)
      try:
        removeFile(extendedPath(sinkPath))
      except CatchableError:
        discard
      raise newException(OSError, "CreateProcessW failed (" & $err & ") for: " & commandLine)

    # Bounded wait. A wedged `nim c` -- whose gcc children can deadlock on
    # Windows and hold the runner for HOURS (observed on the 0.1.4 release:
    # a 4h+ hang on the full-closure interface extract) -- must fail with
    # whatever it wrote to the sink, never hang. Wedged is decided by LACK OF
    # PROGRESS, not total time: `compile_watchdog` has why a fixed total
    # killed slow-but-working compiles, the two limits, their defaults and
    # their environment overrides (both `<= 0` restores the unbounded wait).
    #
    # Progress is the sink's length read through `probeHandle`.
    # `GetFileSizeEx` on an open handle reports the file's current length; a
    # size read through the path can come from the directory entry, which
    # NTFS does not update while a writer holds the file open. Without a
    # probe there is no progress signal, so the stall limit is dropped rather
    # than left to kill a working compile, and only the ceiling remains.
    # https://learn.microsoft.com/en-us/windows/win32/api/fileapi/nf-fileapi-getfilesizeex
    #
    # On a verdict the WHOLE process tree (nim.exe -> gcc.exe) is killed with
    # `taskkill /T`, so no orphaned compiler keeps the slot busy, and the
    # partial sink is still read -- so with `--listCmd` the LAST command in
    # it is the sub-command that wedged.
    proc sinkSize(): int64 =
      var size: int64 = 0
      if probeHandle == ProviderLockInvalidHandle or probeHandle == nil or
          winGetFileSizeEx(probeHandle, addr size) == 0:
        -1'i64
      else:
        size
    proc monoSeconds(): float =
      float(getMonoTime().ticks) / 1e9
    var policy = compileWatchdogPolicy(getEnv(CompileCeilingEnv),
      getEnv(CompileStallEnv))
    if probeHandle == ProviderLockInvalidHandle or probeHandle == nil:
      policy.stallSeconds = 0
    var killMessage = ""
    if policy.isUnbounded:
      discard winWaitForSingleObject(pi.hProcess, WinWaitInfinite)
    else:
      var watchdog = startCompileWatchdog(policy, monoSeconds(), sinkSize())
      while true:
        # WAIT_TIMEOUT is 0x102; WAIT_OBJECT_0 (0) means the process exited.
        let waitResult = winWaitForSingleObject(pi.hProcess,
          ProviderLockDword(CompileWatchdogPollMilliseconds))
        if waitResult != ProviderLockDword(0x102):
          break
        let now = monoSeconds()
        let verdict = watchdog.observe(now, sinkSize())
        if verdict != cwvKeepWaiting:
          killMessage = watchdog.verdictMessage(verdict, now)
          # No shell redirection: execCmd does not route through a shell that
          # interprets `>`, so a `> nul` reaches taskkill as a literal argument
          # and the kill silently no-ops. Its status lines go to the log.
          discard execCmd("taskkill /F /T /PID " & $pi.dwProcessId)
          discard winWaitForSingleObject(pi.hProcess, WinWaitInfinite)
          break
    if probeHandle != ProviderLockInvalidHandle and probeHandle != nil:
      discard providerLockCloseHandle(probeHandle)
    var rawExitCode: ProviderLockDword = 0
    discard winGetExitCodeProcess(pi.hProcess, addr rawExitCode)
    discard providerLockCloseHandle(pi.hThread)
    discard providerLockCloseHandle(pi.hProcess)
    var exitCode = int(cast[int32](rawExitCode))

    var output = ""
    if fileExists(extendedPath(sinkPath)):
      try:
        output = readFile(extendedPath(sinkPath))
      except CatchableError:
        output = ""
      try:
        removeFile(extendedPath(sinkPath))
      except CatchableError:
        discard
    if killMessage.len > 0:
      exitCode = 124
      output = killMessage & "\n" & output
    result = ProviderCompileExecutionResult(
      exitCode: exitCode,
      output: output,
      killedByCaller: killMessage.len > 0)
  else:
    var process: Process
    withSpawnWorkingDir:
      # `osproc`'s posix_spawn path chdirs the PARENT into `workingDir` and
      # restores the old directory only when the spawn succeeds: a spawn that
      # fails (a "compiler" that is not an executable, ENOEXEC) raises with
      # this process still in `cwd`. Callers pass scratch directories they
      # delete afterwards (`probeCCompiler`), so every later spawn then failed
      # with "No such file or directory" from a deleted current directory.
      let savedDir = if cwd.len > 0: getCurrentDir() else: ""
      # nil inherits this process's environment, as before.
      var childEnv: StringTableRef = nil
      if withoutEnv.len > 0 or withEnv.len > 0:
        childEnv = newEnvTable()
        for key, value in envPairs():
          if key notin withoutEnv:
            childEnv[key] = value
        for (name, value) in withEnv:
          childEnv[name] = value
      try:
        process = startProcess(command[0],
          args = command[1 .. ^1],
          workingDir = cwd,
          env = childEnv,
          options = {poUsePath, poStdErrToStdOut})
      except OSError:
        if savedDir.len > 0:
          setCurrentDir(savedDir)
        raise
    # The POSIX arm of the `when defined(windows)` above. The read is to end
    # of input (`drainStream`), which on POSIX is what `readAll` already did
    # (`fread` blocks for EOF), so this does not add a wait; the Windows arm
    # is a temp-file sink precisely because `nim` exits while `gcc` still
    # holds a pipe's write handle open.
    var output = ""
    if process.outputStream != nil:
      output = drainStream(process.outputStream)
    let exitCode = process.waitForExit()
    process.close()
    result = ProviderCompileExecutionResult(
      exitCode: exitCode,
      output: output)
  if raiseOnFailure and result.exitCode != 0:
    raise commandFailure(command, result, "")

var checkedRecipeCompilers = initTable[string, bool]()
  ## Compiler identities (path, size, mtime) already judged against the recipe
  ## compiler floor, so the `--version` probe runs once per compiler binary.

proc recipeCompilerFloorRefusal(path, origin: string): string =
  ## "" when `path` may compile a recipe, otherwise the refusal text for a
  ## compiler older than `RecipeCompilerMinimumVersion` (the operator
  ## decision of 2026-11-24, `repro_core/recipe_compiler_requirement`), with
  ## the requirement and its source named. Only a compiler that PRINTS a
  ## version below the floor is refused: a path that is not a Nim compiler
  ## (a test stub) says nothing to judge, and the compile that runs it fails
  ## on its own terms. Judged once per compiler binary and process, and only
  ## an accepted verdict is remembered.
  if path.len == 0:
    return ""
  var identity = path
  try:
    let info = getFileInfo(extendedPath(path))
    identity.add("|" & $info.size & "|" & $info.lastWriteTime.toUnix())
  except CatchableError, OSError:
    return ""
  if identity in checkedRecipeCompilers:
    return ""
  var version = ""
  try:
    version = parseNimCompilerVersionOutput(
      runCommand(@[path, "--version"]).output)
  except CatchableError:
    return ""
  result = recipeCompilerRefusal(version, origin & " " & path & ", which is")
  if result.len == 0:
    checkedRecipeCompilers[identity] = true

proc requireRecipeCompilerFloor(path, origin: string) =
  let refusal = recipeCompilerFloorRefusal(path, origin)
  if refusal.len > 0:
    raise newException(RecipeCompilerTooOldError, refusal)

proc nimCompilerPath(): string =
  ## The Nim compiler for a recipe compile.
  ##
  ## The ``repro`` entry points that compile a recipe run
  ## ``ensureBootstrapToolchainEnv`` first (pinned by
  ## ``t_provider_compile_entry_points_publish_bootstrap_toolchain``), and it
  ## either publishes ``REPRO_NIM_COMPILER`` (a project's lock pin, the
  ## caller's own, or the provisioned one) or stops the command. So from
  ## those commands this returns the first arm. The ``PATH`` walk below
  ## serves library callers that never ran the bootstrap (unit tests,
  ## embedders); a failed provisioning does not reach it.
  #
  # The explicit compiler is read BEFORE the cache, every time. It is how a
  # project's pinned provider compiler reaches the compile
  # (`repro_cli_support/project_pins`), and a daemon worker serves projects
  # with different pins in one process: a cached first answer would compile
  # the second project's provider with the first project's compiler. Only the
  # PATH search below, which costs a probe per candidate, is cached.
  let overridePath = getEnv("REPRO_NIM_COMPILER")
  if overridePath.len > 0:
    requireRecipeCompilerFloor(overridePath, "$REPRO_NIM_COMPILER names")
    return overridePath
  if cachedNimCompilerPath.len > 0:
    return cachedNimCompilerPath
  proc addUnique(paths: var seq[string]; path: string) =
    if path.len == 0:
      return
    for existing in paths:
      if existing == path:
        return
    paths.add(path)
  proc looksLikeNimCompiler(path: string): bool =
    try:
      let probe = runCommand(@[path, "--version"])
      probe.output.contains("Nim Compiler")
    except CatchableError:
      false
  let exeName = addFileExt("nim", ExeExt)
  var candidates: seq[string] = @[]
  for dir in getEnv("PATH").split(PathSep):
    if dir.len == 0:
      continue
    let candidate = dir / exeName
    if fileExists(extendedPath(candidate)):
      candidates.addUnique(candidate)
  candidates.addUnique("nim")
  # A `nim` below the recipe-compiler floor is SKIPPED, not fatal: a newer one
  # later on PATH is used. Only when no candidate is acceptable is the first
  # refusal raised, so the message names what was found.
  var firstRefusal = ""
  for candidate in candidates:
    if candidate.startsWith("/nix/store/") or looksLikeNimCompiler(candidate):
      let refusal = recipeCompilerFloorRefusal(candidate,
        "the `nim` found on PATH is")
      if refusal.len > 0:
        if firstRefusal.len == 0:
          firstRefusal = refusal
        continue
      cachedNimCompilerPath = candidate
      return candidate
  if firstRefusal.len > 0:
    raise newException(RecipeCompilerTooOldError, firstRefusal)
  cachedNimCompilerPath = "nim"
  cachedNimCompilerPath

proc compiledExecutablePath(outputPath: string): string =
  when defined(windows):
    if ExeExt.len == 0 or outputPath.endsWith("." & ExeExt):
      outputPath
    else:
      outputPath & "." & ExeExt
  else:
    outputPath

proc ensureExecutable(path: string) =
  when defined(windows):
    discard path
  else:
    setFilePermissions(extendedPath(path), {fpUserRead, fpUserWrite, fpUserExec,
      fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})

var cachedCCompilerProbes = initTable[string, CCompilerProbe]()

proc cCompilerIdentity(cc: string): string =
  ## Path plus size plus mtime: what a probe verdict is keyed on. A replaced
  ## compiler binary gets probed again.
  result = cc
  try:
    let info = getFileInfo(extendedPath(cc))
    result.add("|" & $info.size & "|" & $info.lastWriteTime.toUnix() & "." &
      $info.lastWriteTime.nanosecond())
  except CatchableError, OSError:
    result.add("|?")

proc cCompilerProbeMarkerName(identity: string): string =
  var h = 0xcbf29ce484222325'u64
  # Darwin SDK paths and compiler-wrapper flags are case-sensitive inputs:
  # -I and -i have different meanings even on a case-insensitive filesystem.
  let markerIdentity =
    when defined(macosx): identity
    else: identity.toLowerAscii()
  for ch in markerIdentity:
    h = (h xor uint64(ord(ch))) * 0x100000001b3'u64
  const hexDigits = "0123456789abcdef"
  result = newString(16)
  for i in 0 ..< 16:
    result[15 - i] = hexDigits[int((h shr (uint64(i) * 4)) and 0xF'u64)]
  result.add(".ok")

proc probeCCompiler*(cc: string; cacheDir = "";
                     extraArgs: seq[string] = @[]): CCompilerProbe =
  ## Compile a trivial translation unit that includes the standard headers
  ## Nim's generated C needs, with the host's pointer width asserted, and
  ## report whether ``cc`` can do it. On Darwin this includes the Security
  ## framework header needed by Nim's std/sysrand.
  ##
  ## This is what turns "``capi.c:1: stddef.h: No such file or directory``"
  ## -- measured 2026-09-23 on a Windows host whose Machine PATH put FPC's
  ## 1999-era gcc 2.95 ahead of everything else -- into a diagnostic that
  ## names the compiler that was chosen and how to choose another.
  ##
  ## Verdicts are memoised per process, and a SUCCESS is also recorded as a
  ## marker in ``cacheDir`` (when given) keyed on the compiler's path, size
  ## and mtime (plus Darwin SDK and wrapper environment), so an activation that runs on every ``just`` recipe does not
  ## pay a compiler start-up each time. Failures are never cached: the fix is
  ## usually to the environment, and the next run must see it.
  ##
  ## ``extraArgs`` go on the probe's command line and into its cache key; the
  ## macOS bootstrap passes its ``-isysroot`` here, because that is how the
  ## recipe compile will run the compiler.
  var identity = cCompilerIdentity(cc)
  when defined(macosx):
    # Old success markers only tested standard headers or probed with ambient
    # SDKROOT/DEVELOPER_DIR set. Never reuse them for the framework probe, or
    # across changes to compiler-wrapper inputs.
    identity.add("|darwin-framework-probe-v2")
    for name in ["NIX_CFLAGS_COMPILE",
                 "NIX_CFLAGS_COMPILE_FOR_BUILD", "NIX_LDFLAGS",
                 "NIX_LDFLAGS_FOR_BUILD"]:
      identity.add("|" & name & "=" & getEnv(name))
  for arg in extraArgs:
    identity.add("|" & arg)
  if cachedCCompilerProbes.hasKey(identity):
    return cachedCCompilerProbes[identity]
  result = CCompilerProbe(compiler: cc)
  if not isAbsolute(cc) or not fileExists(extendedPath(cc)):
    result.detail = "no such file"
    cachedCCompilerProbes[identity] = result
    return
  let marker =
    if cacheDir.len > 0: cacheDir / cCompilerProbeMarkerName(identity)
    else: ""
  if marker.len > 0 and fileExists(extendedPath(marker)):
    result.usable = true
    cachedCCompilerProbes[identity] = result
    return
  const scrubbedProbeEnvVars = [
    "SDKROOT", "DEVELOPER_DIR", "CPATH", "C_INCLUDE_PATH",
    "CPLUS_INCLUDE_PATH", "OBJC_INCLUDE_PATH", "INCLUDE",
    "LIBRARY_PATH", "LIB"
  ]
  var savedEnv: seq[tuple[name: string; present: bool; value: string]] = @[]
  for name in scrubbedProbeEnvVars:
    savedEnv.add((name: name, present: existsEnv(name), value: getEnv(name)))
    delEnv(name)
  var scratch = ""
  try:
    scratch = createTempDir("repro-cc-probe-", "")
    let source = scratch / "probe.c"
    writeFile(extendedPath(source), cCompilerProbeSource)
    let res = runCommand(cCompilerProbeArgv(cc, source, scratch / "probe.o",
      extraArgs), cwd = scratch,
      raiseOnFailure = false)
    if res.exitCode == 0:
      result.usable = true
    else:
      let output = res.output.strip()
      result.detail = "exit status " & $res.exitCode &
        (if output.len > 0: ":\n" & output else: "")
  except CatchableError, OSError:
    result.detail = "could not run it: " & getCurrentExceptionMsg()
  finally:
    for entry in savedEnv:
      if entry.present:
        putEnv(entry.name, entry.value)
      else:
        delEnv(entry.name)
    if scratch.len > 0:
      try: removeDir(extendedPath(scratch))
      except CatchableError, OSError: discard
  if result.usable and marker.len > 0:
    try:
      createDir(extendedPath(cacheDir))
      writeFile(extendedPath(marker), identity & "\n")
    except CatchableError, OSError:
      discard
  cachedCCompilerProbes[identity] = result

proc requireUsableCCompiler*(cc, origin: string; cacheDir = "";
                             extraArgs: seq[string] = @[]; remedy = "") =
  ## Raise ``CCompilerUnusableError`` unless ``cc`` passes ``probeCCompiler``.
  ## ``remedy`` replaces the host-generic ``cCompilerOverrideRemedy`` when
  ## the caller knows the bootstrap route the compiler came from.
  let probe = probeCCompiler(cc, cacheDir, extraArgs)
  if not probe.usable:
    raise newException(CCompilerUnusableError,
      cCompilerUnusableMessageFor(probe, origin, "recipe", remedy))

when defined(windows):
  var warnedPathCCompiler = false

  proc pathCCompilerFallback(): string =
    ## Last resort on Windows, where there is no system ``cc``: the first
    ## ``gcc.exe`` on PATH -- but never SILENTLY. Before this, a compile that
    ## reached here emitted no ``--gcc.exe`` flag at all, so Nim looked
    ## ``gcc.exe`` up on PATH itself, and Windows puts the Machine PATH ahead
    ## of the User PATH: every recipe compile on the affected host got FPC's
    ## gcc 2.95 and died on ``stddef.h``. Now the candidate is probed, an
    ## unusable one is refused with its path and the override, and a usable
    ## one is named in a warning, because an unpinned compiler is exactly what
    ## ``ensureBootstrapToolchainEnv`` exists to prevent: reaching here means
    ## an entry point compiled a recipe without calling it.
    let onPath = uncontrolledFindExe("gcc")
    if onPath.len == 0:
      raise newException(CCompilerUnusableError,
        "no C compiler for compiling the recipe: " & bootstrapCCompilerEnv &
        " is unset, CC is not an absolute path, and there is no gcc.exe on " &
        "PATH. " & cCompilerOverrideRemedy())
    let origin = "the first gcc.exe on PATH (" & bootstrapCCompilerEnv &
      " is unset, so no pinned compiler was published for this process)"
    requireUsableCCompiler(onPath, origin)
    if not warnedPathCCompiler:
      warnedPathCCompiler = true
      try:
        stderr.writeLine("repro: warning: compiling the recipe with " &
          onPath & ", " & origin & ". " & cCompilerOverrideRemedy())
        flushFile(stderr)
      except IOError, OSError:
        discard
    onPath

proc hostCCompilerPath(): string =
  ## The recipe compile's C compiler: the shared selection
  ## (``c_compiler.resolveConfiguredCCompiler`` -- ``$REPRO_BOOTSTRAP_CC``,
  ## an absolute ``$CC``, ``cc`` on PATH, the compiler ``repro`` was built
  ## with), which the profile compile uses too. Windows, where the selection
  ## can come back empty, adds the loud ``gcc.exe``-on-PATH last resort.
  result = resolveConfiguredCCompiler()
  when defined(windows):
    if result.len == 0:
      result = pathCCompilerFallback()

const ReprobuildLibsOverrideEnvVars* = ["REPROBUILD_LIBS_DIR",
                                       "REPROBUILD_REPO_ROOT"]
  ## The operator overrides `reprobuildLibsRootFromEnv` reads, in precedence
  ## order. Named once because every process boundary a recipe compile
  ## crosses has to carry them: an isolated launch, and the dev-env cache key
  ## that decides whether a previous extraction may be reused.

const ProviderNimcacheDirName = "repro-nimcache-provider"
  ## The provider nimcache's directory under its cache base
  ## (`providerCompileNimcacheRoot`).

proc providerCompileNimcacheRoot*(cacheHome = ""): string =
  ## Stable derived state, independent of a caller's disposable temp
  ## directory and of the content-keyed scratch of an individual action.
  ## Windows' LOCALAPPDATA cache root is shorter than the previous Temp root.
  ##
  ## Under `cacheHome` when one is given: the recipe-relative provider
  ## compile keeps it under reprobuild's own action-cache root, so that no
  ## per-user directory is named in that edge's key
  ## (Edge-Derived-Identities.md §3.2 and §3.4, decision 24). Otherwise
  ## under the user cache directory, which is also what the compile helper
  ## resolves INSIDE the edge, where its launch sets the cache variable to
  ## the edge's base (`providerCompileLaunchEnv`).
  if cacheHome.len > 0:
    return absolutePath(cacheHome) / ProviderNimcacheDirName
  let cache = getCacheDir()
  if cache.len == 0:
    raise newException(ValueError,
      "cannot resolve the user cache directory for the provider nimcache")
  absolutePath(cache) / ProviderNimcacheDirName

proc recipeCompileToolPath*(modulePath, nim, cc: string): string =
  ## The `PATH` a recipe compile declares: the directories of the Nim
  ## compiler and the C compiler it runs, plus resolved Git when `modulePath`
  ## selects a lock-pinned catalog the compile must verify. Empty when none
  ## of them is an absolute path.
  ##
  ## Declared rather than inherited because the compile reads `PATH` (the C
  ## compiler driver searches it), and its monitor then records the value:
  ## an inherited `PATH` makes the caller's shell, and on another machine
  ## that machine's default `PATH`, part of the compile's key. Both recipe
  ## compiles declare it, the provider compile (`providerCompileLaunchEnv`)
  ## and the interface extraction (`repro_cli_support.extractInterfaceEdge`).
  var dirs: seq[string] = @[]
  # A lock-pinned catalog the compile helper must materialize is fetched and
  # verified with Git. Resolve Git here, before isolation, and declare only
  # that tool directory rather than inheriting the shell PATH. A checkout
  # selected in the pin's place -- at the pinned commit, or through develop
  # mode -- is read in place and needs no Git. `$REPROBUILD_PACKAGES_ROOT`
  # selects no pin at all.
  let catalogGit =
    if modulePath.len > 0 and
        getEnv(ReprobuildPackagesRootEnv).len == 0 and
        selectExternalCatalog(modulePath).kind == eckLockPinned:
      findExe("git")
    else: ""
  for tool in [nim, cc, catalogGit]:
    if tool.len > 0 and tool.isAbsolute:
      let dir = parentDir(tool)
      if dir notin dirs:
        dirs.add(dir)
  dirs.join($PathSep)

proc recipeCompileToolPath*(modulePath = ""): string =
  ## `recipeCompileToolPath` for the Nim and C compilers the next recipe
  ## compile will run (`nimCompilerPath`, `hostCCompilerPath`).
  let cc =
    try: hostCCompilerPath()
    except CatchableError: ""
  recipeCompileToolPath(modulePath, nimCompilerPath(), cc)

proc recipeCompilePathEnv*(toolPath: string): seq[string] =
  ## THE SINGLE PLACE A RECIPE COMPILE'S `PATH` ENTRY IS COMPOSED, for both
  ## recipe compiles: the provider compile (`providerCompileLaunchEnv`) and
  ## the interface extraction (`repro_cli_support.extractInterfaceEdge`).
  ##
  ## A recipe compile is not a lowered action, so its `PATH` is not decided by
  ## `repro_cli_support.actionPathDecision`, whose rule is about the tools a
  ## recipe edge declares. It is always the hermetic shape: the directories of
  ## the compilers the compile runs (`recipeCompileToolPath`), keyed by value.
  ## Composing the entry here, not at each compile, keeps the two compiles
  ## from drifting apart and keeps `repro_cli_support` free of hand-written
  ## `PATH=` entries (`t_declared_env_is_in_the_cache_key` case 10).
  ##
  ## Empty when `toolPath` is empty: an emitted `PATH` is never the empty
  ## string, because a declared empty `PATH` replaces the inherited one and
  ## the compile would find no tool at all.
  if toolPath.len > 0:
    result.add("PATH=" & toolPath)

proc recipeCompilePathEnvForModule*(modulePath = ""): seq[string] =
  ## `recipeCompilePathEnv` for the compilers the next recipe compile runs
  ## (`recipeCompileToolPath(modulePath)`).
  recipeCompilePathEnv(recipeCompileToolPath(modulePath))

proc providerCompileLaunchEnv*(homeDir: string; modulePath = "";
                               cacheHome = ""): seq[string] =
  ## The environment values the provider-compile edge DECLARES, so that the
  ## caller's shell stops deciding what the edge is.
  ##
  ## WHY. The edge inherits the environment of whoever started `repro`, and
  ## its monitor records every variable the compile reads, by value. Measured
  ## on a one-line recipe (2026-09-28): `PATH`, `TERM`, `LANG`, `HOME`,
  ## `LD_LIBRARY_PATH` and `CXX` were all recorded. A `repro exec` started
  ## under `perf` (which prepends its own directories to `PATH`) recompiled
  ## the provider with `input metadata changed: PATH`, and the next plain
  ## entry recompiled it again to switch back. The helper read `PATH` because
  ## it resolved `nim` and `cc` from it inside the monitored edge.
  ##
  ## WHAT. This process, which is not monitored, resolves the compiler and the
  ## C compiler once, and the edge is launched with:
  ##
  ##   * `REPRO_NIM_COMPILER` / `REPRO_BOOTSTRAP_CC`: the resolved absolute
  ##     paths. Both are the helper's existing overrides, so it never searches
  ##     `PATH` itself. Their identities are already in the edge's key
  ##     (`nimCompilerIdentity`, the `--gcc.exe` flag);
  ##   * `PATH`: those two directories, plus resolved Git when `modulePath`
  ##     selects a lock-pinned catalog that the helper must verify. A compile
  ##     that needs a tool outside them fails loudly, and nothing on the
  ##     caller's `PATH` can
  ##     shadow a tool the compile does use;
  ##   * `TERM=dumb`, `LANG=C`: diagnostics only, pinned so a terminal or a
  ##     locale is not a cache key;
  ##   * `HOME`: a directory owned by this edge, so a user-level
  ##     `~/.config/nim` cannot change the compile without being an input;
  ##   * the four temp-directory variables: private scratch inside that home.
  ##     Compiler wrappers probe the temp directory itself, so ignoring only
  ##     their response files still left the caller's directory as an input;
  ##   * the selected shared provider nimcache: carry its stable user-cache
  ##     root across the isolated HOME. Putting it under this action's temp
  ##     would discard incremental objects on every recipe edit;
  ##   * `NIX_STORE`: the store directory, when the C compiler lives in it.
  ##     Nix's ld-wrapper turns every `-L<dir>` holding a library the link
  ##     uses into `-rpath <dir>`, skipping only directories outside
  ##     `$NIX_STORE`; with the variable unset that test matches every
  ##     directory. A `-L/usr/lib` then became the provider's RPATH ahead
  ##     of the Nix glibc, and the provider loaded the host's `libc.so.6`
  ##     under the Nix loader and crashed before `main` (reprobuild-pm issue
  ##     2026-10-14-project-provider-rpath-puts-usr-lib-ahead-of-the-nix-glibc).
  ##     Keeping host directories out of `config.nims`'s own `-L` flags does
  ##     not avoid this: on a host that has `/usr/lib`, the clang driver adds
  ##     `-L/usr/lib` to the link itself, after every flag the compile
  ##     passed. Every Nix shell sets `NIX_STORE` (stdenv's `setup.sh`); the
  ##     wrapper assumes it.
  ##
  ## WHAT THIS DOES NOT DO. The launcher layers declared values OVER the
  ## inherited environment (`EnvironmentInheritanceCensus`), so this pins the
  ## names it lists and cannot remove names it does not list. The complete
  ## fix is a launch mode that does not inherit at all (io-mon `childEnv` and
  ## the RunQuota spawner); until then a variable nobody declared still
  ## reaches the compile.
  let nim = nimCompilerPath()
  let cc =
    try: hostCCompilerPath()
    except CatchableError: ""
  let toolPath = recipeCompileToolPath(modulePath, nim, cc)
  if nim.len > 0 and nim.isAbsolute:
    result.add("REPRO_NIM_COMPILER=" & nim)
  if cc.len > 0 and cc.isAbsolute:
    result.add(bootstrapCCompilerEnv & "=" & cc)
    # A profile symlink (`~/.nix-profile/bin/cc`) names a store wrapper too.
    let store = nixStoreDir()
    let resolvedCc =
      try: expandFilename(cc)
      except OSError: cc
    if cc.startsWith(store & "/") or resolvedCc.startsWith(store & "/"):
      result.add("NIX_STORE=" & store)
  let sdk = getEnv(bootstrapSdkRootEnv)
  if sdk.len > 0:
    result.add(bootstrapSdkRootEnv & "=" & sdk)
  result.add(recipeCompilePathEnv(toolPath))
  result.add("TERM=dumb")
  result.add("LANG=C")
  # Carry the cache BASE across the isolated HOME, always reserving the
  # fixed child in providerCompileNimcacheRoot. An arbitrary full-root
  # override would also let the caller exempt semantic source directories
  # through providerCompileIgnoredInputPrefixes.
  # `cacheHome`, when given, is that base: the recipe-relative edge keeps it
  # under the action-cache root, so its key names no per-user directory
  # (Edge-Derived-Identities.md §3.2 and §3.4, decision 24).
  let cacheHomeEnv = when defined(windows): "LOCALAPPDATA" else: "XDG_CACHE_HOME"
  let nimcacheRoot = providerCompileNimcacheRoot(cacheHome)
  result.add(cacheHomeEnv & "=" & parentDir(nimcacheRoot))
  # Created here, before the edge's cache lookup, so the directories above
  # the nimcache exist whenever the lookup compares the record: the compile
  # probes them on its way to the nimcache, and a fresh machine restoring a
  # bundle (or a fresh HOME) would otherwise miss on "absent" for a
  # directory the edge creates for itself.
  createDir(extendedPath(nimcacheRoot))
  if homeDir.len > 0:
    createDir(extendedPath(homeDir))
    result.add("HOME=" & homeDir)
    when defined(windows):
      # Nim's $home/getHomeDir uses USERPROFILE on Windows, not HOME.
      # Bind it to the SAME owned compiler home; never search the operator's
      # profile for the sibling shim. This is observed normally, not exempted.
      result.add("USERPROFILE=" & homeDir)
    let tempDir = absolutePath(homeDir) / "tmp"
    createDir(extendedPath(tempDir))
    for name in ["TMPDIR", "TMP", "TEMP", "TEMPDIR"]:
      result.add(name & "=" & tempDir)
  # The source roots this process resolved (baked, seeded, or a develop-mode
  # override), declared by value: under an isolated launch the compile sees
  # the roots repro chose and nothing a caller's shell happened to export.
  var seenRoots: seq[string] = @[]
  for (name, _) in BuiltSourcePackageRoots:
    if name notin seenRoots:
      seenRoots.add(name)
  for (name, _) in InstalledSourcePackageTrees:
    if name notin seenRoots:
      seenRoots.add(name)
  for name in ["REPROBUILD_SOURCE_ROOT", "CODETRACER_TRACE_FORMAT_NIM_SRC",
               SeededSourceEnvironmentVar]:
    if name notin seenRoots:
      seenRoots.add(name)
  # And the operator's override for WHICH reprobuild libs the compile builds
  # against (`reprobuildLibsRootFromEnv`, read by `reproLibPathFlags` INSIDE
  # this compile). Leaving them out of an isolated launch silently reverted
  # every recipe compile to the libs of the checkout the engine was built
  # from, whatever the caller had asked for.
  for name in ReprobuildLibsOverrideEnvVars:
    if name notin seenRoots:
      seenRoots.add(name)
  # Catalog selection is source selection too. Both recipe extraction and
  # provider compilation must see the caller's explicit choice, including an
  # unusable choice: silently falling back can compile a different interface.
  if ReprobuildPackagesRootEnv notin seenRoots:
    seenRoots.add(ReprobuildPackagesRootEnv)
  # And the sibling-source policy, which decides between a sibling checkout
  # and a pinned tree for the packages `config.nims` resolves sibling-first
  # (`resolveSiblingFirstPackagePath`): the compile must take the caller's
  # choice, exactly as `just lint` does in the caller's shell.
  for name in [SiblingPolicyEnvVar, SiblingPinnedPackagesEnvVar]:
    if name notin seenRoots:
      seenRoots.add(name)
  # A root set but EMPTY is not declared: an empty `$<PKG>_SRC` is not a
  # tree, and `getEnv(name, default)` in a configuration reads it as set, so
  # the compile would put an empty `--path` where the default belonged. The
  # engine launching the edge removes an empty one it would otherwise
  # inherit (`repro_build_engine.withheldSourceRootNames`).
  for name in seenRoots:
    let rootName = name.endsWith("_SRC") or name == SeededSourceEnvironmentVar
    if existsEnv(name) and (getEnv(name).len > 0 or not rootName):
      result.add(name & "=" & getEnv(name))
  # The catalog revision the recipe's enclosing lock pins, resolved HERE
  # (unmonitored) rather than by the compile reading the lock: otherwise the
  # whole lock becomes an input of the edge, and every lock refresh, which
  # rewrites it, recompiles the recipe. See `LockedCatalogEnv`.
  if modulePath.len > 0:
    result.add(LockedCatalogEnv & "=" & lockedCatalogDeclaration(modulePath))
    # The store that catalog is realised in (`<store root>/sources/`),
    # resolved here, unmonitored, so the compile finds the realisation this
    # invocation uses rather than the per-user default store.
    let storeRoot = userStoreRootOrEmpty()
    if storeRoot.len > 0:
      result.add(StoreRootEnvVarName & "=" & absolutePath(storeRoot))

proc recipeCCompilerPath*(): string =
  ## The C compiler the next recipe compile (interface extractor or provider)
  ## will hand Nim via ``--gcc.exe``: the selection ``hostCCompilerFlags``
  ## makes, exposed so its refusals can be tested without running a compile.
  ## Raises ``CCompilerUnusableError`` where the compile itself would.
  hostCCompilerPath()

proc hostCCompilerFlags(): seq[string] =
  # Windows: bump the linked stack size for any binary the engine
  # compiles on its own behalf (interface-extract runner, per-project
  # provider). Default Windows stack is 1 MB; the recipe-evaluation
  # path executes deeply-recursive macro-expansion code under a
  # singleton thread (no async, no fan-out), and the resulting binary
  # routinely overflows that limit with STATUS_STACK_OVERFLOW
  # (-1073741571 / 0xC00000FD) on recipes that import the whole
  # ``repro_dsl_stdlib`` umbrella. POSIX gets a much larger default
  # stack from the kernel (8 MB on Linux, 8 MB on macOS) so this is a
  # Windows-only adjustment. Emitted regardless of whether
  # ``hostCCompilerPath`` resolved — the flag is honoured by every
  # supported toolchain (winlibs gcc, MSYS2 mingw64, MSVC link.exe via
  # ``--passL:/STACK:`` equivalent).
  when defined(windows):
    result.add("--passL:-Wl,--stack,16777216")

  # The compiler, its family, and (macOS bootstrap clang) its SDK: the
  # flags the profile compile passes too (``c_compiler.nimCCompilerFlags``).
  result.add(nimCCompilerFlags(hostCCompilerPath()))

proc walkLibSrcPathsInto(libsRoot: string; sink: var seq[string]) =
  ## Walks ``<libsRoot>/<name>/src`` and appends every existing entry to
  ## ``sink``. Follows symlinked dirs so cross-repo libraries vendored
  ## via symlink (codetracer's ``ct_test_nim_unittest`` adapter etc.)
  ## participate. Idempotent — the caller deduplicates the final list.
  if not dirExists(extendedPath(libsRoot)):
    return
  # TODO(win-longpath): walk results escape; needs review
  for path in walkDir(libsRoot):
    if path.kind in {pcDir, pcLinkToDir}:
      let src = path.path / "src"
      if dirExists(extendedPath(src)):
        sink.add(src)

proc reprobuildLibsRootFromEnv(): string =
  ## ``$REPROBUILD_LIBS_DIR`` is the explicit operator override for
  ## "where reprobuild's libs/ live". Set by the engine when invoking
  ## an out-of-tree provider compile; mirrors ``$REPROBUILD_REPO_ROOT``
  ## except it points at the libs dir directly. Empty when not set.
  let direct = getEnv(ReprobuildLibsOverrideEnvVars[0])
  if direct.len > 0:
    return direct
  let repoRoot = getEnv(ReprobuildLibsOverrideEnvVars[1])
  if repoRoot.len > 0:
    return repoRoot / "libs"
  ""

proc reprobuildSourceRootFromBinaryLocation*(exePath = ""): string =
  ## Derive the source checkout containing a local
  ## ``<reprobuild-root>/build/bin/repro`` binary. Installed binaries do not
  ## have this layout and deliberately return an empty string; their wrapper
  ## supplies ``REPROBUILD_SOURCE_ROOT`` instead.
  ##
  ## Without ``exePath`` the binary is this process's image, and for a
  ## process that runs a staged copy of another image (the dev-mode user
  ## daemon, ``<state>/dev-bin/<generation>/repro-daemon``) that is the image
  ## it declared it stands in for (``declaredRunningImageSource``), as for
  ## every other source-root lookup. Anchored on the copy, a daemon-hosted
  ## interface extract of a project outside the checkout got no ``--path:``
  ## for reprobuild's libs and could not compile its recipe.
  let resolvedExe =
    if exePath.len > 0: exePath
    elif declaredRunningImageSource().len > 0: declaredRunningImageSource()
    else: getAppFilename()
  if resolvedExe.len == 0:
    return ""
  let candidateRoot = resolvedExe.parentDir.parentDir.parentDir
  let marker = candidateRoot / "libs" / "repro_project_dsl" / "src" /
    "repro_project_dsl.nim"
  if fileExists(extendedPath(marker)):
    return candidateRoot
  ""

proc reprobuildLibsRootFromBinaryLocation(): string =
  ## When the running ``repro`` binary lives inside a reprobuild source
  ## checkout, derive the libs root from the validated checkout root.
  let sourceRoot = reprobuildSourceRootFromBinaryLocation()
  if sourceRoot.len == 0:
    return ""
  sourceRoot / "libs"

proc siblingReprobuildLibsRoot(workDir: string): string =
  ## When a recorder repo is checked out as a sibling of reprobuild
  ## (``D:/m/dev/codetracer-foo-recorder/`` next to
  ## ``D:/m/dev/reprobuild/``) the develop-mode convention is for the
  ## consumer to find reprobuild's libs at ``../reprobuild/libs/``.
  ## This is the equivalent of the recorder dev-shell scripts' sibling
  ## detection (``scripts/detect-siblings.sh`` etc.) lifted into the
  ## reprobuild engine itself so consumers don't have to redo it.
  let candidate = workDir.parentDir / "reprobuild" / "libs"
  let marker = candidate / "repro_project_dsl" / "src" / "repro_project_dsl.nim"
  if fileExists(extendedPath(marker)):
    return candidate
  ""

proc workDirIsReprobuildTree(workDir: string): bool =
  ## True when ``workDir`` IS itself a reprobuild source checkout — its own
  ## ``libs/`` is the authoritative copy of the reprobuild libs the harness
  ## compiles against, so no EXTERNAL root is consulted.
  fileExists(extendedPath(
    workDir / "libs" / "repro_project_dsl" / "src" / "repro_project_dsl.nim"))

proc reprobuildExternalLibsRoot(workDir: string): string =
  ## The reprobuild ``libs/`` root a NON-reprobuild consumer compiles its
  ## provider/interface recipes against, resolved EXACTLY as
  ## ``reproLibPathFlags`` does: ``$REPROBUILD_LIBS_DIR`` /
  ## ``$REPROBUILD_REPO_ROOT`` → the running ``repro`` binary's own checkout →
  ## a sibling ``../reprobuild/`` checkout. Empty when ``workDir`` IS itself a
  ## reprobuild tree (its ``libs/`` is already the authoritative copy) or when
  ## no external root is found.
  ##
  ## This is the single source of truth for "which reprobuild libs does the
  ## harness use", consumed BOTH by ``reproLibPathFlags`` (to build the
  ## ``--path:`` flags) AND by ``reproLibSources`` (to fold those libs into the
  ## provider-nimcache freshness key). Without the latter, an out-of-tree
  ## reprobuild lib edit would NOT change the nimcache key — the shared
  ## nimcache would then reuse a STALE compiled ``repro_interface_artifacts``,
  ## and the harness would emit interface artifacts the freshly-built ``repro``
  ## binary cannot validate (an interface/provider fingerprint skew across the
  ## harness↔binary boundary).
  if workDirIsReprobuildTree(workDir):
    return ""
  result = reprobuildLibsRootFromEnv()
  if result.len == 0:
    result = reprobuildLibsRootFromBinaryLocation()
  if result.len == 0:
    result = siblingReprobuildLibsRoot(workDir)

proc recipeSdkRoot*(workDir: string): string =
  ## The root of the reprobuild source tree a recipe in ``workDir`` compiles
  ## against: ``workDir`` itself when it IS a reprobuild tree (reprobuild's
  ## own recipe), else the external SDK ``reprobuildExternalLibsRoot`` picks.
  ## "" when there is none. A caller that has to name "the checkout the SDK
  ## came from" (an envelope-skew remedy) asks this, so it names the same
  ## tree the compile used.
  if workDirIsReprobuildTree(workDir):
    return absolutePath(workDir)
  let libs = reprobuildExternalLibsRoot(workDir)
  if libs.len > 0: absolutePath(libs).parentDir else: ""

proc explicitSourceEnv(envName: string): string =
  ## ``$<envName>`` when the caller set it, "" when it is unset OR still holds
  ## the value this CLI seeded itself (``seedSourcePackageEnvironment``). A
  ## seeded root is the engine's own build-time snapshot, a default: it must
  ## rank below the consumer's sibling checkout, or a workspace whose pinned
  ## ``repro`` lags the tree being compiled would compile that tree against
  ## the engine's older copy of a library (e.g. runquota's ``withWidthRange``
  ## missing in 0.2.18's snapshot).
  if envName in seededSourcePackageEnvironmentNames(): ""
  else: getEnv(envName)

proc markedPackageRoot(candidate, marker: string): string =
  if candidate.len == 0:
    return ""
  if fileExists(extendedPath(candidate / marker)):
    return candidate
  let srcCandidate = candidate / "src"
  if fileExists(extendedPath(srcCandidate / marker)):
    return srcCandidate

proc resolveBootstrapPackagePath*(envName: string;
                                  candidates: openArray[string];
                                  marker: string;
                                  builtCandidate = ""): string =
  ## MR14 — mirror ``config.nims``'s ``addPackagePath`` resolution shape
  ## so the recipe-compile (extract_runner) ``nim c`` invocation sees the
  ## same sibling source-only dependencies that reprobuild itself sees
  ## when it is compiled. ``config.nims`` is loaded by ``nim`` when the
  ## current directory is the reprobuild repo root; the recipe-compile
  ## step runs from the *consumer* repo's workdir so it never loads
  ## reprobuild's ``config.nims``. Without this helper, an ``import``
  ## that the dev-shell could resolve (e.g. ``import nimcrypto/sha2``
  ## inside ``repro_project_dsl``) fails at extract_runner compile time
  ## with ``Error: cannot open file: nimcrypto/sha2``.
  ##
  ## Resolution order (mirrors ``config.nims:112-121``):
  ## 1. ``$<envName>`` environment variable (if set and contains marker)
  ## 2. each candidate path in declaration order (if it contains marker)
  ## 3. the source root captured when ``repro`` was built
  ## 4. "" (caller skips the ``--path:`` flag entirely)
  let envPath = markedPackageRoot(explicitSourceEnv(envName), marker)
  if envPath.len > 0:
    return envPath
  for candidate in candidates:
    let resolved = markedPackageRoot(candidate, marker)
    if resolved.len > 0:
      return resolved
  # Seeded (engine snapshot) value: only after every checkout candidate.
  let seededPath = markedPackageRoot(getEnv(envName), marker)
  if seededPath.len > 0:
    return seededPath
  markedPackageRoot(builtCandidate, marker)

# ---------------------------------------------------------------------------
# Sibling-first packages: the sibling-source policy `config.nims` applies,
# applied here by the same routine (Unified-Locking-And-Hooks.md §13.5, "The
# sources a recipe compile reads", amended 2026-11-22).
#
# `config.nims` resolves the packages it registers with
# `addSiblingFirstPackagePath` sibling-first, unless the sibling is stale
# against the revision the repository pins and a pinned tree is named (or
# `REPRO_SIBLING_POLICY=pin`). This replay used to resolve them `$<PKG>_SRC`
# first, then the sibling, then the tree compiled into this engine — so the
# pre-push gate compiled reprobuild's recipe against other sources than
# `just lint` did, and against the engine's own snapshot when the pusher was
# not in the dev shell: an extraction failed on an `undeclared routine` the
# pinned `nim-shm-gset` defines and the engine's older snapshot lacks. Now both ask
# `repro_core/sibling_source_policy.chooseSiblingSource`.
# ---------------------------------------------------------------------------

proc recipeConfigurationWorkspaceRoots*(modulePath: string): seq[string] =
  ## The workspace roots a compile whose main module is ``modulePath``
  ## reaches through the recipe's configuration: the parent of every
  ## directory, the recipe's own and each ancestor, that holds a
  ## configuration file Nim reads (`recipeConfigCandidateFiles`: the
  ## `RecipeConfigFileNames`, and in the recipe's own directory also its
  ## `<name>.nims` / `<name>.nim.cfg` / `<name>.nimcfg`), since such a file
  ## names its siblings as `../<name>` (reprobuild's `config.nims` does).
  if modulePath.len == 0:
    return
  for path in recipeConfigCandidateFiles(modulePath):
    if fileExists(extendedPath(path)):
      let parent = path.parentDir.parentDir
      if parent.len > 0 and parent notin result:
        result.add(parent)

type SiblingSourceUnavailableError* = object of CatchableError
  ## A recipe compile against a reprobuild source CHECKOUT found no
  ## acceptable source for a package that checkout pins: the only sibling is
  ## stale against the pin, or there is no sibling, no pinned tree is named,
  ## and the only other candidate is a tree compiled into this engine that
  ## nothing shows to be the pin. Compiling would read the wrong sources and
  ## fail (or pass) for reasons that are not the recipe's, so it is refused,
  ## naming the sibling and the pin.

const SiblingFirstPackageEnvNames* = ["SHM_GSET_SRC", "CLI_SPEC_SRC",
  "ENTRYPOINTS_SRC", "EXEC_PROTOCOLS_SRC", "CONFUTILS_SRC"]
  ## The packages `config.nims` registers with `addSiblingFirstPackagePath`.
  ## Keep in step with that file.

const BootstrapPackageLibraries* = [
  ("IO_MON_SRC", @["STACKABLE_HOOKS_SRC", "SHM_GSET_SRC", "CLI_SPEC_SRC"])]
  ## `(package, libraries it builds on)` among the bootstrap packages: a recipe
  ## compile takes each package and its libraries from ONE side, the
  ## project's or this engine's own copy
  ## (`bootstrapSiblingPackagePathFlagsFor`). io-mon's are the ones its
  ## `config.nims` puts on its own path (`$STACKABLE_HOOKS_SRC`,
  ## `$SHM_GSET_SRC`, `$CLI_SPEC_SRC`); keep in step with that file.

proc bootstrapPackageHasLibraries(envName: string): bool =
  for (dependent, _) in BootstrapPackageLibraries:
    if dependent == envName: return true

proc sdkIsSourceCheckout(sdkRoot: string): bool =
  ## A git working tree (an ordinary clone's `.git` directory, or a linked
  ## worktree's `.git` file), as opposed to a store snapshot or an installed
  ## prefix. Only a checkout's pins can disagree with the tree compiled into
  ## this engine: a snapshot this engine was built from IS that tree.
  sdkRoot.len > 0 and (dirExists(extendedPath(sdkRoot / ".git")) or
    fileExists(extendedPath(sdkRoot / ".git")))

var rejectedSiblingPinNotices {.threadvar.}: HashSet[string]
  ## The rejected-pin notices `sdkPinnedSiblingRevision` has printed.

proc sdkPinnedSiblingRevision(sdkRoot, name: string): string =
  ## The revision the SDK at ``sdkRoot`` pins for the sibling directory
  ## ``name``, read exactly as `config.nims`'s `pinnedSiblingRevision` reads
  ## it (`pinnedSiblingRevisionIn`): its `repro.lock`, then the direct inputs
  ## of its `flake.lock`, then `.github/sibling-repos`.
  proc textOf(path: string): string =
    try:
      if fileExists(extendedPath(path)): readFile(extendedPath(path)) else: ""
    except CatchableError: ""
  if sdkRoot.len == 0: return ""
  let checked = pinnedSiblingRevisionCheckedIn(textOf(sdkRoot / "repro.lock"),
    flakeLockDirectPins(textOf(sdkRoot / "flake.lock")),
    textOf(sdkRoot / ".github" / "sibling-repos"), name)
  if checked.rejected.len > 0:
    # Treated as pinning nothing, and said once per record: the value is not
    # a commit id (nor, in `.github/sibling-repos`, a branch name), so it is
    # neither handed to git nor printed in a command to run.
    let notice = "repro: notice: " & sdkRoot / checked.source & " pins '" &
      name & "' at " & checked.rejected.escape() & ", which is not a " &
      "commit id" & (if checked.source == ".github/sibling-repos":
        " or a branch name" else: "") & "; treated as pinning nothing"
    if not rejectedSiblingPinNotices.containsOrIncl(notice):
      try:
        stderr.writeLine(notice)
      except IOError:
        discard
  checked.pin

proc recipeRepositoryRoot*(modulePath: string): string =
  ## The repository a recipe module lies in: the nearest directory, the
  ## recipe's own or an ancestor, holding a `.git` entry (an ordinary
  ## clone's directory or a linked worktree's file). "" when there is none,
  ## as for a recipe in a store snapshot.
  if modulePath.len == 0:
    return ""
  var dir = absolutePath(modulePath).parentDir()
  while dir.len > 0:
    if dirExists(extendedPath(dir / ".git")) or
        fileExists(extendedPath(dir / ".git")):
      return dir
    let parent = dir.parentDir()
    if parent == dir or parent.len == 0:
      break
    dir = parent
  ""

var currentBuildProjectRoot {.threadvar.}: string
  ## The root of the project the running build is for, while it compiles the
  ## recipe of a cross-repo PRODUCER of that project
  ## (`withBuildProjectRoot`): the consumer, as the build names it
  ## (`repro build`'s project root, handed to the extraction helper as
  ## `--build-project-root`). "" otherwise.

proc buildProjectRoot*(): string =
  ## The project the running build is for (`currentBuildProjectRoot`), ""
  ## outside a build.
  currentBuildProjectRoot

proc enterBuildProjectRoot*(root: string): string =
  ## Marks ``root`` as the project the running build is for, unless an outer
  ## build already set one (a producer's own sub-build keeps its consumer).
  ## Answers the previous value, for `leaveBuildProjectRoot`.
  result = currentBuildProjectRoot
  if currentBuildProjectRoot.len == 0:
    currentBuildProjectRoot = root

proc leaveBuildProjectRoot*(previous: string) =
  ## Restores what `enterBuildProjectRoot` answered.
  currentBuildProjectRoot = previous

template withBuildProjectRoot*(root: string; body: untyped) =
  ## Run ``body`` with ``root`` as the project the build is for
  ## (`currentBuildProjectRoot`), so the recipe compiles it runs judge a
  ## workspace sibling the producer's own repository does not pin against
  ## the consumer's pin (`siblingPinAuthority`). An empty ``root`` changes
  ## nothing.
  let savedBuildProjectRoot = currentBuildProjectRoot
  if root.len > 0:
    currentBuildProjectRoot = root
  try:
    body
  finally:
    currentBuildProjectRoot = savedBuildProjectRoot

proc siblingPinAuthority(sdkRoot, recipeRoot, envName,
    siblingName: string; buildRoot = ""): tuple[root, pin: string] =
  ## The tree whose pin a workspace sibling ``siblingName`` of package
  ## ``envName`` is judged against, and that pin.
  ##
  ## For a package compiled into the recipe of ANOTHER project
  ## (``recipeRoot``, its repository: not ``sdkRoot`` and not a reprobuild
  ## tree), that is the recipe's repository whenever it pins the sibling:
  ## the project's develop-mode checkouts are the side its own build takes,
  ## and they move with its pins, not with this engine's. Judged against the engine's
  ## pins instead, an io-mon sibling exactly at the project's pin was called
  ## stale as soon as the engine's own io-mon pin moved past it; the
  ## engine's copy stood in for io-mon while the libraries stayed the
  ## project's checkouts, and the one-side rule refused the set (measured
  ## 2026-12-06 on codetracer's pre-push, engine built from reprobuild
  ## d525c28bd5: io-mon 0e76510 at codetracer's pin, engine pin 82e4ce5).
  ## runquota was judged the same way (codetracer 607f48d9936 pins
  ## 8160685d8856, the engine 19a616f2ef07).
  ##
  ## When the recipe's repository does not pin the sibling, the project the
  ## build is for (``buildRoot``: the consumer, when the recipe is one of its
  ## cross-repo producers) is asked next. A producer such as isonim pins
  ## none of io-mon and its libraries; judged against the engine's pin, the
  ## io-mon sibling at codetracer's pin was replaced by the engine's copy and
  ## codetracer's build was refused while loading isonim (measured
  ## 2026-12-07, engine built from reprobuild c4b3f27b40, codetracer
  ## 607f48d9936).
  ##
  ## Only when neither pins the sibling, and for the engine's own recipe
  ## (any reprobuild tree's), does ``sdkRoot``'s pin apply.
  proc otherThanSdk(root: string): bool =
    root.len > 0 and
      cmpPaths(os.normalizedPath(absolutePath(root)),
        os.normalizedPath(absolutePath(sdkRoot))) != 0 and
      not workDirIsReprobuildTree(root)
  if otherThanSdk(recipeRoot):
    let pin = sdkPinnedSiblingRevision(recipeRoot, siblingName)
    if pin.len > 0:
      return (recipeRoot, pin)
    if otherThanSdk(buildRoot):
      let buildPin = sdkPinnedSiblingRevision(buildRoot, siblingName)
      if buildPin.len > 0:
        return (buildRoot, buildPin)
  (sdkRoot, sdkPinnedSiblingRevision(sdkRoot, siblingName))

proc packageCheckoutOf(packageRoot: string): string =
  ## The checkout a package root lies in (`../nim-shm-gset/src` is in
  ## `../nim-shm-gset`), as `config.nims`'s `siblingCheckout` derives it.
  if packageRoot.extractFilename() == "src": packageRoot.parentDir()
  else: packageRoot

proc recipeOwnPackageRoot(sdkRoot, recipeRoot, marker: string): string =
  ## The package root (``marker``'s directory, at the repository's top or
  ## under its `src`) inside the recipe's OWN repository ``recipeRoot``, when
  ## that repository IS the package: runquota's recipe, compiled in
  ## runquota's checkout, has runquota there. "" otherwise, and for the
  ## engine's own recipe (``sdkRoot``, or any reprobuild tree), whose
  ## packages are siblings.
  ##
  ## That tree is the package's source for the compile, ahead of every other
  ## candidate and judged against no pin: it is the checkout under test.
  ## Ranked behind a checkout beside the engine's source tree, runquota's own
  ## CI compiled setup-reprobuild's runquota clone (Reprobuild's pin, depth 1,
  ## there because the engine build needs it) instead of the checkout, and
  ## once that clone was judged against runquota's own lock it was refused
  ## (runquota PR #54, 2026-12-07, engine pin f4029128).
  if recipeRoot.len == 0 or
      cmpPaths(os.normalizedPath(absolutePath(recipeRoot)),
        os.normalizedPath(absolutePath(sdkRoot))) == 0 or
      workDirIsReprobuildTree(recipeRoot):
    return ""
  markedPackageRoot(recipeRoot, marker)

proc siblingGitQuery(checkout: string; args: openArray[string]):
    tuple[output: string; code: int] =
  ## `git -C <checkout> <args>` with the hook's repository-selecting
  ## variables removed and lazy fetching off: a probe never fetches, and a
  ## pin the sibling does not have locally is a sibling that is not ahead
  ## of it. The same terms as `config.nims`'s `siblingGit`.
  let git = findExe("git")
  if git.len == 0:
    return ("", -1)
  let env = newEnvTable()
  for key, value in envPairs():
    if key notin RepositorySelectingGitVariables:
      env[key] = value
  env["GIT_NO_LAZY_FETCH"] = "1"
  var argv = @["-C", checkout]
  for a in args: argv.add(a)
  # Standard output only (`gitRunSeparated`): these answers are parsed, and a
  # git warning on stderr must not become part of a revision. A failure to
  # run is a non-zero status, which every caller reads as "cannot tell".
  let run = gitRunSeparated(git, argv, env)
  (run.output, run.code)

proc observeSiblingCheckout*(checkout, pin: string;
    siblingPresent, envPinPresent: bool): SiblingObservation =
  ## The engine's observation of one sibling, by the same three git
  ## questions `config.nims` asks. Git is asked only when there is a pin
  ## and a checkout to compare.
  result = SiblingObservation(siblingPresent: siblingPresent,
    envPinPresent: envPinPresent, pin: pin)
  if not siblingPresent or pin.len == 0:
    return
  let head = siblingGitQuery(checkout, ["rev-parse", "HEAD"])
  if head.code != 0:
    return
  result.headRev = head.output.strip()
  let status = siblingGitQuery(checkout,
    ["status", "--porcelain", "--untracked-files=no"])
  if status.code == 0:
    result.dirtyKnown = true
    result.dirty = status.output.strip().len > 0
  result.atOrAhead = siblingGitQuery(checkout,
    ["merge-base", "--is-ancestor", "--end-of-options", pin, "HEAD"]).code == 0
  if not result.atOrAhead:
    # A pin the sibling never fetched is not an ancestor either; the report
    # then says to fetch it (`SiblingObservation.pinMissing`).
    result.pinMissing = siblingGitQuery(checkout,
      ["cat-file", "-e", "--end-of-options", pin]).code != 0

proc staleSiblingRefusal(sdkRoot, envName, marker, checkout, pin,
    why: string): string =
  ## The refusal of a stale sibling (`sskStaleSibling`), in one wording for
  ## every package: the package and its variable, the sibling and the pin
  ## (``why`` carries the sibling's HEAD, `chooseSiblingSource`), and the
  ## three ways out.
  let siblingName = checkout.extractFilename()
  "no acceptable source for " & envName & " (" & marker & "): " &
    sdkRoot & " pins '" & siblingName & "' at " & pin & ", but " & why &
    ", and $" & envName & " names no tree of the pin; compiling against " &
    "it would not compile what " & sdkRoot & " builds. Check the sibling " &
    "out at the pin (`git -C " & quoteShell(checkout) & " checkout " &
    quoteShell(pin) &
    "`), or set " & envName & " to a tree of that revision (the " &
    "development shell exports it), or set " & SiblingPolicyEnvVar &
    "=sibling to compile against the checkout as it is"

type EngineSourceIdentity* = object
  ## The reprobuild source tree THIS engine was built from, when the engine
  ## can name it, and the package roots it was built with. For an SDK tree
  ## that is not a checkout (a store copy of the sources, an installed
  ## layout), the one fact that makes a stale workspace sibling recoverable:
  ## when the SDK IS this tree, the roots it was built with ARE the trees its
  ## pins name -- the package build takes both from the same flake inputs.
  roots*: seq[string]
    ## the tree, as each arm names it (`runningEngineSourceIdentity`)
  builtRoots*: seq[(string, string)]
    ## `(envName, root)`: the package roots it was built with

proc runningEngineSourceIdentity*(): EngineSourceIdentity =
  ## This process's `EngineSourceIdentity`, from the two places an engine is
  ## told where its own sources are:
  ##
  ##   * `$REPROBUILD_SOURCE_ROOT` while it still holds the value the
  ##     package's wrapper (or this engine's start-up) SEEDED -- recorded in
  ##     `SeededSourceEnvironmentVar`, so a value the caller set is not taken
  ##     for the engine's own tree -- with the roots compiled into the image
  ##     (`BuiltSourcePackageRoots`);
  ##   * the installed layout beside the running image
  ##     (`installedLayoutSourceRoots`), whose `share/repro/src` trees are the
  ##     ones the release was assembled with; an installed-prefix image
  ##     compiles in no roots of its own.
  ##
  ## A tree named NEITHER way is foreign: nothing shows the roots compiled
  ## into this engine to be the revisions it pins.
  if ReprobuildSourceRootEnvVar in seededSourcePackageEnvironmentNames():
    let seeded = getEnv(ReprobuildSourceRootEnvVar)
    if seeded.len > 0:
      result.roots.add(seeded)
      for entry in BuiltSourcePackageRoots:
        if entry[1].len > 0:
          result.builtRoots.add(entry)
  for prefix in runningImagePrefixCandidates():
    let layout = installedLayoutSourceRoots(prefix)
    if layout.len > 0:
      for entry in layout:
        if entry[0] == ReprobuildSourceRootEnvVar: result.roots.add(entry[1])
        else: result.builtRoots.add(entry)
      break

proc builtRootOf(identity: EngineSourceIdentity; envName: string): string =
  for entry in identity.builtRoots:
    if entry[0] == envName:
      return entry[1]

proc isEngineSourceTree(identity: EngineSourceIdentity;
    sdkRoot: string): bool =
  if sdkRoot.len == 0: return false
  let wanted = os.normalizedPath(absolutePath(sdkRoot))
  for root in identity.roots:
    if root.len > 0 and
        cmpPaths(os.normalizedPath(absolutePath(root)), wanted) == 0:
      return true
  false

proc staleSiblingRoot(identity: EngineSourceIdentity; sdkRoot, envName,
    marker, checkout, pin, why: string; notices: var seq[string]): string =
  ## What a compile reads for a package whose chosen root is a workspace
  ## sibling stale against the pin ``sdkRoot`` records (`sskStaleSibling`).
  ##
  ##   * ``sdkRoot`` is a source checkout: refused
  ##     (`SiblingSourceUnavailableError`, `staleSiblingRefusal`). Its pins
  ##     describe a tree being worked on, and only the developer can say
  ##     which revision of the sibling it needs.
  ##   * ``sdkRoot`` is THIS engine's own source tree (`isEngineSourceTree`)
  ##     and the root it was built with for the package holds ``marker``:
  ##     that root, and a notice in ``notices``. The engine was built against
  ##     exactly the trees its pins name, so the pinned tree is at hand.
  ##     Measured 2026-11-21: a plain `repro exec` in the
  ##     reprobuild checkout compiles the dev env's extraction against the
  ##     packaged engine's store copy of its sources, and took an io-mon
  ##     sibling far behind that copy's pin.
  ##   * otherwise (a foreign snapshot or installed tree, or no built root):
  ##     refused, as for a checkout.
  if not sdkIsSourceCheckout(sdkRoot) and
      identity.isEngineSourceTree(sdkRoot):
    let built = markedPackageRoot(identity.builtRootOf(envName), marker)
    if built.len > 0:
      notices.add("repro: notice: " & envName & ": compiling against " &
        built & ", the tree this engine was built with for the revision " &
        pin & " its sources (" & sdkRoot & ") pin, instead of the sibling " &
        checkout & ": " & why & ". Check the sibling out at or after the " &
        "pin (`git -C " & quoteShell(checkout) & " checkout " &
        quoteShell(pin) &
        "`), or set " & SiblingPolicyEnvVar & "=sibling to compile " &
        "against it as it is")
      return built
  raise newException(SiblingSourceUnavailableError,
    staleSiblingRefusal(sdkRoot, envName, marker, checkout, pin, why))

proc resolveSiblingFirstPackagePath*(sdkRoot, envName: string;
    candidates: openArray[string]; marker: string;
    builtCandidate: string; identity: EngineSourceIdentity;
    notices: var seq[string]; recipeRoot = ""; buildRoot = ""): string =
  ## One package of `SiblingFirstPackageEnvNames`, resolved to EXACTLY ONE
  ## root: the sibling checkout (the first of ``candidates`` holding
  ## ``marker``) or the tree `$<envName>` names, as `chooseSiblingSource`
  ## decides from the revision ``sdkRoot`` pins for it.
  ##
  ## A sibling stale against the pin, with no pinned tree named, is
  ## `staleSiblingRoot`'s: refused, or -- for this engine's own non-checkout
  ## source tree -- replaced by the root the engine was built with, noted in
  ## ``notices``.
  ##
  ## When the SDK is a source checkout and pins the package
  ## (``sdkIsSourceCheckout``), one more state raises
  ## `SiblingSourceUnavailableError` instead of compiling: there is no
  ## sibling and no pinned tree, so the only candidate left is the tree
  ## seeded from, or compiled into, this engine (``builtCandidate``), which
  ## nothing shows to be the revision the checkout pins. Otherwise the remaining order is the one
  ## ``resolveBootstrapPackagePath`` uses: the caller's `$<envName>`, then
  ## the seeded value, then ``builtCandidate``.
  ##
  ## A sibling that is there is judged against the pin of
  ## `siblingPinAuthority` (``recipeRoot``'s, when another project's recipe
  ## pins it); a missing one against ``sdkRoot``'s.
  var sibling = ""
  for candidate in candidates:
    sibling = markedPackageRoot(candidate, marker)
    if sibling.len > 0: break
  let explicitPath = markedPackageRoot(explicitSourceEnv(envName), marker)
  let checkout =
    if sibling.len > 0: packageCheckoutOf(sibling)
    elif candidates.len > 0: packageCheckoutOf(candidates[0])
    else: ""
  let siblingName = checkout.extractFilename()
  let checkoutSdk = sdkIsSourceCheckout(sdkRoot)
  let authority =
    if sibling.len > 0:
      siblingPinAuthority(sdkRoot, recipeRoot, envName, siblingName,
        buildRoot)
    else: (root: sdkRoot, pin: sdkPinnedSiblingRevision(sdkRoot, siblingName))
  let pin = authority.pin
  let envPinPresent = explicitPath.len > 0 and sibling.len > 0 and
    cmpPaths(os.normalizedPath(absolutePath(explicitPath)),
      os.normalizedPath(absolutePath(sibling))) != 0
  let policy = siblingPolicyFor(envName, getEnv(SiblingPolicyEnvVar),
    getEnv(SiblingPinnedPackagesEnvVar))
  let obs =
    if policy == spSibling or sibling.len == 0:
      SiblingObservation(siblingPresent: sibling.len > 0,
        envPinPresent: envPinPresent, pin: pin)
    else:
      observeSiblingCheckout(checkout, pin, true, envPinPresent)
  let choice = chooseSiblingSource(policy, obs)
  case choice.kind
  of sskSibling:
    return sibling
  of sskEnvPin:
    return explicitPath
  of sskStaleSibling:
    return staleSiblingRoot(identity, authority.root, envName, marker,
      checkout, pin, choice.why, notices)
  of sskAbsent:
    if explicitPath.len > 0:
      return explicitPath
    let fallback =
      block:
        let seeded = markedPackageRoot(getEnv(envName), marker)
        if seeded.len > 0: seeded else: markedPackageRoot(builtCandidate, marker)
    if checkoutSdk and pin.len > 0:
      raise newException(SiblingSourceUnavailableError,
        "no acceptable source for " & envName & " (" & marker & "): " &
        sdkRoot & " pins '" & siblingName & "' at " & pin & ", there is " &
        "no checkout of it at " & checkout & ", and $" & envName &
        " is not set" &
        (if fallback.len > 0:
           "; the tree compiled into this engine (" & fallback &
             ") is not shown to be that revision, so it is not used"
         else: "") &
        ". Check '" & siblingName & "' out at " & checkout & " at the " &
        "pin, or set " & envName & " to a tree of that revision (the " &
        "development shell exports it)")
    return fallback

proc isWorkspaceSiblingCheckout(checkout, sdkRoot: string;
    workspaceRoots: openArray[string]): bool =
  ## ``checkout`` is a repository of its own (a `.git` entry) sitting
  ## DIRECTLY in one of ``workspaceRoots`` -- `../io-mon`, `../runquota` --
  ## and not inside the SDK tree. A package vendored under the SDK's
  ## `libs/`, or nested in another sibling (`../codetracer/libs/nim-stew`,
  ## that repository's own choice), is not one: asking git about it would
  ## answer for the repository around it.
  if checkout.len == 0 or not sdkIsSourceCheckout(checkout):
    return false
  let normalized = os.normalizedPath(absolutePath(checkout))
  let sdk = os.normalizedPath(absolutePath(sdkRoot))
  if normalized == sdk or normalized.startsWith(sdk & DirSep):
    return false
  let parent = normalized.parentDir()
  for root in workspaceRoots:
    if root.len > 0 and
        cmpPaths(parent, os.normalizedPath(absolutePath(root))) == 0:
      return true
  false

proc pinCheckedSiblingRoot(identity: EngineSourceIdentity; sdkRoot,
    envName, marker, resolved: string; workspaceRoots: openArray[string];
    notices: var seq[string]; recipeRoot = ""; buildRoot = ""): string =
  ## The sibling-source policy for a package the recipe compile resolves in
  ## the PLAIN order (`resolveBootstrapPackagePath`, `resolveRunquotaRoot`:
  ## the caller's `$<PKG>_SRC` first, then the sibling): it keeps that
  ## order, and judges the root it CHOSE. When that root is a workspace
  ## sibling checkout (``isWorkspaceSiblingCheckout``) that ``sdkRoot`` pins
  ## and the sibling is stale against the pin, `staleSiblingRoot` answers
  ## (refuse, or this engine's built root with a notice); otherwise
  ## ``resolved``.
  ##
  ## Unified-Locking-And-Hooks.md §13.5, "The sources a recipe compile
  ## reads": a recipe compile against a checkout that pins a package refuses
  ## a stale sibling with no pinned tree named. That held only for the
  ## `SiblingFirstPackageEnvNames`, and io-mon is not one of them, so the dev
  ## env's interface extraction compiled an io-mon sibling far behind the
  ## pin into reprobuild's recipe and failed on an `undeclared routine`
  ## naming neither checkout (measured 2026-11-21, `repro exec` in a
  ## reprobuild checkout).
  ##
  ## A root the caller's `$<PKG>_SRC` names is the caller's pinned tree and
  ## is not judged -- unless it IS the sibling, which is the sibling (as
  ## `envPinPresent` reads it). `REPRO_SIBLING_POLICY=sibling` compiles the
  ## checkout as it is; `=pin` treats a sibling not AT the pin as stale, as
  ## it does for a sibling-first package with no pinned tree named.
  ##
  ## The recipe's own tree (`recipeOwnPackageRoot`) is never judged: it is
  ## the package itself, not a sibling of the recipe.
  result = resolved
  if resolved.len == 0:
    return
  let ownRoot = recipeOwnPackageRoot(sdkRoot, recipeRoot, marker)
  if ownRoot.len > 0 and cmpPaths(os.normalizedPath(absolutePath(resolved)),
      os.normalizedPath(absolutePath(ownRoot))) == 0:
    return
  let checkout = packageCheckoutOf(resolved)
  if not isWorkspaceSiblingCheckout(checkout, sdkRoot, workspaceRoots):
    return
  let policy = parseSiblingPolicy(getEnv(SiblingPolicyEnvVar))
  if policy == spSibling:
    return
  # The pin is ``recipeRoot``'s when another project's recipe pins the
  # sibling (`siblingPinAuthority`), else ``sdkRoot``'s.
  let authority = siblingPinAuthority(sdkRoot, recipeRoot, envName,
    checkout.extractFilename(), buildRoot)
  let pin = authority.pin
  if pin.len == 0:
    return
  let choice = chooseSiblingSource(policy,
    observeSiblingCheckout(checkout, pin, siblingPresent = true,
      envPinPresent = false))
  if choice.kind == sskStaleSibling:
    result = staleSiblingRoot(identity, authority.root, envName, marker,
      checkout, pin, choice.why, notices)

proc resolveCtTestRunnerAdapterPath(anchorRoot: string): string =
  let envRoot = getEnv("REPRO_CT_TEST_RUNNER_SRC")
  if envRoot.len > 0:
    let candidate = envRoot / "libs" / "ct_test_runner_adapter" / "src"
    if fileExists(extendedPath(candidate / "ct_test_runner_adapter.nim")):
      return candidate
  if anchorRoot.len > 0:
    let candidate = anchorRoot.parentDir / "reprobuild-ct-test-runner" /
      "libs" / "ct_test_runner_adapter" / "src"
    if fileExists(extendedPath(candidate / "ct_test_runner_adapter.nim")):
      return candidate
  ""

proc resolveCtIncrementalAdapterPath(anchorRoot: string): string =
  ## Mirrors ``config.nims``'s incremental-test-seam order and must keep
  ## mirroring it: the user override first, then the live sibling working tree,
  ## then the materialised ``codetracer-src`` pin, then the standalone copy in
  ## ``reprobuild-ct-test-runner``. The sibling has to outrank the pin here for
  ## the same reason it does there — an edit to the seam in a workspace
  ## checkout must reach the next compile without re-materialising an input.
  for codeTracerRoot in [getEnv("CODETRACER_SRC"),
                         anchorRoot.parentDir / "codetracer" / "src",
                         getEnv("CODETRACER_PINNED_SRC")]:
    let candidate = markedPackageRoot(
      codeTracerRoot, "ct_incremental_adapter.nim")
    if candidate.len > 0:
      return candidate
  for runnerRoot in [getEnv("REPRO_CT_TEST_RUNNER_SRC"),
                     anchorRoot.parentDir / "reprobuild-ct-test-runner"]:
    let candidate = runnerRoot / "libs" / "ct_incremental_adapter" / "src"
    if fileExists(extendedPath(candidate / "ct_incremental_adapter.nim")):
      return candidate
  ""

proc resolveRunquotaRoot(anchorRoot, consumerParent: string;
    ownRoot = ""): string =
  ## runquota's checkout root for a recipe compile: ``ownRoot`` first -- the
  ## recipe's own repository when that is runquota (`recipeOwnPackageRoot`)
  ## -- then the caller's `$RUNQUOTA_SRC`, the consumer's own sibling
  ## (``consumerParent``), the checkout beside the engine's source tree, and
  ## the seeded engine snapshot last (see ``explicitSourceEnv``).
  ##
  ## The consumer's sibling outranks the engine-adjacent checkout
  ## (Unified-Locking-And-Hooks.md §13.5, "The sources a recipe compile
  ## reads"). The root chosen here is judged against the consumer's pin
  ## (`siblingPinAuthority`), and the consumer's workspace is where a
  ## checkout of that pin lives. The checkout beside the engine's source
  ## tree is there because the ENGINE build needs it, at the engine's pin:
  ## when a source-built engine sits outside the consumer's workspace (CI's
  ## `setup-reprobuild`), trying it first refused every consumer whose
  ## runquota pin differs from the engine's, though its own sibling sat at
  ## exactly that pin. It remains the fallback for a consumer with no
  ## runquota of its own. In a workspace where the engine's checkout is the
  ## consumer's sibling the two candidates are the same directory.
  let marker = "libs" / "runquota_core" / "src" / "runquota_core.nim"
  for candidate in [ownRoot,
                    explicitSourceEnv("RUNQUOTA_SRC"),
                    (if consumerParent.len > 0: consumerParent / "runquota"
                     else: ""),
                    anchorRoot.parentDir / "runquota",
                    getEnv("RUNQUOTA_SRC")]:
    if candidate.len > 0 and fileExists(extendedPath(candidate / marker)):
      return candidate
  ""

type SiblingPackagePaths* = object
  ## `bootstrapSiblingPackagePathFlagsFor`'s answer.
  flags*: seq[string]
    ## the `--path:` flags
  notices*: seq[string]
    ## one line per package compiled from this engine's built root instead
    ## of a stale sibling (`staleSiblingRoot`), for the caller to print
  displaced*: seq[string]
    ## the workspace sibling CHECKOUTS of packages resolved to a root outside
    ## them -- the engine's built root standing in for a stale sibling, or a
    ## tree the caller's `$<PKG>_SRC` (or `REPRO_SIBLING_POLICY=pin`) chose.
    ## No other `--path` of the compile may point into one
    ## (`dropDisplacedSiblingPaths`), or a module only the sibling has would
    ## still resolve from it, and one library would come from two revisions.
  displacedRoots*: seq[(string, string)]
    ## `(envName, root)` for each package of ``displaced``: the root the
    ## resolver chose instead of the sibling. A compile whose main module is
    ## the recipe evaluates the recipe's `config.nims` itself, so nothing can
    ## drop what that file adds; told `$<envName>` = this root, the file
    ## selects the same root (`providerCompileSourceEnvironment`).
  chosenRoots*: seq[(string, string)]
    ## `(envName, root)` for every package resolved: the one root each
    ## layer of the compile takes for it. The provider compile hands it to
    ## its child as `$<envName>` wherever the inherited value names another
    ## tree (`providerCompileSourceSelection`), so a configuration that adds
    ## `$<envName>` after the sibling -- codetracer's -- cannot put a second
    ## root of the package, such as the engine's seeded copy, ahead of it.

proc pathIsWithin(path, dir: string): bool =
  ## ``path`` is ``dir`` or lies under it, both made absolute and normalized.
  if path.len == 0 or dir.len == 0: return false
  let p = os.normalizedPath(absolutePath(path))
  let d = os.normalizedPath(absolutePath(dir))
  cmpPaths(p, d) == 0 or p.startsWith(d & DirSep)

proc dropDisplacedSiblingPaths*(command: var seq[string]; moduleArg: string;
    displaced: openArray[string]) =
  ## Removes every `--path:` before ``moduleArg`` that names a directory
  ## inside one of the ``displaced`` sibling checkouts
  ## (`SiblingPackagePaths.displaced`). The recipe's own configuration
  ## (`recipeConfigSearchPathFlags`) is the usual source of one: reprobuild's
  ## `config.nims`, evaluated without the engine's seeded roots, falls back to
  ## a stale `../io-mon/src` the resolver has replaced.
  ##
  ## Dropped, not excluded: a lone `--excludePath:` would stop
  ## `splitSearchPathReassertion` moving the SDK's reassertion out of the
  ## argv (it moves only exclude-then-re-add pairs), and the argv would grow
  ## past Windows' command-line limit again.
  if displaced.len == 0:
    return
  var kept: seq[string]
  var beforeModule = true
  for arg in command:
    if arg == moduleArg: beforeModule = false
    if beforeModule and arg.startsWith("--path:"):
      let dir = arg["--path:".len .. ^1]
      var inside = false
      for checkout in displaced:
        if pathIsWithin(dir, checkout):
          inside = true
          break
      if inside: continue
    kept.add(arg)
  command = kept

proc samePackageRoot(a, b: string): bool =
  ## ``a`` and ``b`` name the same directory, both made absolute and
  ## normalized.
  a.len > 0 and b.len > 0 and
    cmpPaths(os.normalizedPath(absolutePath(a)),
      os.normalizedPath(absolutePath(b))) == 0

type ResolvedBootstrapPackage = object
  ## One package as `bootstrapSiblingPackagePathFlagsFor` resolved it, with
  ## what `bootstrapSiblingPackagePathFlagsFor` needs to tell which side it came
  ## from.
  envName, marker, root: string
  candidates: seq[string]
    ## the workspace candidates the resolver tried (``anchored``)
  engineCopy: bool
    ## the root is this engine's own copy: neither a tree the caller named
    ## in `$<envName>` nor a workspace checkout among ``candidates``, but the
    ## value this engine seeded or the root it was built with
  sameAsEngine: bool
    ## the root IS one of the trees this engine has for the package
    ## (`engineRootsOf`), however it was reached: a development shell that
    ## names the very trees the engine was built with names the engine's
    ## revision set, not another one

proc resolvedFromEngineCopy(envName, marker, root: string;
    candidates: openArray[string]): bool =
  ## Whether ``root``, resolved for ``envName``, is this engine's own copy of
  ## the package rather than the project's. The project's side is a tree the
  ## caller named (`explicitSourceEnv`: a development shell naming its pinned
  ## input) or a workspace checkout (a candidate: the develop-mode sibling).
  ## Anything else the resolver can answer -- the seeded `$<envName>`, the
  ## root compiled into this engine, the built root standing in for a stale
  ## sibling -- is the engine's. A local build whose built roots ARE the
  ## workspace's checkouts therefore counts as the project's side, which is
  ## what those checkouts are.
  if root.len == 0:
    return false
  if samePackageRoot(markedPackageRoot(explicitSourceEnv(envName), marker),
      root):
    return false
  for candidate in candidates:
    if samePackageRoot(markedPackageRoot(candidate, marker), root):
      return false
  true

proc engineRootsOf(identity: EngineSourceIdentity;
    envName, marker: string): seq[string] =
  ## The trees this engine has for ``envName``: the value it seeded, the
  ## root its packaging wrapper names under the private spelling
  ## (`engineSourceRootName`), and the roots it was built with.
  var roots: seq[string]
  if envName in seededSourcePackageEnvironmentNames():
    roots.add(getEnv(envName))
  roots.add(getEnv(engineSourceRootName(envName)))
  roots.add(identity.builtRootOf(envName))
  roots.add(builtSourcePackageRoot(envName))
  for root in roots:
    let marked = markedPackageRoot(root, marker)
    if marked.len > 0 and marked notin result:
      result.add(marked)

proc rootIsEngines(identity: EngineSourceIdentity;
    envName, marker, root: string): bool =
  for engineRoot in engineRootsOf(identity, envName, marker):
    if samePackageRoot(engineRoot, root): return true
  false

type EngineRevisionCheck = object
  ## A workspace checkout of a bootstrap package compared with the revision
  ## THIS engine was built with for it (`engineRevisionOf`).
  checkout: string
    ## the checkout the package root lies in; "" when the root is no
    ## workspace git checkout
  head: string
    ## its HEAD; "" when it could not be read
  enginePin: string
    ## the revision this engine's own source tree pins for it; "" when the
    ## engine cannot name its source tree or that tree pins nothing for it
  enginePinRoot: string
    ## that source tree
  atEnginePin: bool
    ## HEAD IS ``enginePin`` and the work tree is exactly that commit's tree
    ## (``notExact`` empty): the checkout holds the tree the engine was built
    ## with
  notExact: string
    ## when HEAD is ``enginePin`` but the work tree is not shown to be that
    ## commit's tree, why, as a clause for the refusal ("it carries
    ## uncommitted changes", ...); "" otherwise

proc engineRevisionOf(identity: EngineSourceIdentity;
    root: string): EngineRevisionCheck =
  ## Whether the package root ``root`` -- a workspace checkout, or a tree in
  ## one -- holds the revision this engine was built with. A revision fact,
  ## not a path fact: the engine's copy of a package and a checkout of the
  ## same commit are the same source.
  ##
  ## The engine's revision is the pin of its own source tree
  ## (`EngineSourceIdentity.roots`), and only of one that is not a checkout:
  ## a store copy or an installed layout IS the tree the engine was built
  ## from, and the package build takes the package roots from the inputs
  ## those pins name (`staleSiblingRoot` relies on the same fact). A
  ## checkout's pins describe a tree being worked on, which says nothing
  ## about what this engine was built with.
  if root.len == 0:
    return
  let checkout = packageCheckoutOf(root)
  if not sdkIsSourceCheckout(checkout):
    return
  result.checkout = checkout
  let name = checkout.extractFilename()
  for sourceRoot in identity.roots:
    if sourceRoot.len == 0 or sdkIsSourceCheckout(sourceRoot):
      continue
    let pin = sdkPinnedSiblingRevision(sourceRoot, name)
    if pin.len > 0:
      result.enginePin = pin
      result.enginePinRoot = sourceRoot
      break
  if result.enginePin.len == 0:
    return
  # Every question is asked with replace refs off: a `refs/replace/` entry
  # would let HEAD name the pin while git reads another commit's tree.
  proc ask(args: openArray[string]): tuple[output: string, code: int] =
    siblingGitQuery(checkout, @["-c", "core.useReplaceRefs=false"] & @args)
  let head = ask(["rev-parse", "--verify", "--end-of-options", "HEAD"])
  if head.code != 0:
    return
  result.head = head.output.strip()
  if cmpIgnoreCase(result.head, result.enginePin) != 0:
    return
  # HEAD is the pin. The checkout is the engine's tree only when what a
  # compile reads from it is exactly that commit's tree, so each way a work
  # tree can hold something else is ruled out. A check that cannot be made
  # refuses, and says so: acceptance is the exception, the refusal the rule.
  template notExact(why: string) = result.notExact = why
  let top = ask(["rev-parse", "--show-toplevel"])
  if top.code != 0:
    notExact("git could not say where its work tree is")
    return
  if not samePackageRoot(top.output.strip(), checkout):
    # A `.git` file or `core.worktree` pointing elsewhere: the files beside
    # the package are not the ones git answers for.
    notExact("its work tree is " & top.output.strip() & ", not the checkout")
    return
  let status = ask(["status", "--porcelain", "--untracked-files=all",
    "--ignore-submodules=none"])
  if status.code != 0:
    notExact("git could not report its status")
    return
  if status.output.strip().len > 0:
    # Untracked files count too: an untracked `.nim` beside the package is
    # compiled, and since workspace roots come early on the search path it
    # could shadow a module of another member or of the engine's io-mon.
    notExact("it carries uncommitted changes or untracked files")
    return
  # Ignored Nim sources and configuration are compiled just the same, and
  # `git status` does not show them.
  let ignored = ask(["ls-files", "--others", "--ignored", "--exclude-standard",
    "--", "*.nim", "*.nims", "nim.cfg", "*.nim.cfg", "*.nimcfg"])
  if ignored.code != 0:
    notExact("git could not list its ignored files")
    return
  if ignored.output.strip().len > 0:
    notExact("it holds ignored Nim sources or configuration (" &
      ignored.output.strip().splitLines()[0] & ")")
    return
  # A file git is told not to look at (assume-unchanged, `h`..`z` in
  # `ls-files -v`; skip-worktree, `S`) can differ from HEAD unseen, and a
  # sparse checkout leaves files of HEAD absent.
  let flagged = ask(["ls-files", "-v"])
  if flagged.code != 0:
    notExact("git could not list its index")
    return
  for line in flagged.output.splitLines():
    if line.len > 0 and (line[0] in {'a'..'z'} or line[0] == 'S'):
      notExact("git is told to ignore changes to " &
        (if line.len > 2: line[2 .. ^1] else: line) &
        " (assume-unchanged or skip-worktree)")
      return
  let sparse = ask(["config", "--bool", "core.sparseCheckout"])
  if sparse.output.strip() == "true":
    notExact("it is a sparse checkout")
    return
  result.atEnginePin = true

proc packageSideText(pkg: ResolvedBootstrapPackage): string =
  if pkg.engineCopy:
    "this engine's own copy"
  elif samePackageRoot(markedPackageRoot(explicitSourceEnv(pkg.envName),
      pkg.marker), pkg.root):
    "the tree $" & pkg.envName & " names"
  else:
    "the workspace checkout"

type EngineCopyVerdict = object
  ## Why a package of `BootstrapPackageLibraries` resolved to this engine's
  ## own copy, for the one-side refusal (`mixedPackageClosureRefusal`).
  reason: string
    ## the clause after the package's side: which workspace checkout was
    ## judged against which repository's pin, and why it was rejected; ""
    ## when nothing more is known
  remedy: string
    ## the way out for THAT checkout; "" for the generic remedy

proc mixedPackageClosureRefusal(dependent, library: ResolvedBootstrapPackage;
    verdict = EngineCopyVerdict();
    projectRevision = EngineRevisionCheck()): string =
  ## The refusal of a compile that would take ``dependent`` and ``library``,
  ## a library it builds on, from different sides
  ## (`bootstrapSiblingPackagePathFlagsFor`). ``verdict`` says why the one
  ## of the two that is this engine's copy is: a refusal that only said
  ## "check its repository out beside the recipe's" sent the reader to a
  ## checkout that was already there, at the recipe's pin, and had been
  ## judged against another repository's pin.
  ##
  ## ``projectRevision`` compares the project's side, when it is a workspace
  ## checkout, with the revision this engine was built with
  ## (`engineRevisionOf`). A checkout AT that revision is never refused (it
  ## is the engine's revision set), so one that reaches here is not, and the
  ## refusal names both revisions: what the engine was built with is a fact
  ## about the engine, and the checkout's distance from it is the mix.
  let engineSide = if dependent.engineCopy: dependent else: library
  let otherSide = if dependent.engineCopy: library else: dependent
  let because =
    if verdict.reason.len > 0: " (" & verdict.reason & ")" else: ""
  let otherRevision =
    if projectRevision.enginePin.len > 0 and projectRevision.head.len > 0:
      (if projectRevision.notExact.len > 0:
         # HEAD is the engine's revision, but the work tree is not shown to
         # be that commit's tree.
         " (its checkout " & projectRevision.checkout & " is at " &
           projectRevision.enginePin & ", the revision " &
           projectRevision.enginePinRoot & " pins for '" &
           projectRevision.checkout.extractFilename() & "' and this engine " &
           "was built with, but its work tree is not that commit's tree: " &
           projectRevision.notExact & ")"
       else:
         " (its checkout " & projectRevision.checkout & " is at " &
           projectRevision.head & ", not the revision " &
           projectRevision.enginePin & " that " &
           projectRevision.enginePinRoot & " pins for '" &
           projectRevision.checkout.extractFilename() &
           "' and this engine was built with)")
    else: ""
  let revisionRemedy =
    if otherRevision.len > 0:
      "; or bring " & projectRevision.checkout & " to the revision this " &
        "engine was built with (`git -C " &
        quoteShell(projectRevision.checkout) & " checkout " &
        quoteShell(projectRevision.enginePin) & "`, with nothing in its " &
        "work tree but that commit), which compiles it with this engine's " &
        "own copy of " &
        engineSide.envName
    else: ""
  let baseRemedy =
    if verdict.remedy.len > 0:
      verdict.remedy &
        (if samePackageRoot(markedPackageRoot(
              explicitSourceEnv(otherSide.envName), otherSide.marker),
              otherSide.root):
           "; or leave " & otherSide.envName & " unset to compile " &
             "against this engine's own copies of both"
         else: "")
    elif library.engineCopy:
      "Take " & library.envName & " from the same side: check its " &
      "repository out beside the recipe's (as the project's own build " &
      "finds it), or set " & library.envName & " to the tree of the " &
      "revision the project pins (a development shell that exports " &
      dependent.envName & " exports it too); or leave " &
      dependent.envName & " unset to compile against this engine's own " &
      "copies of both"
    else:
      "Take " & dependent.envName & " from the same side: check its " &
      "repository out beside the recipe's, or set " & dependent.envName &
      " to the tree of the revision " & library.envName & " goes with; " &
      "or leave " & library.envName & " unset to compile against this " &
      "engine's own copies of both"
  let remedy = baseRemedy & revisionRemedy
  "refusing to compile one package against a library from another " &
    "revision set: " & dependent.envName & " (" & dependent.marker &
    ") resolves to " & dependent.root & ", " & packageSideText(dependent) &
    (if engineSide.envName == dependent.envName: because
     else: otherRevision) &
    ", but " & library.envName & " (" & library.marker & "), a library " &
    "it builds on, resolves to " & library.root & ", " &
    packageSideText(library) &
    (if engineSide.envName == library.envName: because
     else: otherRevision) &
    ". The two were never built together, so " &
    "the compile would fail (or pass) on a mismatch that is not the " &
    "recipe's. " & remedy

proc bootstrapSiblingPackagePathFlagsFor*(reprobuildRoot: string;
    consumerParent: string; identity: EngineSourceIdentity;
    configurationRoots: openArray[string] = [];
    recipeRoot = ""; buildRoot = currentBuildProjectRoot):
    SiblingPackagePaths =
  ## `bootstrapSiblingPackagePathFlags`, judged against ``identity`` (which
  ## tree this engine was built from, `runningEngineSourceIdentity`) and
  ## returning its notices instead of printing them -- the seam a test uses
  ## to state which tree is the engine's own and to read the notice.
  ##
  ## ``configurationRoots``: further workspace roots, where the compile's
  ## RECIPE configuration reaches siblings (`../io-mon/src` from the
  ## directory of a `config.nims`; `recipeConfigurationWorkspaceRoots`).
  ## They change no resolution, except that a package with libraries in
  ## `BootstrapPackageLibraries` (io-mon) is also looked for there, after its
  ## own candidates and before this engine's copy; and a
  ## sibling checkout found in one, for a package resolved elsewhere, is
  ## displaced (`SiblingPackagePaths.displaced`) like any other: the
  ## provider compile's own resolver, running from a store copy of the
  ## sources in a scratch directory, never sees the workspace the recipe's
  ## `config.nims` names.
  ##
  ## ``recipeRoot``: the repository of the recipe being compiled
  ## (`recipeRepositoryRoot`), "" when unknown. A workspace sibling is
  ## judged against that repository's pin when it pins one
  ## (`siblingPinAuthority`), not against ``reprobuildRoot``'s.
  ##
  ## ``buildRoot``: the project the build is for, when the recipe is one of
  ## its cross-repo producers (`withBuildProjectRoot`). A sibling the
  ## recipe's repository does not pin is judged against its pin next.
  ## MR14 — produce the ``--path:`` flags for the source-only sibling
  ## dependencies that ``reprobuild/config.nims`` lines 126-192 register
  ## via ``addPackagePath``. The list MUST stay in sync with config.nims
  ## so the recipe-compile reaches the same path set as reprobuild itself.
  ##
  ## Raises `SiblingSourceUnavailableError`, naming EVERY package concerned
  ## in one message, when a package's only acceptable root is missing: a
  ## workspace sibling stale against the pin of ``reprobuildRoot``, unless
  ## that tree is this engine's own and the root it was built with stands in
  ## (`staleSiblingRoot`, via `resolveSiblingFirstPackagePath` and
  ## `pinCheckedSiblingRoot`; Unified-Locking-And-Hooks.md §13.5).
  ## It raises the same error, before anything compiles, when a package and
  ## a library it builds on (`BootstrapPackageLibraries`) would come from
  ## different sides -- one the project's (a tree the caller names, a
  ## workspace checkout), the other this engine's own copy -- and no
  ## acceptable project checkout can replace the engine's copy: of the
  ## library, when the package is the project's, or of the package itself,
  ## when the package is the engine's copy and the library the project's
  ## (Cross-Repo-Source-Consumption.md §9.2b).
  ##
  ## The candidate lists below are written relative to
  ## ``reprobuildRoot`` (the absolute path to reprobuild's repo root)
  ## rather than to ``getCurrentDir()`` because the recipe-compile runs
  ## from the consumer's workdir, where ``".." / "nimcrypto"`` would
  ## point at a sibling of the *consumer* repo and not at a sibling of
  ## reprobuild. We resolve every candidate against ``reprobuildRoot``
  ## so the same workspace layout that satisfies ``nim c`` for
  ## reprobuild itself also satisfies the recipe-compile.
  if reprobuildRoot.len == 0:
    return
  var notices: seq[string]
  var displaced: seq[string]
  let reprobuildParent = reprobuildRoot.parentDir
  # The workspace the CLI was invoked in. ``workDir`` is NOT a reliable
  # consumer anchor here: the cross-repo producer path extracts with
  # ``reprobuildLibraryWorkDir()``, which resolves through
  # ``currentSourcePath()`` and so points at reprobuild's OWN root -- in a
  # dev shell that is the flake-pinned /nix/store snapshot, whose parent is
  # /nix/store. The process's working directory is the consumer repo for
  # every ``repro build`` invocation, so it anchors the sibling lookup even
  # when the caller had no consumer path to pass.
  let cwdParent = getCurrentDir().parentDir
  proc anchored(candidates: openArray[string]): seq[string] =
    for c in candidates:
      if isAbsolute(c):
        result.add(c)
      elif c.startsWith(".." & DirSep) or c.startsWith("../") or c == ".." or
           c.startsWith(".." & "\\"):
        # Strip a single leading "../" and anchor at reprobuild's parent.
        var rest = c
        if rest == "..":
          rest = ""
        elif rest.startsWith("../"):
          rest = rest[3 .. ^1]
        elif rest.startsWith(".." & DirSep):
          rest = rest[3 .. ^1]
        elif rest.startsWith("..\\"):
          rest = rest[3 .. ^1]
        result.add(if rest.len > 0: reprobuildParent / rest else: reprobuildParent)
        # ...and again anchored at the CONSUMER's workspace, when that is a
        # different tree. In a dev shell reprobuild's libs are a flake-pinned
        # /nix/store snapshot, so ``reprobuildParent`` is /nix/store and a
        # sibling candidate can never resolve there. config.nims papers over
        # this with per-package env vars ($REPRO_TEST_ADAPTERS_SRC, ...)
        # "seeded by the flake input", but a consumer's dev shell does not
        # seed them -- which is why every codetracer graph evaluation failed
        # with ``cannot open file: repro_test_adapters/test_runner`` while the
        # package sat checked out in the workspace all along.
        for extraAnchor in [consumerParent, cwdParent]:
          if extraAnchor.len > 0 and extraAnchor != reprobuildParent:
            result.add(
              if rest.len > 0: extraAnchor / rest else: extraAnchor)
      else:
        result.add(reprobuildRoot / c)

  type SiblingSpec = tuple
    envName: string
    candidates: seq[string]
    marker: string
  let specs: seq[SiblingSpec] = @[
    ("REPRO_TEST_ADAPTERS_SRC", anchored([
      ".." / "reprobuild-test-adapters" / "src",
    ]), "repro_test_adapters" / "test_runner.nim"),
    ("FASTSTREAMS_SRC", anchored([
      "libs" / "nim-faststreams" / "src",
      ".." / "codetracer" / "libs" / "nim-faststreams",
      ".." / "nim-faststreams",
    ]), "faststreams" / "inputs.nim"),
    ("NIM_STEW_SRC", anchored([
      "libs" / "nim-stew" / "src",
      ".." / "codetracer" / "libs" / "nim-stew",
      ".." / "nim-stew",
    ]), "stew" / "objects.nim"),
    ("NIM_SERIALIZATION_SRC", anchored([
      "libs" / "nim-serialization" / "src",
      ".." / "codetracer" / "libs" / "nim-serialization",
      ".." / "nim-serialization",
    ]), "serialization" / "case_objects.nim"),
    ("NIM_JSON_SERIALIZATION_SRC", anchored([
      "libs" / "nim-json-serialization" / "src",
      ".." / "codetracer" / "libs" / "nim-json-serialization",
      ".." / "nim-json-serialization",
    ]), "json_serialization.nim"),
    ("NIM_TOML_SERIALIZATION_SRC", anchored([
      "libs" / "nim-toml-serialization" / "src",
      ".." / "codetracer" / "libs" / "nim-toml-serialization",
      ".." / "nim-toml-serialization",
    ]), "toml_serialization.nim"),
    ("SSZ_SERIALIZATION_SRC", anchored([
      "libs" / "nim-ssz-serialization" / "src",
      ".." / "nim-ssz-serialization",
    ]), "ssz_serialization.nim"),
    ("NIMCRYPTO_SRC", anchored([
      # Vendored source-only slice under reprobuild's own libs/, listed
      # first so the recipe-compile is self-contained and does not depend
      # on a consumer's sibling nimcrypto checkout. Mirrors config.nims.
      # Marker is nimcrypto/hash.nim.
      "libs" / "nimcrypto",
      ".." / "codetracer" / "libs" / "nimcrypto",
      ".." / "nimcrypto",
    ]), "nimcrypto" / "hash.nim"),
    ("IO_MON_SRC", anchored([
      ".." / "io-mon" / "src",
    ]), "io_mon.nim"),
    ("BEARSSL_SRC", anchored([
      ".." / "nim-bearssl",
      "libs" / "nim-bearssl",
    ]), "bearssl.nim"),
    ("RESULTS_SRC", anchored([
      "libs" / "results" / "src",
    ]), "results.nim"),
    ("STINT_SRC", anchored([
      "libs" / "stint" / "src",
    ]), "stint.nim"),
    # Incremental-Test-Runner M7: the monitor shim moved to the io-mon
    # sibling; ``nim-stackable-hooks`` is resolved only from the sibling
    # checkout now (the deleted ``repro_monitor_shim/vendor`` fallback is gone).
    ("STACKABLE_HOOKS_SRC", anchored([
      ".." / "nim-stackable-hooks" / "src",
    ]), "stackable_hooks.nim"),
    ("GOSTI_SRC", anchored([
      ".." / "gosti" / "src",
    ]), "gosti.nim"),
    # io-mon's writer now imports ``shm_gset/transport`` from the
    # ``nim-shm-gset`` sibling (the grow-only shared-memory set, io-mon's Linux
    # dependency-capture channel). Any producer whose ``repro.nim`` transitively
    # pulls ``io_mon`` fails to interface-extract with ``cannot open file:
    # shm_gset/transport`` unless nim-shm-gset is on the extractor's ``--path``.
    # Mirror config.nims (SHM_GSET_SRC), so the extractor's path set matches
    # the build's: prefer ``$SHM_GSET_SRC``, then the sibling checkout.
    ("SHM_GSET_SRC", anchored([
      ".." / "nim-shm-gset" / "src",
    ]), "shm_gset.nim"),
    # ``repro_project_dsl`` builds every ``cli:`` block on the clispec library
    # (nim-cli-spec), so every producer's ``repro.nim`` imports it. Mirror
    # config.nims (CLI_SPEC_SRC), exactly as SHM_GSET_SRC above.
    ("CLI_SPEC_SRC", anchored([
      ".." / "nim-cli-spec" / "src",
    ]), "clispec.nim"),
    ("REPRO_TEST_ADAPTERS_SRC", anchored([
      ".." / "reprobuild-test-adapters" / "src",
    ]), "repro_test_adapters" / "test_runner.nim"),
  ]
  # The workspace roots a sibling checkout sits in: the same anchors the
  # candidate lists were resolved at (``anchored``).
  let workspaceRoots = [reprobuildParent, consumerParent, cwdParent]
  var displacedRoots: seq[(string, string)]
  # A copy the closure below can capture (an `openArray` cannot be).
  let configRoots = @configurationRoots
  proc noteDisplaced(envName: string; candidates: openArray[string];
      marker, resolved: string) =
    # A workspace sibling checkout holding the package, when the root
    # resolved for it lies elsewhere.
    if resolved.len == 0:
      return
    var everyCandidate = @candidates
    # The same candidates, anchored at each configuration root: a candidate
    # spelled `../<name>` was anchored at `reprobuildParent` first.
    for candidate in candidates:
      if candidate.startsWith(reprobuildParent & DirSep):
        let rest = candidate[reprobuildParent.len + 1 .. ^1]
        for root in configRoots:
          if root.len > 0: everyCandidate.add(root / rest)
    for candidate in everyCandidate:
      let root = markedPackageRoot(candidate, marker)
      if root.len == 0: continue
      let checkout = packageCheckoutOf(root)
      if isWorkspaceSiblingCheckout(checkout, reprobuildRoot,
            @workspaceRoots & configRoots) and
          not pathIsWithin(resolved, checkout) and
          checkout notin displaced:
        displaced.add(checkout)
        var named = false
        for entry in displacedRoots:
          if entry[0] == envName: named = true
        if not named:
          displacedRoots.add((envName, resolved))
  # Every refusal is collected and raised once, at the end: a workspace whose
  # siblings went stale together (a long-lived checkout, a pin bump) learns
  # all of them from one run, not one per run.
  var refusals: seq[string]
  proc refuse(message: string) =
    if message.len > 0 and message notin refusals:
      refusals.add(message)
  var resolvedPackages: seq[ResolvedBootstrapPackage]
  for spec in specs:
    # The packages `config.nims` resolves sibling-first take ITS policy
    # (`resolveSiblingFirstPackagePath`), judged against the pins of the
    # reprobuild tree the recipe compiles against; the rest keep the plain
    # replay of `addPackagePath`, and the root that replay chose is judged
    # against the same pins (`pinCheckedSiblingRoot`). A recipe in the
    # package's own repository takes that tree, unjudged, before either
    # (`recipeOwnPackageRoot`).
    let ownRoot = recipeOwnPackageRoot(reprobuildRoot, recipeRoot,
      spec.marker)
    let candidates =
      if ownRoot.len > 0: @[recipeRoot] & spec.candidates
      else: spec.candidates
    var resolved = ""
    var lookIn = @(spec.candidates)
    if ownRoot.len > 0:
      resolved = ownRoot
    elif spec.envName in SiblingFirstPackageEnvNames:
      try:
        resolved = resolveSiblingFirstPackagePath(reprobuildRoot,
          spec.envName, spec.candidates, spec.marker,
          builtSourcePackageRoot(spec.envName), identity, notices,
          recipeRoot, buildRoot)
      except SiblingSourceUnavailableError as err:
        refuse(err.msg)
        continue
    else:
      # A package whose libraries are resolved where the RECIPE's
      # configuration finds them (`BootstrapPackageLibraries`) is looked for
      # there too, after its own candidates and before this engine's seeded
      # copy. Its candidates are anchored beside the SDK, so with an SDK that
      # is a store copy they never name the workspace, and io-mon fell to the
      # engine's copy without its checkout ever being judged -- while its
      # libraries, found through the configuration, were the workspace's.
      # Measured 2026-12-11 under strace (a packaged engine built from
      # c3b77725): `repro lock refresh` of a reprobuild checkout compiled
      # nim-stackable-hooks' own recipe from the action cache and refused the
      # set as mixed, although io-mon's checkout passed the pin judgement.
      # The checkout found this way is judged against the pins as any
      # sibling is (`pinCheckedSiblingRoot`), and so is a `$IO_MON_SRC` that
      # names it.
      var judgeIn = @workspaceRoots
      if bootstrapPackageHasLibraries(spec.envName):
        for candidate in spec.candidates:
          if not candidate.startsWith(reprobuildParent & DirSep): continue
          let rest = candidate[reprobuildParent.len + 1 .. ^1]
          for root in configRoots:
            if root.len > 0 and (root / rest) notin lookIn:
              lookIn.add(root / rest)
        judgeIn.add(configRoots)
      try:
        resolved = pinCheckedSiblingRoot(identity, reprobuildRoot,
          spec.envName, spec.marker,
          resolveBootstrapPackagePath(spec.envName, lookIn,
            spec.marker, builtSourcePackageRoot(spec.envName)),
          judgeIn, notices, recipeRoot, buildRoot)
      except SiblingSourceUnavailableError as err:
        refuse(err.msg)
        continue
    noteDisplaced(spec.envName, spec.candidates, spec.marker, resolved)
    if resolved.len > 0:
      result.flags.add("--path:" & resolved)
      var known = false
      for pkg in resolvedPackages:
        if pkg.envName == spec.envName: known = true
      if not known:
        resolvedPackages.add(ResolvedBootstrapPackage(envName: spec.envName,
          marker: spec.marker, root: resolved,
          candidates: candidates & lookIn[spec.candidates.len .. ^1],
          engineCopy: resolvedFromEngineCopy(spec.envName, spec.marker,
            resolved, candidates & lookIn[spec.candidates.len .. ^1]),
          sameAsEngine: rootIsEngines(identity, spec.envName, spec.marker,
            resolved)))
  # The CodeTracer seams are NOT judged against a pin: `config.nims` ranks
  # the live `../codetracer` checkout above the pinned `codetracer-src` on
  # purpose (see ``resolveCtIncrementalAdapterPath``), and a workspace's
  # codetracer is on its own branch far more often than on reprobuild's pin.
  for adapterPath in [resolveCtTestRunnerAdapterPath(reprobuildRoot),
                      resolveCtIncrementalAdapterPath(reprobuildRoot)]:
    if adapterPath.len > 0:
      result.flags.add("--path:" & adapterPath)

  var runquotaRoot = ""
  let ownRunquota = recipeOwnPackageRoot(reprobuildRoot, recipeRoot,
    "libs" / "runquota_core" / "src" / "runquota_core.nim")
  try:
    runquotaRoot = pinCheckedSiblingRoot(identity, reprobuildRoot,
      "RUNQUOTA_SRC", "libs" / "runquota_core" / "src" / "runquota_core.nim",
      resolveRunquotaRoot(reprobuildRoot, consumerParent, ownRunquota),
      [reprobuildParent, consumerParent], notices, recipeRoot, buildRoot)
  except SiblingSourceUnavailableError as err:
    refuse(err.msg)
  # runquota's sibling, wherever a workspace root holds one: the recipe's
  # configuration reaches it as `../runquota` from the recipe's checkout,
  # which ``resolveRunquotaRoot`` does not look at once the SDK is a store
  # copy.
  block:
    var runquotaCandidates: seq[string]
    for root in workspaceRoots:
      if root.len > 0: runquotaCandidates.add(root / "runquota")
    noteDisplaced("RUNQUOTA_SRC", runquotaCandidates,
      "libs" / "runquota_core" / "src" / "runquota_core.nim", runquotaRoot)
  # One side per package and the libraries it builds on
  # (`BootstrapPackageLibraries`; Cross-Repo-Source-Consumption.md §9.2b).
  # Each package above was resolved on its own, so a development shell that
  # names its project's io-mon (`$IO_MON_SRC`) but not nim-shm-gset got the
  # project's io-mon with this engine's seeded nim-shm-gset: two revisions
  # never built together. Measured 2026-12-03 with repro 0.2.38 on
  # codetracer's provider compile: io-mon called `readPolicyWord` on a
  # producer, which only the newer nim-shm-gset defines, and the compile
  # failed with a type mismatch inside io-mon. When the package is the project's and a library
  # is the engine's copy, the project's develop-mode checkout of that library
  # -- a sibling where the RECIPE's configuration looks, which the resolver
  # above does not anchor at when the SDK is a store copy -- replaces it.
  # When the package is the engine's copy and a library is the project's,
  # the project's checkout of the PACKAGE, found and judged the same way,
  # replaces the engine's copy first (the pre-pass before the pairs). Any
  # other mix is refused before compiling, naming both.
  proc packageIndex(envName: string): int =
    for i, pkg in resolvedPackages:
      if pkg.envName == envName: return i
    -1
  proc engineCopyVerdict(pkg: ResolvedBootstrapPackage): EngineCopyVerdict =
    # Why ``pkg`` is this engine's copy: its workspace checkout (where the
    # resolver or the recipe's configuration finds it), judged against the
    # pin `siblingPinAuthority` names, as the resolver judged it.
    if not pkg.engineCopy:
      return
    var everyCandidate = pkg.candidates
    for candidate in pkg.candidates:
      if candidate.startsWith(reprobuildParent & DirSep):
        let rest = candidate[reprobuildParent.len + 1 .. ^1]
        for root in configRoots:
          if root.len > 0: everyCandidate.add(root / rest)
    var checkout = ""
    for candidate in everyCandidate:
      let marked = markedPackageRoot(candidate, pkg.marker)
      if marked.len > 0 and isWorkspaceSiblingCheckout(
          packageCheckoutOf(marked), reprobuildRoot,
          @workspaceRoots & configRoots):
        checkout = packageCheckoutOf(marked)
        break
    if checkout.len == 0:
      result.reason = "no workspace checkout of it was found beside the " &
        "recipe or the SDK"
      return
    let name = checkout.extractFilename()
    let authority = siblingPinAuthority(reprobuildRoot, recipeRoot,
      pkg.envName, name, buildRoot)
    if authority.pin.len == 0:
      result.reason = "its workspace checkout " & checkout & " was not " &
        "taken, and no repository pins '" & name & "'"
      return
    let choice = chooseSiblingSource(
      parseSiblingPolicy(getEnv(SiblingPolicyEnvVar)),
      observeSiblingCheckout(checkout, authority.pin, siblingPresent = true,
        envPinPresent = false))
    let verdict =
      if choice.kind == sskStaleSibling: "rejected: " & choice.why
      else: "not taken"
    result.reason = "its workspace checkout " & checkout & " was judged " &
      "against the revision " & authority.pin & " that " & authority.root &
      " pins for '" & name & "', and " & verdict
    result.remedy = "Bring " & checkout & " to that pin (`git -C " &
      quoteShell(checkout) & " checkout " & quoteShell(authority.pin) &
      "`), or set " &
      pkg.envName & " to a tree of that revision"
  proc workspaceCheckoutOf(pkg: ResolvedBootstrapPackage): string =
    # The workspace checkout of ``pkg`` the resolver or the recipe's
    # configuration would find, "" when there is none anywhere.
    for candidate in pkg.candidates:
      let marked = markedPackageRoot(candidate, pkg.marker)
      if marked.len > 0 and isWorkspaceSiblingCheckout(
          packageCheckoutOf(marked), reprobuildRoot,
          @workspaceRoots & configRoots):
        return packageCheckoutOf(marked)
      if candidate.startsWith(reprobuildParent & DirSep):
        let rest = candidate[reprobuildParent.len + 1 .. ^1]
        for root in configRoots:
          if root.len == 0: continue
          let anchored = markedPackageRoot(root / rest, pkg.marker)
          if anchored.len > 0 and isWorkspaceSiblingCheckout(
              packageCheckoutOf(anchored), reprobuildRoot,
              @workspaceRoots & configRoots):
            return packageCheckoutOf(anchored)
    ""
  proc acceptableConfigCheckout(pkg: ResolvedBootstrapPackage): string =
    # The project's checkout of ``pkg`` where the recipe's configuration
    # finds it (the candidates re-anchored at each configuration root, as
    # ``noteDisplaced`` re-anchors them), when it passes the judgement every
    # sibling the resolver takes passes (`pinCheckedSiblingRoot`); "" when
    # there is none or it fails. A sibling stale against the pin is often
    # exactly why the resolver took the engine's copy (`staleSiblingRoot`),
    # and taking it here would undo that verdict and compile one member of
    # the set at a revision older than the one the others were pinned with
    # -- the mix the one-side rule exists to prevent. Such a set is refused
    # instead. Shared by both directions of the one-side rule below: the
    # project's package taking a library's checkout, and a library on the
    # project's side taking the package's.
    for candidate in pkg.candidates:
      if not candidate.startsWith(reprobuildParent & DirSep): continue
      let rest = candidate[reprobuildParent.len + 1 .. ^1]
      for root in configRoots:
        if root.len == 0: continue
        let marked = markedPackageRoot(root / rest, pkg.marker)
        if marked.len == 0 or not isWorkspaceSiblingCheckout(
            packageCheckoutOf(marked), reprobuildRoot,
            @workspaceRoots & configRoots):
          continue
        var judged = ""
        var ignoredNotices: seq[string]
        try:
          judged = pinCheckedSiblingRoot(identity, reprobuildRoot,
            pkg.envName, pkg.marker, marked, @workspaceRoots & configRoots,
            ignoredNotices, recipeRoot, buildRoot)
        except SiblingSourceUnavailableError:
          judged = ""
        # The first checkout found is the one the configuration takes:
        # judged and rejected, it is not replaced by a later one.
        return (if samePackageRoot(judged, marked): marked else: "")
    ""
  proc takeWorkspaceCheckout(flags: var seq[string];
      pkg: var ResolvedBootstrapPackage; checkoutRoot: string) =
    # ``pkg`` compiles from the workspace checkout ``checkoutRoot`` instead
    # of this engine's copy: its `--path:` names the checkout, and the
    # checkout is no longer displaced (nor its variable told the engine's
    # root, `providerCompileSourceSelection`).
    let flagAt = flags.find("--path:" & pkg.root)
    if flagAt >= 0:
      flags[flagAt] = "--path:" & checkoutRoot
    let checkout = packageCheckoutOf(checkoutRoot)
    var keptDisplaced: seq[string]
    for entry in displaced:
      if not samePackageRoot(entry, checkout): keptDisplaced.add(entry)
    displaced = keptDisplaced
    var keptRoots: seq[(string, string)]
    for entry in displacedRoots:
      if entry[0] != pkg.envName: keptRoots.add(entry)
    displacedRoots = keptRoots
    pkg.root = checkoutRoot
    pkg.engineCopy = false
    pkg.sameAsEngine = rootIsEngines(identity, pkg.envName, pkg.marker,
      checkoutRoot)
  # A package with NO workspace checkout anywhere (absent, not rejected) can
  # only come from this engine. When the dependent or one of its libraries is
  # absent and another member is a workspace checkout the resolver found on its
  # own -- not a tree the caller named in `$<envName>` -- the consistent set is
  # this engine's: take the dependent and all its libraries from the engine's
  # copies, which were built together, and say so. Refusing instead (as
  # before) failed every pre-push of a workspace that checks io-mon out but
  # not nim-cli-spec, and of one that checks out nim-stackable-hooks and
  # nim-cli-spec but not io-mon (every new agent-harbor workspace), with a
  # remedy that named no path. A member the caller named keeps the refusal
  # below: that choice is the caller's to change.
  for (dependentName, libraryNames) in BootstrapPackageLibraries:
    let d = packageIndex(dependentName)
    if d < 0: continue
    let dependent = resolvedPackages[d]
    var absent: seq[string]
    var fromWorkspace: seq[string]
    var members = @[d]
    for libraryName in libraryNames:
      let l = packageIndex(libraryName)
      if l >= 0: members.add(l)
    for m in members:
      let pkg = resolvedPackages[m]
      if pkg.engineCopy and workspaceCheckoutOf(pkg).len == 0:
        absent.add(pkg.envName)
      elif not pkg.engineCopy and not pkg.sameAsEngine:
        fromWorkspace.add(pkg.root)
    if absent.len == 0 or fromWorkspace.len == 0: continue
    # Every member needs an engine copy, or the switch would only move the mix.
    var engineRoots: seq[string]
    var complete = true
    for m in members:
      let pkg = resolvedPackages[m]
      if samePackageRoot(markedPackageRoot(explicitSourceEnv(pkg.envName),
          pkg.marker), pkg.root):
        complete = false
        break
      let roots = engineRootsOf(identity, pkg.envName, pkg.marker)
      if roots.len == 0:
        complete = false
        break
      engineRoots.add(roots[0])
    if not complete: continue
    for i, m in members:
      var pkg = resolvedPackages[m]
      if samePackageRoot(pkg.root, engineRoots[i]):
        continue
      let flagAt = result.flags.find("--path:" & pkg.root)
      if flagAt >= 0:
        result.flags[flagAt] = "--path:" & engineRoots[i]
      pkg.root = engineRoots[i]
      pkg.engineCopy = true
      pkg.sameAsEngine = true
      resolvedPackages[m] = pkg
      # The workspace checkout it was taken from is displaced now, as any
      # sibling the resolver passed over is, so the provider compile excludes
      # it and hands the child this root (`providerCompileSourceSelection`).
      # A package found at a configuration root (io-mon) was not displaced
      # when it was taken there.
      noteDisplaced(pkg.envName, pkg.candidates, pkg.marker, pkg.root)
    notices.add("repro: notice: " & dependent.envName & ": compiling " &
      "against this engine's own copies of " & dependent.envName &
      " and the libraries it builds on, not the workspace " &
      (if fromWorkspace.len == 1: "checkout " else: "checkouts ") &
      fromWorkspace.join(", ") & ", because " & absent.join(", ") & " " &
      (if absent.len == 1: "has" else: "have") & " no workspace checkout " &
      "(looked for: " & resolvedPackages[packageIndex(absent[0])].candidates.join(", ") &
      "), and a package and the libraries it builds on come from one side")
  # The engine's package with a project library
  # (Cross-Repo-Source-Consumption.md §9.2b): the package resolved to this
  # engine's copy only because the resolver never looked where the recipe's
  # configuration finds its checkout, while a library it builds on is the
  # project's. Measured 2026-12-13 with the pinned engine 0.2.38 (reprobuild
  # 988974bf) on the nim-stackable-hooks producer recipe, which `repro lock
  # refresh` in reprobuild compiles: nim-stackable-hooks resolved to the
  # recipe's own tree, io-mon -- with no candidate anchored at the workspace,
  # the SDK being the engine's store copy and the compile running from a
  # scratch directory -- to the engine's seeded copy, although `<ws>/io-mon`
  # sat clean at the pin. The set was refused, and its remedy ("bring io-mon
  # to that pin") changed nothing. So the project's checkout of the PACKAGE,
  # judged against the pins as any sibling the resolver takes is
  # (`acceptableConfigCheckout`), replaces the engine's copy, and the pairs
  # below then treat its remaining engine-copy libraries as for any project
  # package: each replaced by its own acceptable checkout, or refused. A
  # package with no such checkout, or one stale against the pin (often why
  # the engine's copy was taken, `staleSiblingRoot`), keeps the refusal; a
  # tree the caller named in `$<envName>` is never the engine's copy and so
  # is never switched. This runs BEFORE the pairs: switching inside them
  # would leave a library already compared with the engine's package on the
  # engine's side.
  for (dependentName, libraryNames) in BootstrapPackageLibraries:
    let d = packageIndex(dependentName)
    if d < 0: continue
    var dependent = resolvedPackages[d]
    if not dependent.engineCopy: continue
    var projectLibrary = ""
    for libraryName in libraryNames:
      let l = packageIndex(libraryName)
      if l < 0: continue
      let library = resolvedPackages[l]
      if not library.engineCopy and not library.sameAsEngine:
        projectLibrary = library.envName & " (" & library.root & ")"
        break
    if projectLibrary.len == 0: continue
    let checkoutRoot = acceptableConfigCheckout(dependent)
    if checkoutRoot.len == 0 or samePackageRoot(checkoutRoot, dependent.root):
      continue
    let engineRoot = dependent.root
    takeWorkspaceCheckout(result.flags, dependent, checkoutRoot)
    resolvedPackages[d] = dependent
    notices.add("repro: notice: " & dependent.envName & ": compiling " &
      "against the workspace checkout " & checkoutRoot & ", not this " &
      "engine's own copy " & engineRoot & ", because " & projectLibrary &
      ", a library it builds on, is not this engine's copy, and a package " &
      "and the libraries it builds on come from one side")
  for (dependentName, libraryNames) in BootstrapPackageLibraries:
    let d = packageIndex(dependentName)
    if d < 0: continue
    for libraryName in libraryNames:
      let l = packageIndex(libraryName)
      if l < 0: continue
      let dependent = resolvedPackages[d]
      var library = resolvedPackages[l]
      if dependent.engineCopy == library.engineCopy: continue
      # The engine's copy beside a tree that is the engine's own anyway --
      # a shell naming exactly the trees the engine was built with -- is one
      # revision set.
      if (dependent.engineCopy and library.sameAsEngine) or
          (library.engineCopy and dependent.sameAsEngine):
        continue
      if not dependent.engineCopy:
        # The project's checkout of the library, judged against the pins
        # (`acceptableConfigCheckout`), replaces the engine's copy.
        let checkoutRoot = acceptableConfigCheckout(library)
        if checkoutRoot.len > 0:
          let engineRoot = library.root
          takeWorkspaceCheckout(result.flags, library, checkoutRoot)
          notices.add("repro: notice: " & library.envName & ": compiling " &
            "against the workspace checkout " & checkoutRoot & ", not this " &
            "engine's own copy " & engineRoot & ", because " &
            dependent.envName & " (" & dependent.root & ") is not this " &
            "engine's copy either, and a package and the libraries it " &
            "builds on come from one side")
          resolvedPackages[l] = library
          continue
      # The engine's copy beside a workspace checkout of exactly the
      # revision this engine was built with for it (`engineRevisionOf`) is
      # one revision set too: a revision fact, not a path fact. Measured
      # 2026-12-06 on codetracer's lock refresh with an engine built from
      # reprobuild d525c28bd5: io-mon's checkout was behind the engine's pin,
      # so the engine's copy stood in for it, while nim-stackable-hooks,
      # nim-shm-gset and nim-cli-spec sat at exactly the revisions the
      # engine's own flake.lock pins -- the trees the engine's io-mon was
      # built with -- and the set was refused as mixed. Asked only after the
      # replacement above, so a project package still takes the project's
      # acceptable checkout of a library first; a checkout at another
      # revision, or carrying uncommitted changes, is still refused, naming
      # both revisions.
      let projectSide = if dependent.engineCopy: library else: dependent
      let revision = engineRevisionOf(identity, projectSide.root)
      if revision.atEnginePin:
        notices.add("repro: notice: " & projectSide.envName & ": compiling " &
          "the workspace checkout " & revision.checkout & " beside this " &
          "engine's own copy of " &
          (if dependent.engineCopy: dependent.envName else: library.envName) &
          ": it is at " & revision.enginePin & ", the revision " &
          revision.enginePinRoot & " pins and this engine was built with, " &
          "so the two are one revision set")
        continue
      refuse(mixedPackageClosureRefusal(dependent, library,
        engineCopyVerdict(if dependent.engineCopy: dependent else: library),
        revision))
  for pkg in resolvedPackages:
    result.chosenRoots.add((pkg.envName, pkg.root))
  if runquotaRoot.len > 0:
    result.chosenRoots.add(("RUNQUOTA_SRC", runquotaRoot))
  if refusals.len == 1:
    raise newException(SiblingSourceUnavailableError, refusals[0])
  if refusals.len > 1:
    raise newException(SiblingSourceUnavailableError,
      $refusals.len & " packages have no acceptable source:\n  - " &
      refusals.join("\n  - "))
  if runquotaRoot.len > 0:
    var runquotaPaths: seq[string] = @[]
    walkLibSrcPathsInto(runquotaRoot / "libs", runquotaPaths)
    runquotaPaths.sort(system.cmp[string])
    for path in runquotaPaths:
      result.flags.add("--path:" & path)
  result.notices = notices
  result.displaced = displaced
  result.displacedRoots = displacedRoots

var printedSiblingNotices {.threadvar.}: HashSet[string]
  ## The notices `bootstrapSiblingPackagePathFlags` has printed: one engine
  ## run assembles these flags for several compiles, and says each once.

proc bootstrapSiblingPackagePaths*(reprobuildRoot: string;
    consumerParent = ""; configurationRoots: openArray[string] = [];
    recipeRoot = ""): SiblingPackagePaths =
  ## `bootstrapSiblingPackagePathFlagsFor` for this engine
  ## (`runningEngineSourceIdentity`), with its notices written to stderr,
  ## each once per thread -- the channel this module's other compile
  ## warnings use (`hostCCompilerPath`), and the one `repro exec` passes
  ## through to the operator.
  result = bootstrapSiblingPackagePathFlagsFor(reprobuildRoot,
    consumerParent, runningEngineSourceIdentity(), configurationRoots,
    recipeRoot)
  for notice in result.notices:
    if not printedSiblingNotices.containsOrIncl(notice):
      try:
        stderr.writeLine(notice)
        flushFile(stderr)
      except IOError, OSError:
        discard

proc bootstrapSiblingPackagePathFlags*(reprobuildRoot: string;
    consumerParent = ""; configurationRoots: openArray[string] = [];
    recipeRoot = ""): seq[string] =
  ## `bootstrapSiblingPackagePaths`' flags.
  bootstrapSiblingPackagePaths(reprobuildRoot, consumerParent,
    configurationRoots, recipeRoot).flags


proc declaredPackageDeps*(recipePath: string): seq[string] =
  ## The package dependencies the recipe module ``recipePath`` declares with
  ## a nested ``uses "<name>"`` entry, in declaration order, deduplicated.
  ##
  ## ``recipePath`` is the module being COMPILED -- a consumer's
  ## ``repro.nim``, a catalog recipe, any recipe module -- and never the
  ## engine's work directory. The engine compiles a consumer's recipe with
  ## its work directory at the reprobuild checkout
  ## (``reprobuildLibraryWorkDir()``), so a scan of ``<workDir>/repro.nim``
  ## read reprobuild's own recipe and the consumer's declarations never put
  ## a path on the compile: a consumer's ``import <module>`` of a declared
  ## package's ``src`` failed with ``cannot open file``.
  ##
  ## Read TEXTUALLY, on purpose. The declarations live INSIDE the recipe,
  ## but the ``--path:`` flags they imply are needed to COMPILE that recipe
  ## — so nothing may depend on having evaluated it first. This is the same
  ## bootstrap technique ``discoverNimSources`` already uses to build the
  ## provider-compile source closure without a semantic pass.
  ##
  ## Only the nested ``uses "<x>"`` form is a package dependency. Bare
  ## strings inside a ``uses:`` block (``"nim >=2.0"``, ``"ffmpeg >=7.0"``)
  ## are tool/version requirements and name no Nim package; treating them
  ## as one would try to put ``ffmpeg`` on the Nim path.
  if recipePath.len == 0 or not fileExists(extendedPath(recipePath)):
    return
  var seen = initHashSet[string]()
  for rawLine in lines(extendedPath(recipePath)):
    # Comment-strip inline rather than via ``stripNimLineComment``: that
    # helper is defined further down this module, and these procs must
    # sit above ``recipeLibPathFlags``, which calls them.
    let hashPos = rawLine.find('#')
    let uncommented = if hashPos >= 0: rawLine[0 ..< hashPos] else: rawLine
    let line = uncommented.strip()
    if not line.startsWith("uses"):
      continue
    # ``uses "x"`` / ``uses: "x"`` -- and NOT a bare ``uses:`` block head,
    # whose own body lines are handled by their own iterations.
    var rest = line["uses".len .. ^1].strip()
    if rest.startsWith(":"):
      rest = rest[1 .. ^1].strip()
    if rest.len < 2 or rest[0] != '"':
      continue
    let closing = rest.find('"', 1)
    if closing <= 1:
      continue
    let name = rest[1 ..< closing]
    # A version constraint is a requirement, not a package name.
    if name.contains('>') or name.contains('<') or name.contains('='):
      continue
    if ' ' in name:
      continue
    if not seen.containsOrIncl(name):
      result.add(name)

proc resolvePackageRoot*(consumerDir, name: string): string =
  ## Resolve ONE declared package name, for the recipe in ``consumerDir``, to
  ## its checkout: the workspace sibling ``nearestWorkspaceSibling`` finds
  ## (``../<name>``, else the same name beside a farther ancestor -- the
  ## workspace root for a recipe deep in its repository). Normalized, or ""
  ## when nothing resolves.
  ##
  ## PURE: directory-existence checks and nothing else. No daemon, no lock,
  ## no sub-build. That matters because this is reachable from a recipe's
  ## own macro expansion via ``staticExec`` DURING a build -- anything that
  ## took a build lock here could deadlock against the build that spawned
  ## it, and anything slow would be paid by every recipe compile.
  ##
  ## ``declaredPackageRoots`` and the ``internal resolve-package`` subcommand
  ## both route through it, so the path a macro imports and the path the
  ## engine puts on ``--path:`` cannot drift apart; and the search rule is
  ## the one the workspace-producer import and the command line's
  ## ``<pkg>:<target>`` selector use, so one name names one checkout for all
  ## of them.
  ## The repository's own dependency link comes first
  ## (Cross-Repo-Source-Consumption.md §5.2.1, SC-AREQ2): `.repro/deps/<name>`
  ## of the recipe's directory or the nearest ancestor that has one names the
  ## develop checkout or the store realisation of the revision the
  ## repository's own lock pins. Only a name with no link falls back to the
  ## sibling search, which is what a repository outside any lock or develop
  ## override has.
  let linked = dependencyRootFromLinks(consumerDir, name)
  if linked.len > 0 and dirExists(extendedPath(linked)):
    return os.normalizedPath(linked).replace('\\', '/')
  let found = nearestWorkspaceSibling(consumerDir, name)
  if found.dir.len > 0:
    return os.normalizedPath(found.dir).replace('\\', '/')

proc declaredPackageRoots*(recipePath: string): seq[string] =
  ## Resolve ``declaredPackageDeps(recipePath)`` to their checkouts from the
  ## directory that holds the recipe (``resolvePackageRoot``; absolute,
  ## normalized). A declared
  ## dependency that is not checked out is SKIPPED rather than failing here:
  ## the recipe compile that follows reports the unresolved import with a
  ## real file and line, which is a far better diagnostic than a
  ## path-assembly error naming a directory.
  if recipePath.len == 0:
    return
  let recipeDir = parentDir(absolutePath(recipePath))
  for name in declaredPackageDeps(recipePath):
    let resolved = resolvePackageRoot(recipeDir, name)
    if resolved.len > 0 and resolved notin result:
      result.add(resolved)

proc declaredPackagePathDirs*(recipePath: string): seq[string] =
  ## The search directories the recipe's declared packages contribute to
  ## every compile of that recipe, in declaration order: each package root
  ## and, when it has one, its ``src``.
  ##
  ## The root goes on the path so the dependency's own ``repro.nim`` -- its
  ## DSL export surface, the standard Nim way -- can be imported, and
  ## ``src`` so a recipe can ``import <module>`` a module of the package
  ## directly (Test-Certificates.md §"The policy declaration": a shared
  ## branch policy is imported this way).
  ##
  ## This is what makes a DSL package usable WITHOUT being vendored into
  ## reprobuild's ``libs/``. Before it, the only ways in were to be copied
  ## into reprobuild's tree or symlinked there, which privileges the stdlib
  ## over third-party packages.
  ##
  ## The one routine every recipe compile takes these from: the compile
  ## flags (``recipeLibPathFlags``), the source closure that keys and
  ## stamps those compiles (``recipeSourceClosure``) and the relocation of
  ## recipe-relative compiles (which names these directories relative to
  ## the recipe rather than anchoring them).
  for depRoot in declaredPackageRoots(recipePath):
    result.add(depRoot)
    let depSrc = depRoot / "src"
    if dirExists(extendedPath(depSrc)):
      result.add(os.normalizedPath(depSrc).replace('\\', '/'))

proc reproLibPathFlags(workDir: string;
    configurationRoots: openArray[string] = [];
    recipeRoot = ""): seq[string] =
  ## Build the ``--path:`` flags the engine passes to ``nim c`` when
  ## compiling a project's provider library. Includes:
  ##
  ## 1. ``<workDir>/libs/*/src`` — the consumer repo's own libs.
  ## 2. The reprobuild repo's ``libs/*/src``, located via:
  ##    a. ``$REPROBUILD_LIBS_DIR`` / ``$REPROBUILD_REPO_ROOT`` overrides,
  ##    b. the running ``repro`` binary's location (when it lives inside
  ##       a reprobuild source checkout — the develop-mode default), or
  ##    c. a sibling ``../reprobuild/`` checkout next to the consumer.
  ## 3. (MR14) The source-only sibling dependencies that
  ##    ``reprobuild/config.nims`` registers via ``addPackagePath`` —
  ##    nimcrypto, nim-stew, nim-faststreams, nim-bearssl, etc. The
  ##    recipe-compile (extract_runner) never loads ``config.nims`` so
  ##    those flags have to be reconstructed here, anchored at the
  ##    reprobuild repo root located in step (2).
  ##
  ## Step (2) is the develop-mode sibling-repo detection per
  ## codetracer-specs/Repo-Requirements.md §2.8: the engine ensures
  ## that every recipe that imports ``repro_project_dsl`` / the
  ## reprobuild stdlib packages compiles without the consumer recipe
  ## having to embed the reprobuild repo path. It is also what makes
  ## a one-shot ``repro build`` work in a recorder repo on Windows
  ## without an env.ps1 pre-setup of NIM ``--path``.
  ##
  ## The packages a recipe declares (``uses "<name>"``) are NOT here: they
  ## belong to the recipe being compiled, not to ``workDir``, and
  ## ``recipeLibPathFlags`` appends them. A recipe compile takes its flags
  ## from that routine, never from this one alone.
  var paths: seq[string] = @[]
  walkLibSrcPathsInto(workDir / "libs", paths)

  # When the consumer's own ``libs/`` IS a reprobuild source tree — the
  # in-tree case where the provider compiles reprobuild's own ``repo.nim``
  # — those working-tree libs are the authoritative copy. Adding a SECOND
  # reprobuild lib root located via ``$REPROBUILD_REPO_ROOT`` /
  # ``$REPROBUILD_LIBS_DIR`` (or the binary location / a sibling checkout)
  # would put a duplicate of every ``repro_*`` module on ``--path``. Nim's
  # module resolution does NOT reliably prefer the first ``--path`` entry
  # when the same logical module exists under two roots, so the external
  # root can SHADOW the working tree — and in a dev shell that external
  # root is a flake-pinned snapshot that can lag the working tree (e.g.
  # pinned to a different branch), silently compiling the recipe against
  # stale stdlib sources. So only consult the external reprobuild root
  # when the consumer does not already provide the reprobuild libs itself.
  var reprobuildLibsRoot = ""
  if workDirIsReprobuildTree(workDir):
    # In-tree: anchor the MR14 sibling source-only flags at the working
    # tree; the working-tree libs are already on ``paths`` above.
    reprobuildLibsRoot = workDir / "libs"
  else:
    # Out-of-tree: the SAME external root ``reproLibSources`` folds into the
    # provider-nimcache key, so ``--path:`` and the freshness key never
    # diverge (that divergence is the harness↔binary fingerprint skew).
    reprobuildLibsRoot = reprobuildExternalLibsRoot(workDir)
    if reprobuildLibsRoot.len > 0:
      walkLibSrcPathsInto(reprobuildLibsRoot, paths)

  # Deduplicate (a consumer repo that happens to symlink reprobuild
  # libs into its own libs/ would otherwise list each path twice).
  var seen = initHashSet[string]()
  for p in paths:
    if not seen.containsOrIncl(p):
      result.add("--path:" & p)
  result.sort(system.cmp[string])

  # MR14 — append the sibling source-only ``--path:`` flags after the
  # reprobuild-libs flags so the standard libs win on ambiguity but
  # imports like ``nimcrypto/sha2`` (added during the Phase-2 migration
  # to ``repro_project_dsl``) still resolve. ``reprobuildLibsRoot`` is
  # ``<reprobuild-root>/libs`` so ``parentDir`` gives the reprobuild
  # repo root the candidate lists are anchored at.
  if reprobuildLibsRoot.len > 0:
    # ``configurationRoots``: where the recipe being compiled reaches its
    # workspace (`recipeConfigurationWorkspaceRoots`), so the resolver finds
    # the project's checkout of a library its other packages need
    # (`BootstrapPackageLibraries`).
    let siblingFlags = bootstrapSiblingPackagePathFlags(
      reprobuildLibsRoot.parentDir, workDir.parentDir, configurationRoots,
      recipeRoot)
    for flag in siblingFlags:
      result.add(flag)

proc recipeLibPathFlags(workDir, recipePath: string): seq[string] =
  ## The library ``--path:`` flags of a compile OF ``recipePath``: the
  ## work directory's library set (``reproLibPathFlags``) followed by the
  ## search directories of the packages that recipe declares
  ## (``declaredPackagePathDirs``).
  ##
  ## Every engine compile of a recipe -- interface extraction, the provider
  ## compile, the lock refresh's probes and a lock-pinned catalog recipe,
  ## all of which reach ``interfaceExtractionCommand`` /
  ## ``providerCompileCommand`` -- takes its flags from here, and the cache
  ## identities of those compiles take theirs from here too, so the flags a
  ## compile runs with and the flags its key names cannot drift apart.
  ##
  ## The declared packages are appended LAST so the reprobuild stdlib still
  ## wins on ambiguity -- a third-party package must not be able to shadow
  ## ``repro_project_dsl`` by shipping a module of the same name.
  result = reproLibPathFlags(workDir,
    recipeConfigurationWorkspaceRoots(recipePath),
    recipeRepositoryRoot(recipePath))
  for dir in declaredPackagePathDirs(recipePath):
    let flag = "--path:" & dir
    if flag notin result:
      result.add(flag)

proc normalizedStampPath(path: string): string =
  os.normalizedPath(path).replace('\\', '/')

proc stripNimLineComment(line: string): string =
  let pos = line.find('#')
  if pos >= 0:
    line[0 ..< pos]
  else:
    line

proc splitImportSpecs(text: string): seq[string] =
  var current = ""
  var bracketDepth = 0
  for ch in text:
    case ch
    of '[':
      bracketDepth.inc
      current.add(ch)
    of ']':
      bracketDepth.dec
      current.add(ch)
    of ',':
      if bracketDepth == 0:
        let item = current.strip()
        if item.len > 0:
          result.add(item)
        current.setLen(0)
      else:
        current.add(ch)
    else:
      current.add(ch)
  let item = current.strip()
  if item.len > 0:
    result.add(item)

proc expandImportSpec(spec: string): seq[string] =
  var value = spec.strip()
  if value.len == 0:
    return
  let aliasPos = value.find(" as ")
  if aliasPos >= 0:
    value = value[0 ..< aliasPos].strip()
  if value.startsWith("\"") and value.endsWith("\"") and value.len >= 2:
    value = value[1 .. ^2]
  let openPos = value.find('[')
  let closePos = value.rfind(']')
  if openPos >= 0 and closePos > openPos:
    let prefix = value[0 ..< openPos].strip().strip(chars = {'/'})
    for item in splitImportSpecs(value[openPos + 1 ..< closePos]):
      let suffix = item.strip()
      if suffix.len > 0:
        if prefix.len > 0:
          result.add(prefix & "/" & suffix)
        else:
          result.add(suffix)
  else:
    result.add(value)

proc localNimModulePath(currentFile, projectRoot, spec: string): string =
  if spec.len == 0 or spec.startsWith("std/") or spec == "std" or
      spec.startsWith("pkg/") or spec == "pkg":
    return ""
  var module = spec
  if module.startsWith("./") or module.startsWith("../"):
    module = parentDir(currentFile) / module
  elif module.isAbsolute:
    discard
  else:
    module = projectRoot / module
  if not module.endsWith(".nim") and not module.endsWith(".nims"):
    module.add(".nim")
  module = normalizedStampPath(module)
  let normalizedRoot = normalizedStampPath(projectRoot)
  if module == normalizedRoot or module.startsWith(normalizedRoot & "/"):
    if fileExists(extendedPath(module)):
      return module
  ""

proc nimModulePathInRoot(currentFile, searchRoot, spec: string): string =
  ## TI2 residual fix (b) — resolve a bare/relative import ``spec`` against an
  ## EXTRA search root (an ``extraPaths`` ``--path`` dir), mirroring
  ## ``localNimModulePath`` but anchored at ``searchRoot`` instead of the
  ## module's own project root. Used so a resource module's cross-directory
  ## dependency reachable ONLY via ``extraPaths`` enters the lift source
  ## closure (and thus the ``InterfaceLiftActionKey``), so a content change in
  ## that file re-keys the lift instead of serving a stale artifact.
  if spec.len == 0 or spec.startsWith("std/") or spec == "std" or
      spec.startsWith("pkg/") or spec == "pkg":
    return ""
  # Relative/absolute specs are already resolved by ``localNimModulePath``;
  # here we only resolve the bare ``import somemod`` / ``import a/b`` form that
  # ``--path`` search satisfies.
  if spec.startsWith("./") or spec.startsWith("../") or spec.isAbsolute:
    return ""
  var module = normalizedStampPath(searchRoot) / spec
  if not module.endsWith(".nim") and not module.endsWith(".nims"):
    module.add(".nim")
  module = normalizedStampPath(module)
  let normalizedRoot = normalizedStampPath(searchRoot)
  if (module == normalizedRoot or module.startsWith(normalizedRoot & "/")) and
      fileExists(extendedPath(module)):
    return module
  ""

proc nimImportSpecs(line: string): seq[string] =
  let stripped = stripNimLineComment(line).strip()
  if stripped.startsWith("import "):
    return splitImportSpecs(stripped["import ".len .. ^1])
  if stripped.startsWith("include "):
    return splitImportSpecs(stripped["include ".len .. ^1])
  if stripped.startsWith("from "):
    let rest = stripped["from ".len .. ^1]
    let pos = rest.find(" import ")
    if pos > 0:
      return @[rest[0 ..< pos].strip()]

proc discoverNimSources*(rootModulePath: string;
                         extraRoots: openArray[string] = [];
                         includeSiblingSources = false): seq[string] =
  ## Enumerate the provider compile's input source set.
  ##
  ## Follow imports reachable from ``rootModulePath`` without enumerating
  ## unrelated siblings. An edit that adds an import already changes the
  ## importing source. Scanning its directory here would also record unused
  ## build directories as inputs of the monitored compile.
  ##
  ## This is a bootstrap source set, not a complete freshness check. The
  ## monitored compiler still records non-import reads, including staticRead,
  ## macro inputs, and directory listings performed by the recipe itself.
  ## Legacy unmonitored callers opt into their existing sibling census;
  ## narrowing that census would weaken their incomplete freshness checks.
  ##
  ## TI2 residual fix (b): ``extraRoots`` are additional ``--path`` search
  ## roots (the lift's ``extraPaths``). A bare ``import somemod`` that resolves
  ## into one of these roots is followed transitively (bounded to that root),
  ## so a resource module's cross-directory dependency reachable ONLY via
  ## ``extraPaths`` enters the source closure — and thus the content-addressed
  ## ``InterfaceLiftActionKey``. A change to such a file then re-keys the lift
  ## instead of serving a stale artifact.
  let projectRoot = normalizedStampPath(parentDir(rootModulePath))
  var normalizedExtraRoots: seq[string] = @[]
  for root in extraRoots:
    if root.len > 0:
      let normalized = normalizedStampPath(root)
      if normalized notin normalizedExtraRoots:
        normalizedExtraRoots.add(normalized)
  var pending = @[normalizedStampPath(rootModulePath)]
  var seen = initHashSet[string]()
  while pending.len > 0:
    let path = pending.pop()
    if path in seen:
      continue
    seen.incl(path)
    result.add(path)
    if not fileExists(extendedPath(path)):
      continue
    # The dir the CURRENT file lives in is itself a resolution root for its
    # bare/relative imports (mirrors Nim's own file-relative search), so a
    # module pulled in via ``extraRoots`` can pull its own siblings.
    let currentDir = normalizedStampPath(parentDir(path))
    for line in readFile(extendedPath(path)).splitLines:
      for spec in nimImportSpecs(line):
        for expanded in expandImportSpec(spec):
          let localPath = localNimModulePath(path, projectRoot, expanded)
          if localPath.len > 0 and localPath notin seen:
            pending.add(localPath)
            continue
          # Resolve against the current file's own directory and every extra
          # ``--path`` root, following the bare/relative import out of the
          # project root when (and only when) it lands under one of them.
          for searchRoot in currentDir & normalizedExtraRoots:
            let extraPath = nimModulePathInRoot(path, searchRoot, expanded)
            if extraPath.len > 0 and extraPath notin seen:
              pending.add(extraPath)
              break
  if includeSiblingSources and dirExists(extendedPath(projectRoot)):
    for kind, child in walkDir(projectRoot):
      if kind notin {pcFile, pcLinkToFile}:
        continue
      if not (child.endsWith(".nim") or child.endsWith(".nims")):
        continue
      let normalized = normalizedStampPath(child)
      if normalized notin seen:
        seen.incl(normalized)
        result.add(normalized)
  result.sort(system.cmp[string])

proc walkLibSourcesInto(libsRoot: string; sink: var seq[string];
                        seen: var HashSet[string]) =
  if not dirExists(extendedPath(libsRoot)):
    return
  # NOTE: pass the *non*-extended ``libsRoot`` to ``walkDirRec`` here.
  # On Windows ``walkDirRec`` propagates whatever path it was handed,
  # so feeding it ``\\?\D:\...`` produces ``\\?\D:\...`` children. Those
  # children then survive ``normalizedStampPath`` as ``//?/D:/...`` and
  # the subsequent ``extendedPath`` call re-prefixes them, yielding the
  # invalid ``\\?\\\?\D:\...`` Nim then fails to open. The libs tree is
  # well under MAX_PATH so the raw form is safe.
  for path in walkDirRec(libsRoot):
    if path.endsWith(".nim") or path.endsWith(".nims"):
      let normalized = normalizedStampPath(path)
      if not seen.containsOrIncl(normalized):
        sink.add(normalized)

proc declaredPackageSources*(recipePath: string): seq[string] =
  ## The sources of the packages ``recipePath`` declares that a compile of
  ## it can read: each package's ``repro.nim`` with its local import closure
  ## (the workspace-producer import brings it into the recipe), and every
  ## ``.nim`` / ``.nims`` under the package's ``src`` (on the path through
  ## ``declaredPackagePathDirs``, so any of them can be imported by name).
  ## Not the package's tests or build outputs, which cannot change what the
  ## recipe compiles to. Sorted and deduplicated.
  var seen = initHashSet[string]()
  for depRoot in declaredPackageRoots(recipePath):
    let depRecipe = depRoot / "repro.nim"
    if fileExists(extendedPath(depRecipe)):
      for src in discoverNimSources(depRecipe, declaredPackagePathDirs(
          depRecipe)):
        let normalized = normalizedStampPath(src)
        if not seen.containsOrIncl(normalized):
          result.add(normalized)
    walkLibSourcesInto(depRoot / "src", result, seen)
  result.sort(system.cmp[string])

proc recipeSourceClosure*(modulePath: string;
                          extraPaths: openArray[string] = [];
                          includeSiblingSources = false): seq[string] =
  ## The source set a compile of the recipe ``modulePath`` reads, as every
  ## recipe compile keys, stamps and declares it: the recipe's own import
  ## closure (``discoverNimSources``, following bare imports into
  ## ``extraPaths`` and into the declared packages' search directories) plus
  ## the declared packages' sources (``declaredPackageSources``).
  ##
  ## This is why an edit to a module a recipe imports from a declared
  ## package re-keys the interface extraction and the provider compile of
  ## that recipe: the module is in this closure, and the closure's CONTENT
  ## feeds ``interfaceExtractionFingerprint``, ``providerFingerprintFor``,
  ## ``ProviderArtifactId`` and both freshness records. Sorted and
  ## deduplicated, normalized.
  var roots = @extraPaths
  for dir in declaredPackagePathDirs(modulePath):
    if dir notin roots:
      roots.add(dir)
  var seen = initHashSet[string]()
  for src in discoverNimSources(modulePath, roots, includeSiblingSources):
    let normalized = normalizedStampPath(src)
    if not seen.containsOrIncl(normalized):
      result.add(normalized)
  for src in declaredPackageSources(modulePath):
    if not seen.containsOrIncl(src):
      result.add(src)
  result.sort(system.cmp[string])

proc reproLibSourcesUncached(workDir: string): seq[string] =
  var seen = initHashSet[string]()
  walkLibSourcesInto(workDir / "libs", result, seen)
  # Out-of-tree consumers compile their provider/interface recipes against an
  # EXTERNAL reprobuild libs root (``reproLibPathFlags`` resolves the same
  # root). Fold those sources into the fingerprint so an edit to reprobuild's
  # own libs (e.g. the interface-artifact codec) invalidates the shared
  # provider-nimcache — otherwise the harness reuses a stale compiled
  # ``repro_interface_artifacts`` and emits artifacts the freshly-built
  # ``repro`` binary cannot validate (the harness↔binary fingerprint skew).
  # In-tree (workDir IS reprobuild) this root is empty: the working-tree libs
  # are already covered by the ``workDir / "libs"`` walk above, so reprobuild's
  # own provider compiles are unchanged.
  let externalRoot = reprobuildExternalLibsRoot(workDir)
  if externalRoot.len > 0:
    walkLibSourcesInto(externalRoot, result, seen)

  # The packages a recipe declares are NOT folded in here. They belong to
  # the recipe being compiled, not to ``workDir`` (which is reprobuild's own
  # checkout on the cross-repo path), so they enter that recipe's source
  # closure instead (``recipeSourceClosure``), which keys and stamps every
  # compile of it.
  result.sort(system.cmp[string])

proc fileStamps(paths: openArray[string]): seq[FileStamp]
proc immutableStorePath(path: string): bool

var
  reproLibScopeDepth = 0
  reproLibScopeSources = initTable[string, seq[string]]()
  reproLibScopeStamps = initTable[string, seq[FileStamp]]()

proc beginReproLibSourcesScope*() =
  ## Open a scope in which the library source LIST and its STAMPS are computed
  ## once per root and reused.
  ##
  ## One warm dev-env entry walked and stat-ed reprobuild's `libs/` tree
  ## three times: the fingerprint (twice, for the provider key and the
  ## runtime identity) and the provider freshness check. That was ~37% of a
  ## warm `repro exec` after the fingerprint memo (perf, 2026-09-29). Within
  ## one computation the tree is not expected to move. If it does, the
  ## post-execution consistency check of the provider-compile edge names the
  ## moved inputs, as it always has. Scoped rather than process-wide so a
  ## long-lived session (`repro dev`, `repro watch`) re-reads on every
  ## computation.
  inc reproLibScopeDepth

proc endReproLibSourcesScope*() =
  dec reproLibScopeDepth
  if reproLibScopeDepth <= 0:
    reproLibScopeDepth = 0
    reproLibScopeSources.clear()
    reproLibScopeStamps.clear()


proc reproLibSources(workDir: string): seq[string] =
  if reproLibScopeDepth == 0:
    return reproLibSourcesUncached(workDir)
  let key = normalizedStampPath(workDir)
  if key notin reproLibScopeSources:
    reproLibScopeSources[key] = reproLibSourcesUncached(workDir)
  reproLibScopeSources[key]

proc reproLibSourceStamps(workDir: string; paths: openArray[string]):
    seq[FileStamp] =
  if reproLibScopeDepth == 0:
    return fileStamps(paths)
  let key = normalizedStampPath(workDir)
  if key notin reproLibScopeStamps:
    reproLibScopeStamps[key] = fileStamps(paths)
  reproLibScopeStamps[key]

proc hashReproLibSources(paths: openArray[string]): string =
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.lib-sources.v1")
  for path in paths:
    payload.writeString(path)
    let content = toBytes(readFile(extendedPath(path)))
    payload.writeU64Le(uint64(content.len))
    payload.add(content)
  toHex(blake3DomainDigest(payload, hdActionFingerprint).bytes)

var reproLibFingerprintMemoDir = ""
  ## Where ``reproLibSourceFingerprint`` may keep a stamp-validated record of
  ## its last answer. EMPTY BY DEFAULT, and set only by a caller that is not
  ## itself a monitored action (the dev-env engine, in the process that
  ## `repro exec` / the shell hook runs). The reason is the one that decides
  ## whether this is sound: inside a monitored edge the record would be read
  ## and written by the edge, becoming an observed input of the very action
  ## whose key it helps compute.

proc setReproLibFingerprintMemoDir*(dir: string) =
  ## Opt this process into the stamp-validated fingerprint memo. See
  ## ``reproLibSourceFingerprint``.
  reproLibFingerprintMemoDir = dir

const ReproLibFingerprintMemoSchema = "reprobuild.lib-sources-memo.v1"

proc reproLibFingerprintMemoPath(memoDir, workDir: string): string =
  memoDir / (toHex(blake3DomainDigest(
    toBytes(normalizedStampPath(workDir)), hdActionFingerprint).bytes)[0 ..< 32] &
    ".rbsz")

proc readReproLibFingerprintMemo(path: string):
    tuple[found: bool, stamps: seq[FileStamp], digest: string] =
  if not fileExists(extendedPath(path)):
    return
  try:
    let bytes = toBytes(readFile(extendedPath(path)))
    var pos = 0
    if readString(bytes, pos) != ReproLibFingerprintMemoSchema:
      return
    result.stamps = readFileStamps(bytes, pos)
    result.digest = readString(bytes, pos)
    result.found = result.digest.len > 0
  except CatchableError:
    result.found = false

proc writeReproLibFingerprintMemo(path: string; stamps: openArray[FileStamp];
                                  digest: string) =
  var payload: seq[byte] = @[]
  payload.writeString(ReproLibFingerprintMemoSchema)
  payload.writeFileStamps(stamps)
  payload.writeString(digest)
  try:
    createDir(extendedPath(parentDir(path)))
    # Write-then-rename so a concurrent reader never sees half a record; a
    # torn record would decode as "not found" anyway, but this keeps it from
    # being a routine event under parallel shell entries.
    let tmp = path & "." & $getCurrentProcessId() & ".tmp"
    writeFile(extendedPath(tmp), toByteString(payload))
    moveFile(extendedPath(tmp), extendedPath(path))
  except CatchableError, OSError:
    discard

proc dropReproLibFingerprintMemo(workDir: string) =
  ## Remove this process's memo of ``workDir``'s library fingerprint, if it
  ## keeps one, so the next ``reproLibSourceFingerprint`` re-hashes the
  ## sources. Used when a memoized answer is found not to match them.
  if reproLibFingerprintMemoDir.len == 0:
    return
  try:
    removeFile(extendedPath(reproLibFingerprintMemoPath(
      reproLibFingerprintMemoDir, workDir)))
  except CatchableError, OSError:
    discard

proc reproLibSourceFingerprint(workDir: string): string =
  ## Content digest of every reprobuild library source a provider compile can
  ## import (see ``reproLibSources``). It keys the provider-compile edge, so it
  ## is computed on EVERY dev-env entry, before any cache lookup.
  ##
  ## Hashing ~1,750 files (14 MB) was 75% of the CPU of a fully warm
  ## `repro exec` (measured 2026-09-29 with `perf`; it ran twice per entry,
  ## once for ``frontendRuntimeIdentity`` and once for
  ## ``providerFingerprintFor``). With a memo directory set, the answer is
  ## reused while every source's stamp (path, kind, size, mtime) is unchanged
  ## and the set of sources is the same: a directory walk and stats instead
  ## of reading and hashing the tree.
  ##
  ## SOUNDNESS. This is exactly the check this module already trusts for the
  ## same files: ``ProviderFreshnessCacheRecord.reproLibStamps`` decides
  ## whether a compiled provider is fresh by comparing these stamps, so the
  ## memo introduces no weaker assumption than the freshness check it feeds.
  ## An immutable ``/nix/store`` root is fingerprinted by its path set alone,
  ## as ``reproLibStampsForCache`` already does.
  let paths = reproLibSources(workDir)
  if reproLibFingerprintMemoDir.len == 0:
    return hashReproLibSources(paths)
  let stamps =
    if immutableStorePath(workDir):
      paths.mapIt(FileStamp(path: it, kind: fskRegular))
    else:
      reproLibSourceStamps(workDir, paths)
  let memoPath = reproLibFingerprintMemoPath(reproLibFingerprintMemoDir,
    workDir)
  let memo = readReproLibFingerprintMemo(memoPath)
  if memo.found and memo.stamps == stamps:
    return memo.digest
  result = hashReproLibSources(paths)
  # A stamp that moved WHILE we hashed must not be recorded as the stamp of
  # the content we read: re-stamp after hashing, and record only when nothing
  # moved in between. Otherwise the next entry would trust a digest that
  # describes older bytes.
  let after =
    if immutableStorePath(workDir): stamps
    else: fileStamps(paths)
  if after == stamps:
    writeReproLibFingerprintMemo(memoPath, stamps, result)

proc fileStamp(path: string): FileStamp =
  result.path = normalizedStampPath(path)
  if not fileExists(extendedPath(path)) and not dirExists(extendedPath(path)):
    result.kind = fskMissing
    return
  let info = getFileInfo(extendedPath(path), followSymlink = false)
  result.kind =
    case info.kind
    of pcFile, pcLinkToFile:
      fskRegular
    of pcDir, pcLinkToDir:
      fskDirectory
  result.sizeBytes = uint64(max(info.size, 0))
  let mtime = info.lastWriteTime
  result.mtimeNs = uint64(mtime.toUnix) * 1_000_000_000'u64 +
    uint64(mtime.nanosecond)

proc cacheableWarmEvidence(stamp: FileStamp): bool =
  stamp.kind == fskRegular

proc readInterfaceArtifactWithWarm(path: string): ProjectInterfaceArtifact =
  let evidence = fileStamp(path)
  if processWarmInterfaceArtifacts.hasKey(path):
    let warm = processWarmInterfaceArtifacts[path]
    if cacheableWarmEvidence(evidence) and warm.evidence == evidence:
      inc processWarmInterfaceStats.artifactWarmHits
      return warm.artifact
    inc processWarmInterfaceStats.artifactWarmMisses
  else:
    inc processWarmInterfaceStats.artifactColdReads
  result = readInterfaceArtifact(path)
  if cacheableWarmEvidence(evidence):
    processWarmInterfaceArtifacts[path] = WarmProjectInterfaceArtifact(
      evidence: evidence,
      artifact: result)

proc fileStamps(paths: openArray[string]): seq[FileStamp] =
  for path in paths:
    result.add(fileStamp(path))
  result.sort do (a, b: FileStamp) -> int:
    cmp(a.path, b.path)

proc restampRecordedInputs(stamps: openArray[FileStamp]): seq[FileStamp] =
  for stamp in stamps:
    result.add(fileStamp(stamp.path))
  result.sort do (a, b: FileStamp) -> int:
    cmp(a.path, b.path)

proc immutableStorePath(path: string): bool =
  normalizedStampPath(path).startsWith("/nix/store/")

proc reproLibStampsForCache(workDir: string): seq[FileStamp] =
  if immutableStorePath(workDir):
    return @[]
  reproLibSourceStamps(workDir, reproLibSources(workDir))

proc interfaceLiftSources(modulePath, resourceModule: string;
                          extraPaths: openArray[string] = [];
                          includeSiblingSources = false): seq[string] =
  ## The full source closure a lift compiles: the producer's own module
  ## closure plus, when a producer declares a separate resource module (TI1),
  ## that module's closure. Both feed the extraction fingerprint so a
  ## resource-module edit re-keys the lift.
  ##
  ## TI2 residual fix (b): ``extraPaths`` are threaded into the source-closure
  ## walk so a resource module's cross-directory dependency reachable ONLY via
  ## an extra ``--path`` is discovered (with its CONTENT), not just named by
  ## basename. A change to such a file re-keys the lift.
  ##
  ## The recipe's closure is ``recipeSourceClosure``, so the packages the
  ## recipe declares are part of it. A resource module is compiled into the
  ## same lift, with the same declared-package directories on its path, so
  ## its bare imports are followed into them too.
  result = recipeSourceClosure(modulePath, extraPaths, includeSiblingSources)
  if resourceModule.len > 0:
    var resourceRoots = @extraPaths
    for dir in declaredPackagePathDirs(modulePath):
      if dir notin resourceRoots:
        resourceRoots.add(dir)
    for src in discoverNimSources(resourceModule, resourceRoots,
                                  includeSiblingSources):
      let normalized = normalizedStampPath(src)
      if normalized notin result:
        result.add(normalized)

proc interfaceExtractionContext(modulePath: string;
                                workDir = getCurrentDir();
                                includeReproLibFingerprint = true;
                                resourceModule = "";
                                extraPaths: openArray[string] = [];
                                includeSiblingSources = false):
    InterfaceExtractionContext =
  let sources = interfaceLiftSources(modulePath, resourceModule, extraPaths,
    includeSiblingSources)
  var libPathFlags = recipeLibPathFlags(workDir, modulePath)
  # TI1: the producer's declared resource module + extra ``--path``s are part
  # of the lift's input identity — a change to the extra path set re-keys the
  # extraction (a different resource module resolves a different closure).
  if resourceModule.len > 0:
    libPathFlags.add("--resource-module:" & normalizedStampPath(resourceModule))
  for extra in extraPaths:
    if extra.len > 0:
      libPathFlags.add("--path:" & normalizedStampPath(extra))
  # The selected catalog decides which module a catalog `uses:` imports
  # (`catalogSelectionIdentity`); the recipe text does not change with it.
  let catalogSelection = catalogSelectionIdentity(modulePath)
  if catalogSelection.len > 0:
    libPathFlags.add(catalogSelection)
  InterfaceExtractionContext(
    modulePath: normalizedStampPath(modulePath),
    workDir: normalizedStampPath(workDir),
    nimCompiler: nimCompilerPath(),
    libPathFlags: libPathFlags,
    reproLibFingerprint:
      if includeReproLibFingerprint: reproLibSourceFingerprint(workDir)
      else: "",
    sources: sources)

proc interfaceExtractionCacheContext(modulePath: string;
                                     workDir = getCurrentDir();
                                     resourceModule = "";
                                     extraPaths: openArray[string] = []):
    InterfaceExtractionContext =
  # An immutable-store work directory's library set cannot change, so it is
  # left out; the recipe's declared packages are the recipe's own and stay.
  var libPathFlags =
    if immutableStorePath(workDir): @[]
    else: reproLibPathFlags(workDir,
      recipeConfigurationWorkspaceRoots(modulePath),
      recipeRepositoryRoot(modulePath))
  for dir in declaredPackagePathDirs(modulePath):
    let flag = "--path:" & dir
    if flag notin libPathFlags:
      libPathFlags.add(flag)
  if resourceModule.len > 0:
    libPathFlags.add("--resource-module:" & normalizedStampPath(resourceModule))
  for extra in extraPaths:
    if extra.len > 0:
      libPathFlags.add("--path:" & normalizedStampPath(extra))
  # The selected catalog decides which module a catalog `uses:` imports
  # (`catalogSelectionIdentity`); the recipe text does not change with it.
  let catalogSelection = catalogSelectionIdentity(modulePath)
  if catalogSelection.len > 0:
    libPathFlags.add(catalogSelection)
  InterfaceExtractionContext(
    modulePath: normalizedStampPath(modulePath),
    workDir: normalizedStampPath(workDir),
    nimCompiler: nimCompilerPath(),
    libPathFlags: libPathFlags,
    reproLibFingerprint: "",
    sources: @[])

proc interfaceContextsMatchForCache(a, b: InterfaceExtractionContext): bool =
  a.modulePath == b.modulePath and
    a.workDir == b.workDir and
    a.nimCompiler == b.nimCompiler and
    (a.libPathFlags == b.libPathFlags or immutableStorePath(a.workDir))

proc interfaceExtractionFingerprint(context: InterfaceExtractionContext):
    ContentDigest =
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.interfaceExtract.v1")
  payload.writeString(context.modulePath)
  payload.writeString(context.workDir)
  payload.writeString(context.nimCompiler)
  payload.writeStringSeq(context.libPathFlags)
  payload.writeString(context.reproLibFingerprint)
  for path in context.sources:
    payload.writeString(path)
    let content = toBytes(readFile(extendedPath(path)))
    payload.writeU64Le(uint64(content.len))
    payload.add(content)
  blake3DomainDigest(payload, hdActionFingerprint)

proc interfaceExtractionFingerprint*(modulePath: string;
                                     workDir = getCurrentDir()): ContentDigest =
  interfaceExtractionFingerprint(interfaceExtractionContext(modulePath, workDir))

proc interfaceExtractionCachePath(artifactPath: string): string =
  artifactPath & ".inputs"

proc interfaceExtractionMetadataPath(artifactPath: string): string =
  artifactPath & ".inputs.meta"

proc interfaceLiftActionKeyPath*(artifactPath: string): string =
  ## TI1: the sidecar recording the ``InterfaceLiftActionKey`` an artifact was
  ## materialized under, so a second lift with an unchanged input closure is a
  ## cache HIT without re-running the lift edge.
  artifactPath & ".liftkey"

proc writeInterfaceExtractionCacheRecord(artifactPath: string;
    context: InterfaceExtractionContext; fingerprint: ContentDigest) =
  let record = InterfaceExtractionCacheRecord(
    context: context,
    sourceStamps: fileStamps(context.sources),
    reproLibStamps: reproLibStampsForCache(context.workDir),
    inputFingerprint: fingerprint)
  try:
    let metadataPath = interfaceExtractionMetadataPath(artifactPath)
    writeFile(extendedPath(metadataPath),
      toByteString(encodeInterfaceExtractionCacheRecord(record)))
    let evidence = fileStamp(metadataPath)
    if cacheableWarmEvidence(evidence):
      processWarmInterfaceMetadata[metadataPath] =
        WarmInterfaceExtractionCacheRecord(
          evidence: evidence,
          record: record)
  except CatchableError:
    discard

proc readInterfaceExtractionCacheRecord(path: string):
    tuple[record: Option[InterfaceExtractionCacheRecord];
          warmHitAccounted: bool] =
  let evidence = fileStamp(path)
  if evidence.kind == fskMissing:
    return (none(InterfaceExtractionCacheRecord), false)
  if processWarmInterfaceMetadata.hasKey(path):
    let warm = processWarmInterfaceMetadata[path]
    if cacheableWarmEvidence(evidence) and warm.evidence == evidence:
      inc processWarmInterfaceStats.metadataWarmHits
      return (some(warm.record), true)
    inc processWarmInterfaceStats.metadataWarmMisses
  else:
    inc processWarmInterfaceStats.metadataColdReads
  try:
    let record =
      decodeInterfaceExtractionCacheRecord(fromByteString(readFile(extendedPath(path))))
    if cacheableWarmEvidence(evidence):
      processWarmInterfaceMetadata[path] =
        WarmInterfaceExtractionCacheRecord(
          evidence: evidence,
          record: record)
    return (some(record), false)
  except CatchableError:
    return (none(InterfaceExtractionCacheRecord), false)

proc cachedInterfaceArtifactByMetadata(artifactPath, stubPath: string;
                                       context: InterfaceExtractionContext;
                                       requireStub = true):
    Option[ProjectInterfaceArtifact] =
  if not fileExists(extendedPath(artifactPath)):
    return none(ProjectInterfaceArtifact)
  if requireStub and not fileExists(extendedPath(stubPath)):
    return none(ProjectInterfaceArtifact)
  let lookup = readInterfaceExtractionCacheRecord(
    interfaceExtractionMetadataPath(artifactPath))
  if lookup.record.isNone:
    return none(ProjectInterfaceArtifact)
  let cached = lookup.record.get()
  if not interfaceContextsMatchForCache(cached.context, context):
    return none(ProjectInterfaceArtifact)
  processWarmInterfaceStats.metadataRevalidatedSources +=
    cached.sourceStamps.len
  if cached.sourceStamps != restampRecordedInputs(cached.sourceStamps):
    return none(ProjectInterfaceArtifact)
  processWarmInterfaceStats.metadataRevalidatedReproLibs +=
    cached.reproLibStamps.len
  # Inside a ``beginReproLibSourcesScope`` (a dev-env computation) the library
  # stamps were already taken once for this computation, by the fingerprint
  # memo and the provider freshness check. Compare against THAT list rather
  # than stat-ing every recorded path a second time: it is the same stamp
  # check, it is free here, and because it is a fresh walk it also notices a
  # library source that was added or removed, which re-stamping only the
  # recorded paths cannot. Outside a scope nothing has walked the tree yet, so
  # re-stamping the recorded paths stays the cheaper question.
  let currentLibStamps =
    if reproLibScopeDepth > 0: reproLibStampsForCache(context.workDir)
    else: restampRecordedInputs(cached.reproLibStamps)
  if cached.reproLibStamps != currentLibStamps:
    return none(ProjectInterfaceArtifact)
  try:
    # The record describes the artifact on disk only if the extraction that
    # wrote the record also wrote the artifact. Both sidecars are written
    # together, after the artifact, under the same INPUT fingerprint, so the
    # ``.inputs`` sidecar is what ties the three together. This used to
    # compare ``artifact.interfaceFingerprint`` instead, but that is the
    # SEMANTIC digest of the extracted interface (an output), which never
    # equals the input fingerprint: every metadata lookup missed and fell
    # through to re-hashing the whole source closure, sibling sources
    # included, so an unrelated file created beside the recipe re-extracted
    # the interface and rebuilt the provider.
    let cachePath = interfaceExtractionCachePath(artifactPath)
    if readFile(extendedPath(cachePath)).strip() !=
        toHex(cached.inputFingerprint.bytes):
      return none(ProjectInterfaceArtifact)
    let artifact = readInterfaceArtifactWithWarm(artifactPath)
    if not lookup.warmHitAccounted:
      inc processWarmInterfaceStats.metadataWarmHits
    return some(artifact)
  except CatchableError:
    return none(ProjectInterfaceArtifact)

proc cachedInterfaceArtifactByFingerprint(artifactPath, stubPath: string;
                                          fingerprint: ContentDigest;
                                          requireStub = true):
    Option[ProjectInterfaceArtifact] =
  let cachePath = interfaceExtractionCachePath(artifactPath)
  if not (fileExists(extendedPath(artifactPath)) and fileExists(extendedPath(cachePath))):
    return none(ProjectInterfaceArtifact)
  if requireStub and not fileExists(extendedPath(stubPath)):
    return none(ProjectInterfaceArtifact)
  if readFile(extendedPath(cachePath)).strip() != toHex(fingerprint.bytes):
    return none(ProjectInterfaceArtifact)
  try:
    let artifact = readInterfaceArtifactWithWarm(artifactPath)
    inc processWarmInterfaceStats.metadataWarmHits
    return some(artifact)
  except CatchableError:
    return none(ProjectInterfaceArtifact)

proc interfaceExtractionCacheProbe(modulePath, artifactPath, stubPath: string;
                                   workDir: string;
                                   requireStub: bool;
                                   resourceModule: string;
                                   extraPaths: openArray[string]):
    tuple[artifact: Option[ProjectInterfaceArtifact];
          fingerprintContext: InterfaceExtractionContext;
          inputFingerprint: ContentDigest] =
  ## The two-stage warm check every interface extraction performs before it
  ## considers compiling anything: a cheap metadata/stamp revalidation, then
  ## a content fingerprint.
  ##
  ## Factored out of ``extractInterfaceFromModule`` so the engine-side caller
  ## can ask the SAME question without spawning the extraction edge — the
  ## edge costs a process launch plus io-monitor wiring, which is pure
  ## overhead on the overwhelmingly common warm path. The returned
  ## fingerprint context is handed back so a MISS does not pay for hashing
  ## every source a second time inside the extractor.
  let extractionContext = interfaceExtractionCacheContext(modulePath, workDir,
    resourceModule, extraPaths)
  let metadataCached = cachedInterfaceArtifactByMetadata(artifactPath,
    stubPath, extractionContext, requireStub)
  if metadataCached.isSome:
    result.artifact = metadataCached
    return

  result.fingerprintContext = interfaceExtractionContext(modulePath, workDir,
    includeReproLibFingerprint = true, resourceModule = resourceModule,
    extraPaths = extraPaths, includeSiblingSources = true)
  result.inputFingerprint =
    interfaceExtractionFingerprint(result.fingerprintContext)
  let cached = cachedInterfaceArtifactByFingerprint(artifactPath, stubPath,
    result.inputFingerprint, requireStub)
  if cached.isSome:
    writeInterfaceExtractionCacheRecord(artifactPath,
      result.fingerprintContext, result.inputFingerprint)
    result.artifact = cached

## There is deliberately no exported "is the interface already fresh?" probe
## here. One existed (``cachedInterfaceArtifact``) so ``repro_cli_support``
## could short-circuit the extraction EDGE, and it was UNSOUND: its key is an
## import walk of the recipe's TEXT, which cannot see a dependency the recipe
## acquires during macro expansion, so editing such a file left it warm and
## served a stale interface behind a green build. The engine decides whether
## the edge re-runs, from the monitored read set. See ``extractInterfaceEdge``
## in ``repro_cli_support`` and Compiles-Are-Normal-Edges.md.
##
## ``interfaceExtractionCacheProbe`` above is retained for the in-process
## ``extractInterfaceFromModule`` path (tests, bootstrap, and the temp-root
## solver probe), which has no engine to defer to.

proc interfaceExtractionOutputs*(artifactPath, stubPath: string): seq[string] =
  ## Every file one interface extraction writes and that a later run reads
  ## back — the artifact, the Nim stub, and the two freshness sidecars.
  ##
  ## All four must be DECLARED outputs of the extraction edge. Declaring only
  ## the artifact would make a cache hit restore a file whose sidecars are
  ## absent, so the in-process freshness probe would miss and every direct
  ## (non-edge) caller would re-extract — a silent loss of the cache rather
  ## than an error.
  result = @[artifactPath]
  if stubPath.len > 0:
    result.add(stubPath)
  result.add(interfaceExtractionCachePath(artifactPath))
  result.add(interfaceExtractionMetadataPath(artifactPath))

proc firstExistingPrefix(candidates: openArray[string]; header: string;
                         libraryNames: openArray[string]): string =
  proc hasLibrary(prefix, libraryName: string): bool =
    let exact = prefix / "lib" / libraryName
    if fileExists(extendedPath(exact)):
      return true
    let dot = libraryName.find('.')
    let stem =
      if dot > 0:
        libraryName[0 ..< dot]
      else:
        libraryName
    if not dirExists(extendedPath(prefix / "lib")):
      return false
    for kind, path in walkDir(extendedPath(prefix / "lib")):
      if kind == pcFile:
        let tail = splitPath(path).tail
        if tail == libraryName or tail.startsWith(stem & "."):
          return true

  for prefix in candidates:
    if prefix.len == 0:
      continue
    if not fileExists(extendedPath(prefix / header)):
      continue
    for libraryName in libraryNames:
      if hasLibrary(prefix, libraryName):
        return prefix
  ""

proc nixLibFile(prefix, libraryName: string): string =
  ## The actual library file under ``prefix/lib`` matching ``libraryName``
  ## (exact, or ``<stem>.*`` for a versioned soname), or "" — mirrors the
  ## resolution in ``firstExistingPrefix.hasLibrary`` but returns the file.
  let libDir = prefix / "lib"
  let exact = libDir / libraryName
  if fileExists(extendedPath(exact)):
    return exact
  let dot = libraryName.find('.')
  let stem =
    if dot > 0: libraryName[0 ..< dot]
    else: libraryName
  if not dirExists(extendedPath(libDir)):
    return ""
  for kind, path in walkDir(extendedPath(libDir)):
    if kind == pcFile:
      let tail = splitPath(path).tail
      if tail == libraryName or tail.startsWith(stem & "."):
        return path
  ""

const
  # The size of the largest object-header prefix `soMatchesHostArch` reads: a
  # fat header plus the slice table of any realistic universal binary (each
  # ``fat_arch`` is 20 bytes).
  HeaderBytes = 512
  ArMagic = [byte('!'), byte('<'), byte('a'), byte('r'), byte('c'),
             byte('h'), byte('>'), byte('\n')]

proc objectHeaderMatchesHostArch(hdr: seq[byte]): bool
proc archiveMatchesHostArch(f: File): bool

proc soMatchesHostArch(libFile: string): bool =
  ## Guard the ``/nix/store`` globs (``nixPrefix``, ``nixLibDirIn``) and the
  ## other fallback candidates against picking a library this host's loader
  ## cannot map. A store is not single-architecture: the fleet's shared store
  ## holds x86-64, aarch64 AND i686 copies of libraries like xxHash and
  ## OpenSSL under store-path names that differ only in their hash, so a bare
  ## glob can return any of them. Observed failures: the aarch64
  ## ``libxxhash.so`` on an x86-64 runner (``ld: … libxxhash.so is
  ## incompatible with elf64-x86-64``), and a 32-bit OpenSSL baked into a
  ## 64-bit helper's RPATH (``libcrypto.so.3: wrong ELF class: ELFCLASS32``,
  ## reprobuild-pm issue 2026-10-03 "source interface extraction cannot load
  ## OpenSSL").
  ##
  ## "Host" is the architecture this binary was compiled for, which is also
  ## the target of every helper it compiles for itself: those compiles pass no
  ## ``--cpu``. A file is rejected when its header names something the host
  ## loader cannot map:
  ##
  ## * an ELF whose class (``EI_CLASS``, byte 4: 32/64-bit), data encoding
  ##   (``EI_DATA``, byte 5) or ``e_machine`` (bytes 18–19) differs from the
  ##   host — the class check is not redundant with the machine check: the
  ##   x32 and aarch64-ILP32 ABIs are ``ELFCLASS32`` objects carrying the
  ##   64-bit family's ``EM_X86_64`` / ``EM_AARCH64``; or any ELF on macOS,
  ##   whose dyld cannot load one;
  ## * a thin Mach-O of the wrong word size or ``cputype``, a universal
  ##   (fat) Mach-O with no slice for the host ``cputype``, or any Mach-O on a
  ##   non-Darwin host.
  ##
  ## Header layouts: the System V gABI ELF header
  ## (https://www.sco.com/developers/gabi/latest/ch4.eheader.html) and
  ## ``<mach-o/loader.h>`` / ``<mach-o/fat.h>`` / ``<mach/machine.h>``.
  ##
  ## A static archive (``.a``) is judged by its first member that carries an
  ## object header (see ``archiveMatchesHostArch``): a cross-build leaves
  ## ``sqlite-static-aarch64-unknown-linux-musl`` in the store with only a
  ## ``libsqlite3.a``, and an unclassified archive let ``nixLibDirIn`` hand an
  ## x86-64 link that directory (``ld: skipping incompatible … libsqlite3.a``,
  ## ``cannot find -lsqlite3``; measured 2026-10-30).
  ##
  ## Anything else the header does not identify — a linker script (glibc's
  ## ``libc.so`` is one), an unreadable or short file, or a host machine
  ## absent from the tables below — is treated as a match: the linker or
  ## loader decides, as it did before this guard existed.
  var f: File
  if not open(f, extendedPath(libFile)):
    return true
  defer: close(f)
  var hdr: array[HeaderBytes, byte]
  let got = readBytes(f, hdr, 0, HeaderBytes)
  if got < 8:
    return true
  if hdr[0 ..< ArMagic.len] == ArMagic:
    return archiveMatchesHostArch(f)
  objectHeaderMatchesHostArch(hdr[0 ..< got])

proc objectHeaderMatchesHostArch(hdr: seq[byte]): bool =
  ## The header test of ``soMatchesHostArch`` over bytes already read:
  ## ``hdr`` is a file's (or an archive member's) first ``HeaderBytes`` at
  ## most.
  let got = hdr.len
  if got < 8:
    return true
  proc le32(at: int): uint32 =
    uint32(hdr[at]) or (uint32(hdr[at + 1]) shl 8) or
      (uint32(hdr[at + 2]) shl 16) or (uint32(hdr[at + 3]) shl 24)
  proc be32(at: int): uint32 =
    (uint32(hdr[at]) shl 24) or (uint32(hdr[at + 1]) shl 16) or
      (uint32(hdr[at + 2]) shl 8) or uint32(hdr[at + 3])
  const
    EM_386 = 0x03'u16
    EM_X86_64 = 0x3E'u16
    EM_AARCH64 = 0xB7'u16
    EM_ARM = 0x28'u16
    CPU_TYPE_X86_64 = 0x01000007'u32
    CPU_TYPE_ARM64 = 0x0100000C'u32
    hostIs64 = sizeof(pointer) == 8
    hostMachine =
      when hostCPU == "amd64": EM_X86_64
      elif hostCPU == "arm64": EM_AARCH64
      elif hostCPU == "i386": EM_386
      elif hostCPU == "arm": EM_ARM
      else: 0'u16
    hostCpuType =
      when hostCPU == "amd64": CPU_TYPE_X86_64
      elif hostCPU == "arm64": CPU_TYPE_ARM64
      else: 0'u32

  if hdr[0] == 0x7F'u8 and hdr[1] == byte('E') and
     hdr[2] == byte('L') and hdr[3] == byte('F'):
    when defined(macosx):
      return false                    # dyld cannot load an ELF at all
    else:
      if got < 20:
        return true
      # EI_CLASS: 1 = ELFCLASS32, 2 = ELFCLASS64.
      if hdr[4] != (if hostIs64: 2'u8 else: 1'u8):
        return false
      # EI_DATA: 1 = little-endian, 2 = big-endian.
      if hdr[5] != (if cpuEndian == littleEndian: 1'u8 else: 2'u8):
        return false
      if hostMachine == 0'u16:
        return true                   # unknown host machine -> class only
      let eMachine =
        if cpuEndian == littleEndian:
          uint16(hdr[18]) or (uint16(hdr[19]) shl 8)
        else:
          (uint16(hdr[18]) shl 8) or uint16(hdr[19])
      return eMachine == hostMachine

  # Mach-O magics as they appear in the file's first four bytes.
  let thin64 = hdr[0] == 0xCF'u8 and hdr[1] == 0xFA'u8 and
    hdr[2] == 0xED'u8 and hdr[3] == 0xFE'u8      # MH_MAGIC_64, little-endian
  let thin32 = hdr[0] == 0xCE'u8 and hdr[1] == 0xFA'u8 and
    hdr[2] == 0xED'u8 and hdr[3] == 0xFE'u8      # MH_MAGIC, little-endian
  let fat = hdr[0] == 0xCA'u8 and hdr[1] == 0xFE'u8 and
    hdr[2] == 0xBA'u8 and hdr[3] == 0xBE'u8      # FAT_MAGIC, big-endian
  if not (thin64 or thin32 or fat):
    return true                       # not an object header we classify
  when not defined(macosx):
    return false                      # no non-Darwin loader maps a Mach-O
  else:
    if thin32:
      return not hostIs64
    if thin64:
      return hostCpuType == 0'u32 or le32(4) == hostCpuType
    # FAT_MAGIC is also the Java class-file magic; there bytes 4..7 are a
    # class-file version (>= 45), never a plausible slice count. Leave such a
    # file, and a slice table longer than the bytes read, to the loader.
    let slices = int(be32(4))
    if slices <= 0 or slices > 32 or 8 + slices * 20 > got:
      return true
    if hostCpuType == 0'u32:
      return true
    for i in 0 ..< slices:
      if be32(8 + i * 20) == hostCpuType:
        return true
    false

proc isObjectHeader(hdr: openArray[byte]): bool =
  ## Whether ``hdr`` opens with a magic ``objectHeaderMatchesHostArch``
  ## classifies: ELF, or a thin or universal Mach-O.
  if hdr.len < 4:
    return false
  (hdr[0] == 0x7F'u8 and hdr[1] == byte('E') and hdr[2] == byte('L') and
   hdr[3] == byte('F')) or
  (hdr[0] in [0xCF'u8, 0xCE'u8] and hdr[1] == 0xFA'u8 and
   hdr[2] == 0xED'u8 and hdr[3] == 0xFE'u8) or
  (hdr[0] == 0xCA'u8 and hdr[1] == 0xFE'u8 and hdr[2] == 0xBA'u8 and
   hdr[3] == 0xBE'u8)

proc archiveMatchesHostArch(f: File): bool =
  ## Classify a static archive by the first member whose data opens with an
  ## object header; the archive's own header says nothing about the
  ## architecture. ``f`` is positioned anywhere; the walk starts after the
  ## 8-byte global header. Members follow the common ar(5) layout
  ## (https://man.freebsd.org/cgi/man.cgi?query=ar&sektion=5): a 60-byte
  ## header whose name is bytes 0..15 and whose decimal size is bytes 48..57,
  ## data padded to an even offset. The GNU symbol table (``/``) and long-name
  ## table (``//``) and the BSD ``__.SYMDEF`` are skipped because their data
  ## is no object header; a BSD ``#1/N`` long name prefixes the data with N
  ## bytes of name. An archive with no classifiable member (empty, or a
  ## symbol table only), a malformed header or an over-long walk is accepted
  ## and left to the linker, as the unclassified case always was.
  const MaxMembers = 4096
  let total = getFileSize(f)
  var pos = int64(ArMagic.len)
  for _ in 0 ..< MaxMembers:
    if pos + 60 > total:
      return true
    setFilePos(f, pos)
    var mh: array[60, byte]
    if readBytes(f, mh, 0, 60) < 60:
      return true
    var name = ""
    for i in 0 ..< 16: name.add(char(mh[i]))
    var sizeText = ""
    for i in 48 ..< 58: sizeText.add(char(mh[i]))
    var memberSize: int64
    try:
      memberSize = parseBiggestInt(sizeText.strip())
    except ValueError:
      return true
    if memberSize < 0:
      return true
    var dataPos = pos + 60
    var dataLen = memberSize
    if name.startsWith("#1/"):
      var nameLen: int
      try:
        nameLen = parseInt(name[3 .. ^1].strip())
      except ValueError:
        return true
      dataPos += nameLen
      dataLen -= nameLen
    if dataLen >= 8:
      setFilePos(f, dataPos)
      var hdr: array[HeaderBytes, byte]
      let got = readBytes(f, hdr, 0, min(HeaderBytes, int(dataLen)))
      if isObjectHeader(hdr.toOpenArray(0, got - 1)):
        return objectHeaderMatchesHostArch(hdr[0 ..< got])
    pos = pos + 60 + memberSize + (memberSize and 1)
  true

proc nixPrefix(namePattern, header: string;
               libraryNames: openArray[string]): string =
  if not dirExists(extendedPath("/nix/store")):
    return ""
  let needle = namePattern.replace("*", "")
  # Visit candidates in sorted order, as `config.nims`'s `nixPrefix` does
  # (it sorts its `find` output) and as `nixLibDirIn` does: an unsorted
  # `walkDir` makes the chosen prefix depend on directory order, so the
  # helper and the source build could pick different store builds.
  var prefixes: seq[string] = @[]
  # TODO(win-longpath): walk results escape; needs review
  for kind, path in walkDir("/nix/store"):
    if kind != pcDir:
      continue
    let tail = splitPath(path).tail
    if needle.len > 0 and tail.find(needle) < 0:
      continue
    prefixes.add(path)
  prefixes.sort()
  for path in prefixes:
    if not fileExists(extendedPath(path / header)):
      continue
    for libraryName in libraryNames:
      let lib = nixLibFile(path, libraryName)
      # Skip a store build whose library is for the wrong architecture — the
      # shared store holds both x86-64 and aarch64 copies under the same
      # ``*-xxHash-*`` name and this glob would otherwise pick either one.
      if lib.len > 0 and soMatchesHostArch(lib):
        return path
  ""

const InterfaceLibSubdirs = [
  "lib",
  "lib64",
  "lib/x86_64-linux-gnu",
  "lib/aarch64-linux-gnu",
]
  ## Mirror of `config.nims`'s `LibSubdirs`: the standard lib subdirectories
  ## a `-L` search must probe (plain `lib`, `lib64`, Debian-multiarch triples)
  ## so a bare prefix like `/usr` resolves regardless of host layout.

proc dirHoldsLibrary(libDir: string; dylibNames: openArray[string];
                     hostArchOnly: bool): bool =
  ## Mirror of `config.nims`'s `dirHoldsLibrary`: whether `libDir` holds one
  ## of `dylibNames` -- and, when `hostArchOnly`, none of them built for
  ## another architecture (see `soMatchesHostArch`). The names are
  ## alternatives for one `-l`, so a static archive, which the header check
  ## cannot classify, must not vouch for a directory whose shared object is
  ## foreign: the linker prefers the shared object.
  result = false
  for dylibName in dylibNames:
    let path = libDir / dylibName
    if fileExists(extendedPath(path)):
      if hostArchOnly and not soMatchesHostArch(path):
        return false
      result = true

proc firstExistingPrefixLibDir(prefix: string;
                               dylibNames: openArray[string];
                               hostArchOnly = false): string =
  ## Mirror of `config.nims`'s `firstExistingPrefixLibDir`: return the
  ## absolute libdir under `prefix` that holds one of `dylibNames`, or "".
  for libSub in InterfaceLibSubdirs:
    let candidate = prefix / libSub
    if dirHoldsLibrary(candidate, dylibNames, hostArchOnly):
      return candidate
  ""

proc firstExistingLibDir(candidates: openArray[string];
                         dylibNames: openArray[string];
                         hostArchOnly = false): string =
  ## Mirror of `config.nims`'s `firstExistingLibDir`: probe each candidate
  ## directly (it may already be a libdir like `/usr/lib64`) and then walk
  ## the standard lib subdirectories so a candidate like `/usr` resolves on
  ## `/usr/lib`, `/usr/lib64`, or a Debian-multiarch host.
  ##
  ## `hostArchOnly` is for candidates nobody chose for this build — a
  ## conventional prefix, a store glob — where the directory's existence says
  ## nothing about its architecture. An explicitly named prefix is taken as
  ## given: a caller who names one owns that choice.
  for candidate in candidates:
    let path = candidate.strip()
    if path.len == 0:
      continue
    if dirHoldsLibrary(path, dylibNames, hostArchOnly):
      return path
    let resolved = firstExistingPrefixLibDir(path, dylibNames, hostArchOnly)
    if resolved.len > 0:
      return resolved
  ""

proc nixLdflagsLibDirIn(nixLdflags: string;
                        dylibNames: openArray[string]): string =
  ## Mirror of `config.nims`'s `nixLdflagsLibDir`: the first `-L<dir>` in
  ## `nixLdflags` (the active Nix dev shell's own link inputs, normally the
  ## value of `NIX_LDFLAGS`) that carries one of `dylibNames`. Unlike a store
  ## glob this is the shell's deliberate choice for its target, so it needs no
  ## architecture filter. The value is a parameter so a resolver built on it
  ## can be tested without mutating the process environment.
  for token in nixLdflags.splitWhitespace():
    if token.startsWith("-L") and token.len > 2:
      let dir = token[2 .. ^1]
      for dylibName in dylibNames:
        if fileExists(extendedPath(dir / dylibName)):
          return dir
  ""

proc nixLdflagsLibDir(dylibNames: openArray[string]): string =
  nixLdflagsLibDirIn(getEnv("NIX_LDFLAGS"), dylibNames)

proc nixLibDirIn*(storeRoot, namePattern: string;
                  dylibNames: openArray[string]): string =
  ## Mirror of `config.nims`'s `nixLibDir`: scan `storeRoot` for a store
  ## path matching `namePattern` whose libdir holds one of `dylibNames` built
  ## for the host target.
  ##
  ## Candidates are visited in sorted order — `config.nims` sorts its store
  ## listing (`nixStorePrefixes`), and an unsorted `walkDir` would make the
  ## choice depend on directory order — and each is filtered by
  ## `soMatchesHostArch`. Without
  ## the filter "the first sorted match" is an arbitrary architecture on a
  ## mixed store: CI's first `*-openssl-*` was a 32-bit build, baked into a
  ## 64-bit helper's RPATH. `storeRoot` is a parameter so the selection can be
  ## tested against a store-shaped directory; production passes `/nix/store`
  ## through `nixLibDir`.
  if not dirExists(extendedPath(storeRoot)):
    return ""
  let needle = namePattern.replace("*", "")
  var prefixes: seq[string] = @[]
  for kind, path in walkDir(storeRoot):
    if kind != pcDir:
      continue
    let tail = splitPath(path).tail
    if needle.len > 0 and tail.find(needle) < 0:
      continue
    prefixes.add(path)
  prefixes.sort()
  for path in prefixes:
    let libDir = firstExistingLibDir([path], dylibNames, hostArchOnly = true)
    if libDir.len > 0:
      return libDir
  ""

proc nixLibDir(namePattern: string; dylibNames: openArray[string]): string =
  nixLibDirIn("/nix/store", namePattern, dylibNames)

proc engineIdentityDefines*(): seq[string] =
  ## The engine's identity, handed to every recipe compile it runs so that a
  ## diagnostic the DSL raises at macro-expansion time can name the build
  ## that ran it: the image path (`publicCliImagePath`, the path that
  ## re-enters this engine) and its source revision. The DSL reads them as
  ## `reproEngineImage` / `reproEngineRevision` and uses them only in the
  ## skew refusal (Cross-Repo-Source-Consumption.md §9.2a). They are argv,
  ## so they key the compile like any other define.
  @["--define:reproEngineImage=" & publicCliImagePath(),
    "--define:reproEngineRevision=" & ReprobuildSourceRevision]

proc reproPackagePaths(workDir: string;
    configurationRoots: openArray[string] = [];
    recipeRoot = ""): SiblingPackagePaths =
  ## Replay the third-party / sibling-repo package ``--path`` switches that
  ## reprobuild's ``config.nims`` adds via ``addPackagePath`` and
  ## ``addSiblingFirstPackagePath``. (reprobuild's OWN ``libs/*/src`` tree is
  ## replayed separately by ``reproLibPathFlags``; this helper covers only the
  ## out-of-tree packages.)
  ##
  ## ONE resolver for every SDK, ``bootstrapSiblingPackagePathFlags``,
  ## anchored at the reprobuild tree the recipe compiles against: ``workDir``
  ## itself when it IS a reprobuild tree, else the external SDK.
  ##
  ## Resolving the candidate lists at the CONSUMER's root read
  ## ``libs/<family>/src`` and ``../codetracer/libs/<family>`` inside the
  ## consumer, and each family's marker decided on its own which copy it
  ## took: codetracer's older ``nim-serialization`` lacks
  ## ``serialization/case_objects.nim``, so ``serialization`` came from the
  ## SDK while ``json_serialization``, ``faststreams`` and ``stew`` came from
  ## codetracer (reprobuild-pm issue 2026-11-18-codetracer-recipe-extraction-
  ## mixes-reprobuild-serialization-with-codetracer-json-serialization).
  ##
  ## And the in-tree case used to have a resolver of its own, which took
  ## ``$<PKG>_SRC`` even when it held only the value this engine SEEDED from
  ## its own build, ahead of the sibling checkout. ``reproLibPathFlags``
  ## added the sibling for the same package, so a compile carried TWO roots
  ## of one package, and the stale one — the engine's snapshot, reasserted
  ## later on the command line — was the one Nim searched first. The gate's
  ## extract then failed against a ``shm_gset`` older than the pin even with
  ## the checkout AT the pin. One
  ## resolver gives each package exactly one root.
  if workDir.len == 0:
    return
  if workDirIsReprobuildTree(workDir):
    return bootstrapSiblingPackagePaths(workDir, workDir.parentDir,
      configurationRoots, recipeRoot)
  let sdkLibs = reprobuildExternalLibsRoot(workDir)
  if sdkLibs.len > 0:
    return bootstrapSiblingPackagePaths(sdkLibs.parentDir,
      workDir.parentDir, configurationRoots, recipeRoot)
  # No SDK found: the candidate lists resolve at ``workDir``, as they always
  # did here, so the environment and the built-in roots still apply.
  bootstrapSiblingPackagePaths(workDir, workDir.parentDir, configurationRoots,
    recipeRoot)

proc reproPackagePathFlags(workDir: string; recipePath = ""): seq[string] =
  ## `reproPackagePaths`' flags, for a compile of ``recipePath`` when there
  ## is one (its configuration's workspace, `recipeConfigurationWorkspaceRoots`).
  reproPackagePaths(workDir,
    recipeConfigurationWorkspaceRoots(recipePath),
    recipeRepositoryRoot(recipePath)).flags

type RuntimeLinkTarget* = enum
  rltWindows
  rltLinux
  rltDarwin
  rltOtherPosix

proc runtimeRpathCompilerFlags*(runtimeDirs: openArray[string];
                                target: RuntimeLinkTarget): seq[string] =
  ## Build linker flags for binaries compiled by reprobuild itself after
  ## installation. Keep this target-parameterized so a Linux test can verify
  ## Darwin argv shape: ld64 requires one LC_RPATH option per directory,
  ## whereas GNU ld accepts a colon-delimited DT_RPATH value.
  ##
  ## GNU ld applies the LAST ``--{en,dis}able-new-dtags`` on its command line
  ## to the whole output, so the ``--disable-new-dtags`` emitted here turns
  ## every search entry of the binary into a DT_RPATH, including entries
  ## other flags add. `portableReleaseRpathFlags` relies on that rule in the
  ## other direction and must therefore come after every call to this proc.
  var uniqueDirs: seq[string] = @[]
  for libDir in runtimeDirs:
    if libDir.len > 0 and libDir notin uniqueDirs:
      uniqueDirs.add(libDir)
  case target
  of rltWindows:
    discard
  of rltLinux:
    if uniqueDirs.len > 0:
      result.add("--passL:-Wl,--disable-new-dtags")
      result.add("--passL:-Wl,-rpath," & uniqueDirs.join(":"))
  of rltDarwin, rltOtherPosix:
    for libDir in uniqueDirs:
      result.add("--passL:-Wl,-rpath," & libDir)

proc hostRuntimeLinkTarget(): RuntimeLinkTarget =
  when defined(windows):
    rltWindows
  elif defined(linux):
    rltLinux
  elif defined(macosx):
    rltDarwin
  else:
    rltOtherPosix

const PortableReleaseDlopenedLibraries* = ["libclingo.so", "libzstd.so.1"]
  ## The libraries reprobuild dlopens by leaf name on Linux; the same pair
  ## `runtime_contract`'s Linux dlopen post-condition names.

proc portableReleaseRpathFlags*(clingoPrefix, releaseLibDir: string):
    seq[string] =
  ## `$ORIGIN` in the helper's RUNPATH when only the portable release can
  ## supply clingo; `stageHostDynlibsBesideBinary` copies the dlopened
  ## libraries next to the helper. Quoted because Nim splices `passL` text
  ## into a shell command line, which would otherwise expand `$ORIGIN`.
  ##
  ## The staged copy loads only where the host's glibc and libstdc++ are at
  ## least as new as the release's. The entry is therefore also the marker
  ## (`PortableReleaseHelperRunpathMarker`) by which every site that starts
  ## such a helper runs it through the release's bundled loader
  ## (`portableReleaseHelperArgv`), which loads the release's clingo on any
  ## host the release itself runs on.
  ##
  ## The trailing `--enable-new-dtags` makes the helper's whole search list a
  ## DT_RUNPATH. The loader searches a DT_RPATH BEFORE `--library-path` and a
  ## DT_RUNPATH after it (ld.so(8), "Dynamic library search order";
  ## https://man7.org/linux/man-pages/man8/ld.so.8.html). Under a DT_RPATH, a
  ## directory a Nix compiler adds (its own glibc's) outranks the release's
  ## lib directory, so the bundled loader mapped that glibc's `libc.so.6` and
  ## died on a GLIBC_PRIVATE symbol it lacks. GNU ld honours only the last
  ## dtags flag, and `runtimeRpathCompilerFlags` emits `--disable-new-dtags`,
  ## so these flags must follow every call to it: `externalHashFlags` adds
  ## them after all of its runtime directories. A helper without the marker
  ## is started directly and keeps the DT_RPATH those directories rely on.
  if clingoPrefix.len == 0 and releaseLibDir.len > 0:
    @["--passL:" & quoteShell("-Wl,-rpath," & PortableReleaseHelperRunpathMarker),
      "--passL:-Wl,--enable-new-dtags"]
  else:
    @[]

proc releaseClingoRpathFlags*(engineExe: string; target: RuntimeLinkTarget;
                              probe: proc(path: string): bool): seq[string] =
  ## The darwin counterpart of `portableReleaseRpathFlags`, for a host with no
  ## clingo prefix: a darwin release archive ships `libclingo.dylib` in
  ## `<release>/lib`, beside `<release>/bin/reprobuild`, and the engine reaches
  ## it through its own `@loader_path/../lib` LC_RPATH. The extract runner is
  ## linked later from a temporary directory outside that rpath, so its
  ## module-init dlopen of `@rpath/libclingo.dylib` failed with
  ## `could not load: @rpath/libclingo.dylib` (reprobuild#505). Recording the
  ## release's own lib directory as the runner's rpath resolves it. Unlike the
  ## Linux archive there is no bundled libc to keep out of the rpath, so the
  ## absolute directory is safe here. `probe` answers whether a path exists;
  ## it is a parameter so a test can run the darwin argv shape on any host.
  if target != rltDarwin or engineExe.len == 0:
    return @[]
  let libDir = parentDir(parentDir(engineExe)) / "lib"
  if not probe(libDir / "libclingo.dylib"):
    return @[]
  runtimeRpathCompilerFlags(@[libDir], target)

proc stagePortableReleaseLibraries*(libDir, destDir: string): seq[string]
    {.discardable.} =
  ## Copy `PortableReleaseDlopenedLibraries` from the release's ``libDir``
  ## into ``destDir``, beside a helper linked with `portableReleaseRpathFlags`.
  ## Only these leaves: the bundled libc must never sit on the helper's path.
  ## Returns the leaves staged; a failed copy is non-fatal, as on Windows,
  ## because the helper's own loader error is more specific.
  if libDir.len == 0 or destDir.len == 0:
    return @[]
  if cmpPaths(absolutePath(libDir), absolutePath(destDir)) == 0:
    return @[]
  for leaf in PortableReleaseDlopenedLibraries:
    let source = libDir / leaf
    if not fileExists(source):
      continue
    let dest = destDir / leaf
    try:
      # The provider scratch dir persists across builds; skip a current copy.
      if fileExists(dest) and getFileSize(dest) == getFileSize(source):
        result.add(leaf)
        continue
      # `copyFile` copies a symlinked source's target, so the staged file
      # stays valid when the release is later moved or removed.
      copyFile(source, dest)
      result.add(leaf)
    except CatchableError:
      discard

proc stageHostDynlibsBesideBinary*(destDir: string): seq[string]
    {.discardable.} =
  ## Windows: copy the dynlibs sitting next to the RUNNING reprobuild
  ## executable into ``destDir``, so a binary reprobuild compiled for itself
  ## into a scratch directory can load them.
  ##
  ## Every non-system library reprobuild uses on Windows is dlopen'd by leaf
  ## name (``clingo.dll``, ``libzstd.dll``, ``sqlite3_64.dll``, the OpenSSL
  ## pair) rather than linked through the import table. Win32's LoadLibrary
  ## searches the .exe's OWN directory first and PATH last — and the .exe here
  ## is not ``repro.exe`` but the helper reprobuild just compiled into a temp
  ## or scratch tree, whose directory contains no DLLs at all. So the loader
  ## falls through to PATH, and the helper starts only on hosts that happen to
  ## carry clingo there.
  ##
  ## That "happens to" is the bug this closes: ``repro_solver``'s clingo
  ## binding is resolved at MODULE INIT, before ``main``, so on a host without
  ## clingo on PATH the helper aborts with ``could not load: clingo.dll``
  ## before running a single line of its own code — which is what an installed
  ## repro looks like to a user who never provisioned a dev environment.
  ##
  ## Copying rather than prepending the app dir to the child's ``PATH`` is
  ## deliberate. Reprobuild goes out of its way NOT to leak its own library
  ## directories into the environment of the actions it runs (see the
  ## ``LD_LIBRARY_PATH`` / ``DYLD_*`` reasoning in ``externalHashFlags`` and
  ## ``repro_provider_runtime/runtime.nim``); a PATH edit would put reprobuild's
  ## OpenSSL and sqlite ahead of whatever the user's own build actions resolve,
  ## which is exactly the kind of ambient influence hermeticity forbids. A copy
  ## is scoped to the one directory that needs it.
  ##
  ## Returns the leaf names staged, so callers and tests can assert coverage.
  ## Failures to copy an individual DLL are non-fatal: the loader error the
  ## helper raises later is more specific than anything we could report here.
  when defined(windows):
    let appDir = parentDir(getAppFilename())
    if appDir.len == 0 or destDir.len == 0:
      return @[]
    # Nothing to do when the helper already lives beside the app's DLLs;
    # copyFile onto itself would truncate the source.
    if cmpPaths(absolutePath(appDir), absolutePath(destDir)) == 0:
      return @[]
    for kind, path in walkDir(appDir):
      if kind != pcFile or not path.toLowerAscii.endsWith(".dll"):
        continue
      let leaf = extractFilename(path)
      let dest = destDir / leaf
      try:
        # Skip an already-staged copy of the same size. The provider scratch
        # dir persists across builds, so re-copying ~12 MB of DLLs on every
        # provider compile would be pure overhead.
        if fileExists(extendedPath(dest)) and
           getFileSize(extendedPath(dest)) == getFileSize(extendedPath(path)):
          result.add(leaf)
          continue
        copyFile(path, dest)
        result.add(leaf)
      except CatchableError:
        discard
  elif defined(linux):
    # POSIX normally resolves these through DT_RUNPATH / LC_RPATH baked in at
    # link time (`runtimeRpathCompilerFlags`, the clingo prefix in
    # `externalHashFlags`). The portable release archive is the exception:
    # see `portableReleaseLibDir`. There the helper is linked with
    # `$ORIGIN` in its RUNPATH and the dlopened libraries are copied here.
    # The sites that start a helper run it through the bundled loader
    # instead (`portableReleaseHelperArgv`), which the copy cannot replace on
    # a host glibc older than the release's; the copy keeps a helper started
    # directly loading where the host's C and C++ runtimes are new enough.
    result = stagePortableReleaseLibraries(portableReleaseLibDir(), destDir)
  else:
    discard

proc isHostSystemLibDir(dir: string): bool =
  ## Mirror of `config.nims`'s `isHostSystemLibDir`: a directory of the HOST
  ## distribution (`/usr/lib`, `/lib64`, a Debian multiarch triple, ...), as
  ## opposed to a Nix store path or a prefix the caller named. Such a
  ## directory is used for `-L` but never baked into RPATH: RPATH outranks the
  ## loader's own defaults, so a Nix-linked binary would find the host's libc
  ## there first and die before reading the recipe.
  let d = dir.strip()
  d == "/usr" or d.startsWith("/usr/") or d == "/lib" or
    d.startsWith("/lib/") or d == "/lib64" or d.startsWith("/lib64/")

const
  SqliteLibraryNames* = ["libsqlite3.so", "libsqlite3.a"]
    ## The files that make a directory a SQLite link directory.
  HostSqliteLibDirCandidates* = [
    "/usr", "/usr/local", "/usr/lib", "/usr/lib64", "/usr/lib/x86_64-linux-gnu"]
    ## The distribution's directories, the last resort of
    ## `resolveSqliteLibDir` (which says when it reaches them).

proc resolveSqliteLibDir*(explicitLibDir, explicitPrefix, builtPrefix,
                          nixLdflags, storeRoot: string;
                          hostDirs: openArray[string] =
                            HostSqliteLibDirCandidates): string =
  ## The directory the provider / interface-extract link takes SQLite from,
  ## or "" when none is found. Every input is a parameter — production passes
  ## `SQLITE_LIBDIR`, `SQLITE_PREFIX`, the build-time `SQLITE_PREFIX` baked into
  ## `BuiltLibraryPrefixes`, `NIX_LDFLAGS` and `/nix/store` — so the order can
  ## be tested against a store-shaped directory.
  ##
  ## Order, first hit wins:
  ##
  ## 1. `explicitLibDir` / `explicitPrefix`: a caller who names a SQLite owns
  ##    that choice, so it is taken without an architecture check.
  ## 2. `builtPrefix`: the SQLite the shell that built `repro` exported, and
  ##    the one `repro` itself links. It is checked for existence only, so a
  ##    relocated binary whose baked store path is absent falls through.
  ## 3. `nixLdflags`: the `-L` inputs of the active Nix shell, as in
  ##    `config.nims`.
  ## 4. The store glob over `storeRoot`, filtered by host architecture.
  ## 5. `hostDirs`, only when there is no store at `storeRoot`, or when the
  ##    store holds no SQLite (`config.nims` falls through the same way).
  ##
  ## Steps 2 and 3 come before the glob because the glob's "first sorted
  ## match" is arbitrary with respect to glibc: a store holds SQLite builds
  ## from several nixpkgs revisions, and the first one can need a newer glibc
  ## than the toolchain links against. That failed every provider link on a
  ## host with `undefined reference to 'sinh@GLIBC_2.44'`. The provider edge
  ## runs with an allowlisted environment, so step 1 is usually empty there
  ## and, before step 2 existed, the glob decided.
  let explicit = firstExistingLibDir([explicitLibDir, explicitPrefix],
    SqliteLibraryNames)
  if explicit.len > 0:
    return explicit
  let built = firstExistingLibDir([builtPrefix], SqliteLibraryNames)
  if built.len > 0:
    return built
  if dirExists(extendedPath(storeRoot)):
    let shellChoice = nixLdflagsLibDirIn(nixLdflags, SqliteLibraryNames)
    if shellChoice.len > 0:
      return shellChoice
    let stored = nixLibDirIn(storeRoot, "*-sqlite-*", SqliteLibraryNames)
    if stored.len > 0:
      return stored
  firstExistingLibDir(hostDirs, SqliteLibraryNames)

proc topLevelModuleNames(root: string): HashSet[string] =
  ## The names a `--path:` root contributes to Nim's module namespace: each
  ## `<name>.nim` directly under it, and each directory directly under it (a
  ## package's modules, `import name/module`). Nim resolves `import x` and
  ## `import x/y` by searching each root for `x.nim` or `x/` in turn
  ## (https://nim-lang.org/docs/manual.html#modules-module-names-in-imports).
  result = initHashSet[string]()
  if root.len == 0 or not dirExists(extendedPath(root)):
    return
  for kind, path in walkDir(extendedPath(root)):
    let name = path.extractFilename
    if name.len == 0 or name.startsWith("."):
      continue
    case kind
    of pcFile, pcLinkToFile:
      if name.endsWith(".nim"):
        result.incl(name[0 ..< name.len - ".nim".len])
    of pcDir, pcLinkToDir:
      result.incl(name)

proc providesAnyModule(root: string; names: HashSet[string]): bool =
  ## Whether the `--path:` root ``root`` contributes any of ``names`` to
  ## Nim's module namespace: `<name>.nim` or `<name>/` directly under it,
  ## the two shapes `topLevelModuleNames` reports.
  ##
  ## WHY PROBES AND NOT A LISTING. This runs inside the monitored provider
  ## compile (`repro internal compile-provider`), so whatever it touches is
  ## an input of that edge. Listing ``root`` keyed the compile on every entry
  ## of the directory, and a package root is often a working tree the build
  ## writes into: codetracer's `src/` is the `ct_incremental_adapter` root of
  ## every recipe compiled against a sibling reprobuild checkout, and
  ## codetracer's own build creates `src/build-debug-repro/`. The first
  ## re-run of a fresh checkout then compiled the provider again on both
  ## edges (measured 2026-11-26: the records of both edges differed in the
  ## listing of `codetracer/src` and nothing else once `repro.paths` was out
  ## of the compile). The answer depends only on whether these names exist
  ## there, so probing exactly them records exactly that.
  ##
  ## Names are probed in sorted order, so the probe sequence is a function of
  ## the names and the directory, not of the set's iteration order.
  if root.len == 0 or not dirExists(extendedPath(root)):
    return false
  var sorted = toSeq(names)
  sorted.sort(system.cmp[string])
  for name in sorted:
    if name.len == 0 or name.startsWith("."):
      continue
    if fileExists(extendedPath(root / (name & ".nim"))) or
        dirExists(extendedPath(root / name)):
      return true
  false

proc protectSdkCompilePaths(command: var seq[string]; workDir, moduleArg: string;
                            packageFlags: openArray[string];
                            configurationRoots: openArray[string] = [];
                            recipeRoot = "") =
  ## Recipe/configuration paths remain usable, but may not replace the SDK's
  ## selected libraries or their bootstrap dependencies. Do not promote a
  ## consumer's other auto-discovered/declared package roots with the SDK.
  ##
  ## A package the SDK vendors under its own `libs/` always resolves to the
  ## SDK's copy in an SDK-internal compile. A root outside the SDK's own
  ## library roots that provides a module name one of them also provides (an
  ## explicit `*_SRC` override, a sibling checkout's copy, a declared or
  ## producer package root such as codetracer's `libs/nim-json-serialization`)
  ## is therefore never reasserted: it stays on the search path where the
  ## command put it, behind the SDK's reasserted roots, so the SDK's copy wins
  ## whenever both are present, and every member of a vendored library family
  ## (faststreams, stew, the serialization family) comes from the one tree the
  ## SDK was written against. Reasserting such a root put it AHEAD of the SDK's
  ## copy and paired two releases of one family in a single compile
  ## (reprobuild-pm issue 2026-11-18-codetracer-recipe-extraction-mixes-
  ## reprobuild-serialization-with-codetracer-json-serialization, option 2).
  ## A root providing no SDK-vendored name is reasserted as before.
  let sdkLibs =
    if workDirIsReprobuildTree(workDir): workDir / "libs"
    else: reprobuildExternalLibsRoot(workDir)
  var protectedFlags = initHashSet[string]()
  var sdkRootFlags = initHashSet[string]()
  var sdkModules = initHashSet[string]()
  if sdkLibs.len > 0:
    var roots: seq[string]
    walkLibSrcPathsInto(sdkLibs, roots)
    for root in roots:
      protectedFlags.incl("--path:" & root)
      sdkRootFlags.incl("--path:" & root)
      for name in topLevelModuleNames(root):
        sdkModules.incl(name)
    for flag in bootstrapSiblingPackagePathFlags(sdkLibs.parentDir,
        workDir.parentDir, configurationRoots, recipeRoot):
      if flag.startsWith("--path:"): protectedFlags.incl(flag)
  for flag in packageFlags:
    if flag.startsWith("--path:"): protectedFlags.incl(flag)
  # Option 2: an override of an SDK-vendored package is not promoted.
  var overrides: seq[string]
  for flag in protectedFlags:
    if flag notin sdkRootFlags and
        providesAnyModule(flag["--path:".len .. ^1], sdkModules):
      overrides.add(flag)
  for flag in overrides:
    protectedFlags.excl(flag)
  var selected: seq[string]
  var remaining: seq[string]
  var beforeModule = true
  for arg in command:
    if arg == moduleArg: beforeModule = false
    if beforeModule and arg in protectedFlags:
      if arg notin selected: selected.add(arg)
    else:
      remaining.add(arg)
  if selected.len == 0:
    return
  # Nim parses CLI paths before configuration and then again afterwards;
  # duplicate roots do not move. Reset only these selected SDK roots before
  # re-adding them last. All non-SDK options/paths and their order are intact.
  var priority: seq[string]
  for flag in selected:
    priority.add("--excludePath:" & flag["--path:".len .. ^1])
  priority.add(selected)
  let moduleAt = remaining.find(moduleArg)
  doAssert moduleAt >= 0
  remaining.insert(priority, moduleAt)
  command = remaining

proc applyRecipeConfigurationSearchPaths*(command: var seq[string];
    workDir, moduleArg: string; recipeConfigFlags: openArray[string];
    packagePaths: SiblingPackagePaths;
    configurationRoots: openArray[string] = []; recipeRoot = "") =
  ## The last step of an interface extraction's search path: the recipe's
  ## own configuration's `--path`s (`recipeConfigSearchPathFlags`) go in
  ## before ``moduleArg``, every `--path` into a sibling checkout the
  ## resolver displaced is dropped (`dropDisplacedSiblingPaths`), and the
  ## SDK's selected roots are reasserted (`protectSdkCompilePaths`). After
  ## it, each package the resolver decided has exactly one root on the
  ## command: the one in ``packagePaths``.
  if recipeConfigFlags.len > 0:
    let runnerAt = command.find(moduleArg)
    command.insert(recipeConfigFlags, runnerAt)
  dropDisplacedSiblingPaths(command, moduleArg, packagePaths.displaced)
  # ``configurationRoots`` and ``recipeRoot``: those ``packagePaths`` was
  # resolved with.
  protectSdkCompilePaths(command, workDir, moduleArg, packagePaths.flags,
    configurationRoots, recipeRoot)

const OpensslLibraryNames = ["libssl.dylib", "libssl.3.dylib", "libssl.so",
  "libssl.so.3"]

proc resolveOpensslLibDir*(builtDir: string;
                           storeScan: proc (): string {.closure.}): string =
  ## The OpenSSL library directory a recipe compile links against, first
  ## found of: the caller's `OPENSSL_LIBDIR` / `OPENSSL_PREFIX`; the link
  ## inputs of `NIX_LDFLAGS`; an installed package's
  ## `REPROBUILD_RUNTIME_LIBRARY_PATH`; `builtDir`, the OpenSSL of the shell
  ## that built this `repro` (`builtLibraryPrefix("OPENSSL_LIBDIR")`); the
  ## Homebrew prefixes; and last `storeScan`, the first OpenSSL of the Nix
  ## store.
  ##
  ## `builtDir` comes before the store scan because the provider compile's
  ## allowlisted environment carries none of the caller's OpenSSL variables,
  ## so a checkout-built engine otherwise reached the scan inside the edge:
  ## its answer depends on what the host's store holds, and its listing of
  ## `/nix/store` is an observation of every entry there, so the edge's
  ## record was bound to that host and could never be shared
  ## (Edge-Derived-Identities.md §7.2 step 2). `builtDir` is checked for
  ## existence only, so a relocated binary whose baked path is absent falls
  ## through. Both are parameters so a test can give the scan an answer the
  ## host's store does not decide.
  var dir = firstExistingLibDir(
    [getEnv("OPENSSL_LIBDIR"), getEnv("OPENSSL_PREFIX")], OpensslLibraryNames)
  if dir.len == 0:
    dir = nixLdflagsLibDir(OpensslLibraryNames)
  if dir.len == 0:
    for runtimeDir in getEnv("REPROBUILD_RUNTIME_LIBRARY_PATH").split(PathSep):
      if runtimeDir.len > 0:
        dir = firstExistingLibDir([runtimeDir], OpensslLibraryNames,
          hostArchOnly = true)
        if dir.len > 0:
          break
  if dir.len == 0 and builtDir.len > 0:
    dir = firstExistingLibDir([builtDir], OpensslLibraryNames)
  if dir.len == 0:
    dir = firstExistingLibDir(
      ["/opt/homebrew/opt/openssl@3", "/opt/homebrew/opt/openssl",
       "/usr/local/opt/openssl@3", "/usr/local/opt/openssl"],
      OpensslLibraryNames, hostArchOnly = true)
  if dir.len == 0:
    dir = storeScan()
  dir

proc externalHashFlags(workDir = ""): seq[string] =
  # Generated helpers live outside config.nims. Replay its default portable
  # hash policy on every host: a release carries these sources, whereas its
  # consumer need not have hash-library development packages installed.
  result.add(runtimeRpathCompilerFlags(
    getEnv("REPROBUILD_RUNTIME_LIBRARY_PATH").split(PathSep),
    hostRuntimeLinkTarget()))
  let useSystem = getEnv("REPROBUILD_USE_SYSTEM_HASH_LIBS").toLowerAscii() in
    ["1", "true", "yes", "on"]
  let blake3Inc = workDir / "libs/blake3/src/blake3/vendor"
  let xxhashInc = workDir / "libs/xxh3/src/xxh3/vendor"
  let vendored = not useSystem and workDir.len > 0 and
    fileExists(extendedPath(blake3Inc / "blake3.h")) and
    fileExists(extendedPath(blake3Inc / "blake3.c")) and
    fileExists(extendedPath(xxhashInc / "xxhash.h")) and
    fileExists(extendedPath(xxhashInc / "xxhash.c"))
  if vendored or defined(windows):
    # Nim splices passC text into the compiler command verbatim. Preserve a
    # relocated source root containing spaces as one include argument.
    if workDir.len > 0:
      if fileExists(extendedPath(blake3Inc / "blake3.h")):
        result.add("--passC:-I" & quoteShell(blake3Inc))
      if fileExists(extendedPath(xxhashInc / "xxhash.h")):
        result.add("--passC:-I" & quoteShell(xxhashInc))
    if vendored:
      result.add("--define:reproVendoredHash")
      result.add("--passC:-DREPRO_VENDORED_HASH")
  when defined(windows):
    return

  if not vendored:
    let blake3Prefix = block:
      let direct = firstExistingPrefix(
        [getEnv("BLAKE3_PREFIX"), builtLibraryPrefix("BLAKE3_PREFIX"), "/opt/homebrew/opt/blake3",
          "/usr/local/opt/blake3"],
        "include/blake3.h",
        ["libblake3.dylib", "libblake3.so", "libblake3.a"])
      if direct.len > 0:
        direct
      else:
        nixPrefix("*-libblake3-*", "include/blake3.h",
          ["libblake3.dylib", "libblake3.so", "libblake3.a"])
    if blake3Prefix.len > 0:
      result.add("--passC:-I" & (blake3Prefix / "include"))
      let libDir = firstExistingPrefixLibDir(blake3Prefix,
        ["libblake3.dylib", "libblake3.so", "libblake3.a"])
      result.add("--passL:-L" & libDir)
      # The source bootstrap has no installed wrapper to supply runtime paths.
      # The generated runner must find the same library it linked against.
      result.add(runtimeRpathCompilerFlags(@[libDir], hostRuntimeLinkTarget()))
      result.add("--passL:-lblake3")

    let xxhashPrefix = block:
      let direct = firstExistingPrefix(
        [getEnv("XXHASH_PREFIX"), builtLibraryPrefix("XXHASH_PREFIX"), "/opt/homebrew/opt/xxhash",
          "/usr/local/opt/xxhash"],
        "include/xxhash.h",
        ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])
      if direct.len > 0:
        direct
      else:
        nixPrefix("*-xxHash-*", "include/xxhash.h",
          ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])
    if xxhashPrefix.len > 0:
      result.add("--passC:-I" & (xxhashPrefix / "include"))
      let libDir = firstExistingPrefixLibDir(xxhashPrefix,
        ["libxxhash.dylib", "libxxhash.so", "libxxhash.a"])
      result.add("--passL:-L" & libDir)
      # The source bootstrap has no installed wrapper to supply runtime paths.
      # The generated runner must find the same library it linked against.
      result.add(runtimeRpathCompilerFlags(@[libDir], hostRuntimeLinkTarget()))
      result.add("--passL:-lxxhash")

  # OpenSSL: a recipe may load it at module init (`std/net` under `-d:ssl`,
  # or a direct `loadLib`) even when the host recipe declares no ssl link
  # flags, and Nim's OpenSSL wrapper `dlopen`s it rather than linking it. The
  # helpers run in a scrubbed environment and a source-built repro has no
  # installed wrapper publishing `REPROBUILD_RUNTIME_LIBRARY_PATH`, so without
  # a baked search path the helper died with `could not load: libcrypto…` —
  # Distribution-And-Packaging §5 requires the runtime closure to include
  # OpenSSL. Only the RPATH is added: there is nothing to link, and `-lssl`
  # stays the business of the edges that declare `-d:ssl`.
  #
  # Resolution mirrors `config.nims`'s OpenSSL block, in its order: an
  # explicit OPENSSL_LIBDIR / OPENSSL_PREFIX (the flake dev shell sets the
  # former to its own target OpenSSL); the dev shell's own `-L` link inputs;
  # the Homebrew prefixes; and last the store glob. The last two are
  # filtered by target architecture — `/usr/local` on Apple Silicon is
  # commonly an x86-64 Homebrew, and the store holds every architecture the
  # host has ever built for.
  #
  # One step comes before the Homebrew prefixes and the glob, which
  # `config.nims` (a checkout build) has no use for: the runtime library
  # directories an installed package publishes
  # (`REPROBUILD_RUNTIME_LIBRARY_PATH`, which carries the package's own
  # OpenSSL). The glob answers with the first matching store path of
  # whatever this host happens to have realized, so it made this flag, and
  # with it the key of every recipe compile, a function of the host's store:
  # the same package, the same recipe and the same compiler selection on a
  # machine whose store held another OpenSSL (one restored from a bundle,
  # say) keyed every provider compile and interface extraction differently
  # and rebuilt them. The package's own directory is the same on every host
  # that runs the package.
  #
  # Then the OpenSSL of the shell that built this `repro`
  # (`BuiltLibraryPrefixes`), as for BLAKE3, xxHash, clingo and SQLite: the
  # provider compile's allowlisted environment carries no OpenSSL variable,
  # so a checkout-built engine otherwise reached the store scan inside the
  # edge, whose listing of `/nix/store` bound the edge's record to the host.
  let opensslLibDir = resolveOpensslLibDir(builtLibraryPrefix("OPENSSL_LIBDIR"),
    proc (): string = nixLibDir("*-openssl-*", OpensslLibraryNames))
  # A host distribution directory is not written into RPATH, for the reason
  # given at the SQLite block below: the host loader already searches it, and
  # an RPATH entry for it would let a Nix-linked helper load the host's libc.
  if opensslLibDir.len > 0 and not isHostSystemLibDir(opensslLibDir):
    result.add(runtimeRpathCompilerFlags(@[opensslLibDir], hostRuntimeLinkTarget()))

  # repro's own ASP solver (repro_solver) dlopens libclingo at module-init
  # time through a ``{.dynlib.}`` const. When repro runs as a CLI against an
  # arbitrary project, the extract_runner links repro's DSL (which pulls in
  # the solver), so the runner must resolve libclingo at runtime regardless
  # of whether the *host project's* environment provisions it. Replay
  # clingo's lib dir the same way blake3/xxhash are replayed so the runner
  # is self-contained instead of depending on the caller's NIX_LDFLAGS /
  # dyld search path. clingo is dlopened, not linked, so no ``-lclingo`` and
  # no ``-I`` (the bindings are header-free); the ``-L`` search dir plus an
  # ``-rpath`` are both required — on macOS ``-L`` alone does not let the
  # baked dlopen find the library (verified), the rpath is what resolves it.
  let clingoPrefix = block:
    let direct = firstExistingPrefix(
      [getEnv("CLINGO_PREFIX"), builtLibraryPrefix("CLINGO_PREFIX"), "/opt/homebrew/opt/clingo",
        "/usr/local/opt/clingo"],
      "include/clingo.h",
      ["libclingo.dylib", "libclingo.so"])
    if direct.len > 0:
      direct
    else:
      nixPrefix("*-clingo-*", "include/clingo.h",
        ["libclingo.dylib", "libclingo.so"])
  if clingoPrefix.len > 0:
    result.add("--passL:-L" & (clingoPrefix / "lib"))
    result.add("--passL:-Wl,-rpath," & (clingoPrefix / "lib"))
  # Installed from the portable release archive, with no clingo prefix on
  # the host: see `portableReleaseLibDir`. These flags must stay after every
  # `runtimeRpathCompilerFlags` call above: their `--enable-new-dtags` has to
  # be the last dtags flag (see `portableReleaseRpathFlags`).
  when defined(linux):
    if clingoPrefix.len == 0:
      result.add(portableReleaseRpathFlags(clingoPrefix,
        portableReleaseLibDir()))
  # The darwin release archive's own libclingo.dylib, with no clingo prefix on
  # the host: see `releaseClingoRpathFlags`.
  if clingoPrefix.len == 0:
    result.add(releaseClingoRpathFlags(getAppFilename(),
      hostRuntimeLinkTarget(),
      proc(path: string): bool = fileExists(extendedPath(path))))

  # sqlite: `config.nims`'s non-Windows/non-macOS block links `-lsqlite3`
  # (pulled in transitively by the cas / lock store deps that
  # `repro_project_dsl` drags in) and adds the resolving `-L` + `-rpath`.
  # The provider-compile / interface-extract edge emits the `-lsqlite3`
  # via those transitive deps but, before this block, added no `-L`, so the
  # link failed with `ld: cannot find -lsqlite3` (RP5c1). The Windows branch
  # above has already returned; guard only macOS, which ships libsqlite3 in
  # the SDK and needs no explicit `-L` (matching config.nims's
  # `when not defined(windows) and not defined(macosx)`).
  #
  # The resolution order is `resolveSqliteLibDir`'s, which documents it. It is
  # `config.nims`'s order with one step added: this edge runs with an
  # allowlisted environment, so the dev shell's SQLITE_PREFIX is not visible
  # here, and the prefix baked in when `repro` was built stands in for it
  # ahead of the store glob. Without it the glob picked a SQLite built against
  # a newer glibc than the toolchain's.
  #
  # The RPATH rule: a HOST directory is used for `-L` but never written into
  # RPATH. A `/usr/lib` RPATH made a Nix-linked provider load the host's libc
  # under Nix's loader and die with SIGSEGV before reading the recipe.
  # Leaving it out here is not sufficient on its own: Nix's ld-wrapper writes
  # an RPATH entry for any `-L` directory, including the ones the C driver
  # adds, unless `NIX_STORE` tells it which are outside the store, which is
  # why `providerCompileLaunchEnv` declares it.
  when not defined(macosx):
    let sqliteLibDir = resolveSqliteLibDir(getEnv("SQLITE_LIBDIR"),
      getEnv("SQLITE_PREFIX"), builtLibraryPrefix("SQLITE_PREFIX"),
      getEnv("NIX_LDFLAGS"), "/nix/store")
    if sqliteLibDir.len > 0:
      result.add("--passL:-L" & sqliteLibDir)
      if not isHostSystemLibDir(sqliteLibDir):
        result.add("--passL:-Wl,-rpath," & sqliteLibDir)

proc consumerCompilePathFlags*(workDir = getCurrentDir();
                               recipePath = ""): seq[string] =
  ## ``--path:`` / ``--passC:`` / ``--passL:`` flags a downstream module
  ## must be compiled with when it ``import``s ``repro_project_dsl`` (or a
  ## generated interface stub, which itself ``import``s the DSL umbrella)
  ## from OUTSIDE the reprobuild source tree.
  ##
  ## The DSL umbrella takes hard dependencies on reprobuild's own
  ## libraries (``repro_binary_cache_client``, ``repro_binary_cache_server``,
  ## ``repro_core`` …) plus out-of-tree packages (``nimcrypto`` …). In a
  ## normal in-tree compile reprobuild's ``config.nims`` registers all of
  ## those on ``--path``; a consumer compiled in a scratch directory never
  ## loads that ``config.nims``, so the flags have to be replayed
  ## explicitly. This is the same flag set the interface-extraction and
  ## provider-compile commands assemble (see ``interfaceExtractionCommand``
  ## / ``providerCompileCommand``), exposed publicly so the engine-side
  ## consumer compile and the integration tests share one authoritative
  ## source of truth instead of hand-maintaining a parallel ``--path``
  ## list.
  ##
  ## ``recipePath``: the recipe module being compiled, when there is one.
  ## Its declared packages (``uses "<name>"``) then join the path exactly as
  ## they do for the engine's own compiles of it (``recipeLibPathFlags``).
  result.add(recipeLibPathFlags(workDir, recipePath))
  result.add(reproPackagePathFlags(workDir, recipePath))
  result.add(externalHashFlags(workDir))

proc fnvHex64(parts: openArray[string]): string =
  ## FNV-1a 64-bit hex digest of the concatenation of `parts` (with a NUL
  ## separator between parts so prefix collisions are impossible). Rendered
  ## inline to avoid pulling in a specific `toHex`.
  var h = 0xcbf29ce484222325'u64
  for i, part in parts:
    if i > 0:
      h = (h xor 0'u64) * 0x100000001b3'u64
    for ch in part:
      h = (h xor uint64(ord(ch))) * 0x100000001b3'u64
  const hexDigits = "0123456789abcdef"
  result = newString(16)
  for i in 0 ..< 16:
    result[15 - i] = hexDigits[int((h shr (uint64(i) * 4)) and 0xF'u64)]

proc providerNimcacheKey(outputBinaryPath: string): string =
  ## Per-output-binary nimcache key (FNV-1a of absolute output path).
  ## Retained for opt-in isolation via `REPRO_PROVIDER_NIMCACHE_MODE=per-binary`.
  fnvHex64([absolutePath(outputBinaryPath)])

const
  ProviderVariantEnv* = "REPRO_VARIANTS"
    ## The active variant assignments (`--variant` / `--release` write this).
    ## Read by `activeVariantSignature` as the VARIANT component of a
    ## tool-owned cache's identity.
  ProviderParallelBuildEnv* = "REPRO_PROVIDER_PARALLEL_BUILD"
  ProviderParallelBuildMax* = 64
  ProviderCompileEnvironmentPassthrough* = @[
    "REPRO_NIM_COMPILER",
    "REPRO_BOOTSTRAP_CC",
    "REPRO_BOOTSTRAP_SDKROOT",
    "CC",
    "REPRO_PROVIDER_NIMCACHE_MODE",
    ProviderParallelBuildEnv] &
    @ScratchLocationEnvNames &
    @[LockedCatalogEnv, StoreRootEnvVarName]
    ## Environment values already represented by the provider compile command
    ## or affecting scratch placement only. The command-derived action key
    ## carries the compiler, C toolchain, and parallelism; the remaining names
    ## only choose disposable nimcache/temp locations. Keying monitored cache
    ## evidence on their per-process values would make every new `repro`
    ## invocation miss an otherwise unchanged provider compile.
    ## `ScratchLocationEnvNames` (`repro_core/scratch_env`) is the temp-
    ## directory list the profile compile and `nim.c` share with this one.
    ## `LockedCatalogEnv`: its revision is in both edges' identity
    ## (`catalogSelectionIdentity`), its paths are the recipe's own location.
    ## `REPRO_STORE_ROOT`: where that same revision is realised on this host
    ## (Cross-Repo-Source-Consumption.md §5.2.1); the revision, not the
    ## location, is what the compile depends on.

proc activeVariantSignature*(): string =
  ## Canonical (sorted, de-duplicated) form of the active variant
  ## assignments from ``REPRO_VARIANTS``. This is the VARIANT component of
  ## a tool-owned cache identity (Tool-Owned-Caches.md, "Identity").
  ##
  ## The spec asks for the variant to be "derived from the selections the
  ## edge depends on, never from the whole solved set". Reprobuild has no
  ## per-edge variant identity engine-side today -- ``WaveExpansion``
  ## deliberately over-approximates -- so there is nothing narrower to read.
  ## NAMED CHOICE: we take the coarsest sound thing available, the WHOLE
  ## active assignment set, which over-approximates the per-edge selection.
  ## Over-isolation costs one cold nimcache per variant set and nothing
  ## else; under-isolation would let a ``buildType=release`` compile
  ## overwrite a ``buildType=debug`` one in the same position slot. The
  ## precedent is ``providerGraphStoreRoot``'s ``variants-<slug>``
  ## directories, which isolate the provider-graph snapshot store on the
  ## same value for the same reason. A name assigned more than once counts
  ## once, with its LAST value (``repro_core/variant_assignments``), so
  ## ``--release --debug`` and ``--debug --release`` key different builds.
  let raw = getEnv(ProviderVariantEnv)
  if raw.len == 0:
    return ""
  canonicalVariantAssignmentsOf(raw)

const
  ProviderCacheName* = "nim.c/nimcache@provider"
    ## DECLARED CACHE of the provider compile's ``--nimcache``.
  InterfaceCacheName* = "nim.c/nimcache@interface"
    ## DECLARED CACHE of the interface extractor's ``--nimcache``. A tool
    ## declaring two caches has two identities and they never converge
    ## (Tool-Owned-Caches.md, "Identity"), so the name is part of the key
    ## rather than being left to the two callers' differing path roots.

proc positionKeyedNimcacheKey*(declaredCache, producingProject,
                               workDir: string;
                               hostFlags, libFlags: openArray[string];
                               compileFlags: openArray[string] = []): string =
  ## POSITION-KEYED nimcache identity: producing project x declared cache x
  ## variant (Tool-Owned-Caches.md, "Identity").
  ##
  ## WHY POSITION-KEYED, AND WHY THIS IS NOT A TUNING KNOB. Nim mangles a
  ## module's nimcache entry name relative to the MAIN MODULE's directory,
  ## and names the link manifest from the output basename. Both are
  ## invariant across reprobuild's recipes: every recipe's own project
  ## definition is a file called ``repro.nim``, so each one claims the
  ## single slot ``@mrepro.nim.c``, and every provider links through the
  ## single slot ``project-provider.json``. Measured on a real shared
  ## directory: 402 key dirs, 390 holding exactly one link manifest, always
  ## that same name. The sharers of the old single directory were therefore
  ## DIFFERENT POSITIONS overwriting one another -- the definition of a
  ## position-keyed cache, which the spec says MUST be isolated per edge.
  ##
  ## PRODUCING PROJECT is ``producingProject``: the recipe's ``repro.nim``
  ## SOURCE path, not the provider binary compiled from it. The spec is
  ## explicit that the binary is a build artefact whose location the engine
  ## chooses and may change without the project changing, while the source
  ## file is what a user edits, moves, and checks out twice. It is a
  ## host-side fact known before any action runs, and it is NOT
  ## canonicalised: two checkouts of one project are distinct producers and
  ## must not share a position-keyed cache.
  ##
  ## NICKNAME is degenerate at M0 and therefore absent. The spec's nickname
  ## exists to separate several edges that share one producing project; on
  ## this path there is exactly one provider-compile edge and one
  ## extraction edge per ``repro.nim``, and ``declaredCache`` already
  ## separates those two. The ``CacheDir``/``cacheNickname`` declaration
  ## surface is out of scope for M0.
  ##
  ## WHAT IS DELIBERATELY ABSENT:
  ##
  ## * No SESSION TOKEN. The old key mixed the root ``repro`` pid so that
  ##   two concurrent sessions could not collide inside the one shared
  ##   directory. Correct position scoping removes the collision it was
  ##   dodging, and the token cost every invocation a cold start.
  ## * No CONTENT. The old key mixed ``reproLibSourceFingerprint``, a
  ##   digest of every reprobuild ``.nim``/``.nims``. The spec forbids it
  ##   ("an identity that moves when a source file changes yields an empty
  ##   directory on every rebuild, which is the condition the cache exists
  ##   to prevent"), and it is not load-bearing here: Nim's own per-module
  ##   ``.sha1`` already invalidates a changed ``.nim`` inside the cache,
  ##   so the fingerprint's discriminating power is a strict SUBSET of the
  ##   mechanism it was guarding. The C HEADER closure was the one hole this
  ##   fingerprint never covered (it walks only ``.nim``/``.nims``); the
  ##   pinned compiler now covers it with per-object ``-MD -MF`` depfiles, so
  ##   no key component and no compile flag has to stand in for it. See
  ##   ``boundedNimCompileCommand``. The artifact-level freshness
  ##   guard that actually prevents harness<->binary skew is unchanged and
  ##   lives elsewhere: ``interfaceExtractionContext`` still folds
  ##   ``reproLibSourceFingerprint`` into ``interfaceExtractionFingerprint``.
  ##
  ## WHAT REMAINS: the toolchain, the library set and the COMPILE
  ## CONFIGURATION. A nimcache holds objects produced by one Nim + one host
  ## C compiler against one ``--path`` set under one set of ``--define``s and
  ## code-generation options; mixing them in one directory is unsound
  ## independently of position. ``compileFlags`` carries every compile option
  ## of the command (see ``nimcacheKeyedCompileFlags``: the whole flag list
  ## minus the location-only ``--out:`` / ``--nimcache:`` and the module
  ## argument). Without it one recipe compiled as a plain provider and as a
  ## ``-d:useNimRtl -d:reproNimRtlShared`` library shared one directory, and
  ## Nim reused C generated under the other configuration (clang: "incomplete
  ## definition of type 'Exception'" in ``@pjson.nim.c``). These are flag
  ## strings, not content, so they are stable across edits and identical for
  ## identical configurations.
  ##
  ## SCOPE (Compiles-Are-Normal-Edges.md): this selects a SCRATCH DIRECTORY
  ## for Nim's own incremental cache. It is NOT the cache key of any
  ## artifact. The provider compile that uses it (the interface extraction
  ## keys its own by configuration, `interfaceNimcacheConfigKey`) runs as a
  ## monitored build edge, so what it produces is addressed by the engine's
  ## action key over the observed argv, inputs and reads. Do not grow this
  ## into an input enumeration.
  var parts = @[declaredCache,
                "project=" & absolutePath(producingProject),
                "variant=" & activeVariantSignature(),
                nimCompilerPath(),
                absolutePath(workDir)]
  for f in hostFlags:
    parts.add(f)
  for f in libFlags:
    parts.add(f)
  if compileFlags.len > 0:
    # Domain-separated so a compile flag is never read as a library flag.
    parts.add("compile-flags")
    for f in compileFlags:
      parts.add(f)
  fnvHex64(parts)

proc nimcacheKeyedCompileFlags*(command: openArray[string];
                                moduleArg: string): seq[string] =
  ## The options of a ``nim c`` command that select the C it generates:
  ## everything after the compiler and its subcommand, minus the
  ## location-only ``--out:`` / ``--nimcache:`` and the module argument
  ## (which ``positionKeyedNimcacheKey`` already keys as the producing
  ## project). ``--parallelBuild:`` and ``--listCmd`` only schedule or echo
  ## the C compiles, so they stay out: an environment tuning knob must not
  ## cost a cold cache.
  for i in 2 ..< command.len:
    let arg = command[i]
    if arg.startsWith("--out:") or arg.startsWith("--nimcache:") or
        arg.startsWith("--parallelBuild:") or arg == "--listCmd" or
        arg == moduleArg:
      continue
    result.add(arg)

proc providerNimcacheMode(): string =
  let mode = getEnv("REPRO_PROVIDER_NIMCACHE_MODE")
  if mode.len == 0: "shared" else: mode.toLowerAscii()

proc providerParallelBuildCount(): int =
  let raw = getEnv(ProviderParallelBuildEnv).strip()
  if raw.len == 0:
    return 1
  try:
    result = parseInt(raw)
  except ValueError:
    raise newException(ValueError,
      ProviderParallelBuildEnv & " must be an integer between 1 and " &
      $ProviderParallelBuildMax & "; got: " & raw)
  if result < 1 or result > ProviderParallelBuildMax:
    raise newException(ValueError,
      ProviderParallelBuildEnv & " must be between 1 and " &
      $ProviderParallelBuildMax & "; got: " & raw)

proc boundedNimCompileCommand*(): seq[string] =
  ## Provider and interface-runner compiles are nested build-engine work. Keep
  ## their host-C waves under the same validated bound so either path cannot
  ## independently exhaust a constrained builder.
  ##
  ## NO ``--forceBuild:on``. The flag used to be here, and the justification
  ## was Nim's HEADER BLINDNESS: the ``.sha1`` freshness check beside each
  ## cached C object covered the ``.nim`` module that generated it but not the
  ## C headers that object ``#include``s, so an edited header left a stale
  ## ``.o`` that Nim would happily relink. Forcing the backend was the only
  ## sound response available to a caller.
  ##
  ## THAT IS NO LONGER TRUE. The pinned compiler emits a depfile for every
  ## cached C object and reads it back before reusing that object, so the
  ## object's whole header closure is part of its freshness decision. It is
  ## fail-closed: a missing, unreadable or INCOMPLETE depfile recompiles.
  ##
  ## Completeness is decided by the FILE, not by a correlate of it. The
  ## compiler writes to ``<obj>.d.tmp``, having first removed ``<obj>.d``, and
  ## on exit code 0 appends a ``# nim-depfile-complete`` line and renames the
  ## temporary into place; the reader requires that line to be last. So every
  ## intermediate state -- including whatever an interrupted build leaves --
  ## reads as "header closure unknown", and a fresh ``.o`` can never sit beside
  ## a previous run's ``.d``.
  ##
  ## An earlier revision of this mechanism gated reuse on ``mtime(.o) >=
  ## mtime(.d)`` instead, reasoning that a C compiler writes the depfile during
  ## preprocessing and the object after. WHICH OF THE TWO LANDS FIRST IS A
  ## PROPERTY OF THE TOOLCHAIN, NOT A RULE: gcc hands off to a separate
  ## assembler so the ``.d`` finishes first, but clang assembles in-process and
  ## writes the object first. THIS REPOSITORY COMPILES THROUGH CLANG on every
  ## host where ``cc`` is clang (the Nix dev shell here is one), so that guard
  ## rejected sound objects, the rejection recompiled them, and the recompile
  ## recreated the inversion -- permanently, with a different losing set each
  ## run.
  ##
  ## Measured on this recipe, 118 C objects, the SAME compiler revision and the
  ## same sources, changing only ``$CC``:
  ##
  ##   clang 21.1.8   78/118 inverted   warm rebuilds 78, 42, 25, 12, 7, 5
  ##   gcc 15.2.0      0/118 inverted   warm rebuilds  0,  0,  0,  0
  ##
  ## Under the pinned revision clang rebuilds 0 on every warm compile, six in a
  ## row, and 0 in all six lanes of a six-way concurrent run. Do not
  ## reintroduce a timestamp comparison as a stand-in for completeness: on the
  ## toolchain this repository uses it is not a conservative approximation, it
  ## is a permanent cache miss.
  ##
  ## A caller that keeps forcing the backend is now paying a full C rebuild to
  ## re-derive a decision the compiler already makes correctly.
  ##
  ## WHAT STILL OWNS REUSE OF THE WHOLE COMPILE: the engine's action cache, and
  ## nothing here. This function selects the shape of ONE monitored compile;
  ## whether that compile runs at all, and whether its outputs are served from
  ## a previous run, is decided by the engine's action key over the observed
  ## argv, inputs and reads (Compiles-Are-Normal-Edges.md). The nimcache is
  ## intermediate storage underneath that decision, not an authority above it.
  ## Dropping the flag changes how much of a compile that DOES run has to be
  ## redone -- it does not widen what may be reused across edges.
  @[
    nimCompilerPath(),
    "c",
    "--parallelBuild:" & $providerParallelBuildCount()
  ]

proc providerNimcachePath(command: openArray[string]): string =
  for arg in command:
    if arg.startsWith("--nimcache:"):
      return arg["--nimcache:".len .. ^1]
  raise newException(ValueError,
    "provider compiler command has no --nimcache path")

proc acquireProviderFileLock(lockPath: string): ReproFileLock =
  file_lock.acquireExclusiveFileLock(lockPath)

proc tryAcquireProviderFileLock(lockPath: string;
                                lock: var ReproFileLock): bool =
  file_lock.tryAcquireExclusiveFileLock(lockPath, lock)

proc acquireProviderNimcacheLock(command: openArray[string]):
    ReproFileLock =
  ## DELIBERATE RESIDUAL. Position-keying the nimcache removes the reason
  ## DIFFERENT edges ever met in one directory, so this lock no longer
  ## serialises recipe A against recipe B -- their lock PATHS now differ, and
  ## that is where the measured ~3x concurrency win comes from.
  ##
  ## It is KEPT, not dropped, for the one case position-keying cannot remove:
  ## two instances of the SAME edge. Two concurrent `repro` sessions building
  ## the same recipe in the same checkout are the same position and land on
  ## one directory by design -- that is the spec's stability guarantee, not a
  ## defect. Nim's incremental backend renames and removes entries inside the
  ## nimcache while it builds, so a sibling process populating the same
  ## directory drives that cleanup into `ENOTEMPTY` and aborts the compile.
  ## Tool-Owned-Caches.md, "Concurrency": where a cache is declared unsafe the
  ## engine MUST hold exclusion for the duration of each use, and the
  ## exclusion MUST cover exactly that directory. Nim's nimcache is the
  ## spec's own `tccExclusive` example.
  ##
  ## The exclusion is scoped to the directory (`<nimcache>.compile.lock`) and
  ## to nothing else -- not the edge, not the tool, not the build.
  acquireProviderFileLock(providerNimcachePath(command) & ".compile.lock")

proc releaseProviderNimcacheLock(lock: var ReproFileLock) =
  file_lock.releaseExclusiveFileLock(lock)

proc acquireInterfaceArtifactLock*(artifactPath: string):
    ReproFileLock =
  ## Serialize independent Reprobuild sessions that evaluate the same
  ## interface-extraction edge. The edge's monitor depfile and cache staging
  ## paths are project-local shared outputs, so RunQuota resource admission
  ## alone does not make concurrent writers safe.
  acquireProviderFileLock(artifactPath & ".extract.lock")

proc releaseInterfaceArtifactLock*(lock: var ReproFileLock) =
  releaseProviderNimcacheLock(lock)

proc acquireExclusiveFileLock*(lockPath: string): ReproFileLock =
  ## Block until this process holds the exclusive advisory lock named by
  ## ``lockPath`` (created if absent, never removed). The same primitive as
  ## the interface-artifact and nimcache locks, for a caller that names its
  ## own lock file. The lock is not inherited by child processes (POSIX
  ## ``O_CLOEXEC``; a Windows handle opened without inheritable security
  ## attributes), and is released by ``releaseExclusiveFileLock`` or when the
  ## process exits.
  acquireProviderFileLock(lockPath)

proc releaseExclusiveFileLock*(lock: var ReproFileLock) =
  ## Release a lock taken by ``acquireExclusiveFileLock``. Idempotent.
  releaseProviderNimcacheLock(lock)

# ---------------------------------------------------------------------
# A nimcache a compile was interrupted in.
#
# The rule is Tool-Owned-Caches.md §"Interrupted Use". It was written after
# a host crash during an extraction compile left five zero-byte objects in a
# slot of the extraction's pool. The lock that guards a nimcache
# (`acquireProviderNimcacheLock`, or a slot of the extraction's pool) keeps a
# SECOND compile out of it; it does nothing about the first one stopping half
# way. Nim's nimcache is written in place -- the C compiler opens each object
# and fills it -- and Nim decides whether to rebuild an object from its C
# source, not from the object. So an object the compile was writing when it
# was interrupted (the compiler was killed, the engine running it died, the
# host went down, or a file system with delayed allocation lost data a
# finished compile had not flushed) is kept by every later compile whose C
# source has not changed, and linked: `undefined reference to 'main'`. In
# the shared extraction pool that failed every extraction on the host
# through that slot until someone deleted the files by hand.
#
# The guard brackets every use with a mark beside the directory:
#
#   * on entry, a marked directory -- or one holding a zero-byte object,
#     which no complete compile writes, left by an engine that predates the
#     mark -- is discarded before the compiler runs (a cold compile);
#   * the mark is written and made durable before the compiler starts;
#   * it is cleared only after a use that ended in order: the compiler
#     exited on its own, with any status, and what it wrote has been flushed
#     with the directory entries that name it. A compiler that died of a
#     signal or a fault, one the engine killed, and a use whose end the
#     engine did not see (an exception escaped the launch) keep the mark.
#
# The mark is a SIBLING of the directory (`<nimcache>.in-use`), not a file
# inside it: a discard renames the directory aside, and the mark must name
# the directory's state, not travel with its contents.

const NimcacheInUseMarkerSuffix = ".in-use"
  ## `nimcacheInUseMarkerPath`.

const NimcacheDiscardedInfix = ".discarded-"
  ## A discarded nimcache is renamed to `<nimcache>.discarded-<unique>` and
  ## then removed; a removal that failed leaves that name for the next
  ## discard of the same directory to sweep.

const NimcacheWriteTimeSlack = initDuration(seconds = 2)
  ## How far before the mark a file's modification time may read and still
  ## count as written by this use. File systems with coarse timestamps round
  ## a write's time down (FAT's is two seconds), so a file written just after
  ## the mark can carry a time just before it.

proc nimcacheDirectoryName(nimcache: string): string =
  ## `nimcache` without a trailing separator, so the sibling names below sit
  ## beside the directory and not inside it.
  result = nimcache
  while result.len > 1 and result[^1] in {DirSep, AltSep}:
    result.setLen(result.len - 1)

proc nimcacheInUseMarkerPath*(nimcache: string): string =
  ## The mark a compile into `nimcache` holds while it runs: present on entry
  ## means an earlier use did not end in order, so the directory is
  ## discarded before it is used (see the block comment above).
  nimcacheDirectoryName(nimcache) & NimcacheInUseMarkerSuffix

proc zeroByteNimcacheObject(nimcache: string): string =
  ## The first zero-byte object file in `nimcache`, or "". Nim lays every
  ## module's C file and object out flat in the nimcache's top level
  ## (`@m<main>.nim.c.o`, `@psystem.nim.c.o`, ...), so the top level is
  ## where an interrupted C compile leaves one. `.obj` is the MSVC spelling.
  for kind, path in walkDir(extendedPath(nimcache)):
    if kind != pcFile:
      continue
    if not (path.endsWith(".o") or path.endsWith(".obj")):
      continue
    try:
      if getFileSize(path) == 0:
        return path
    except OSError:
      # A file that vanished or cannot be read is not evidence either way;
      # the compiler will meet it on its own terms.
      discard

proc writeNimcacheNotice(notice: string) =
  ## Written to stderr, the channel this module's other compile notices use
  ## (`hostCCompilerPath`).
  try:
    stderr.writeLine(notice)
    flushFile(stderr)
  except IOError, OSError:
    discard

proc noteNimcacheDiscard(nimcache, reason: string) =
  ## A discard turns a warm compile cold, so say why: a slow build right
  ## after a crash should not be a mystery.
  writeNimcacheNotice("repro: note: discarding the compiler cache " &
    nimcache & ": " & reason & "; this compile starts cold.")

proc discardNimcache(nimcache, reason: string) =
  ## Rename `nimcache` aside and remove it. The rename is what matters and
  ## must succeed (it raises otherwise): once it has, the compile that
  ## follows starts from an empty directory whatever the removal does. The
  ## removal is best effort -- a file another process still holds open on
  ## Windows can keep it from completing -- and its leftovers, and those of
  ## earlier discards, are swept by the next discard of this directory. The
  ## caller holds the directory exclusively, so nothing else is using any
  ## of them.
  let dir = nimcacheDirectoryName(nimcache)
  noteNimcacheDiscard(dir, reason)
  let now = getTime()
  let aside = dir & NimcacheDiscardedInfix & $getCurrentProcessId() & "-" &
    $now.toUnix() & "-" & $now.nanosecond
  moveDir(extendedPath(dir), extendedPath(aside))
  let (parent, name) = splitPath(dir)
  let prefix = name & NimcacheDiscardedInfix
  for kind, path in walkDir(extendedPath(if parent.len > 0: parent else: ".")):
    if kind == pcDir and extractFilename(path).startsWith(prefix):
      try:
        removeDir(path)
      except OSError:
        discard

proc discardInterruptedNimcache(nimcache: string) =
  ## Rule 4 of §"Interrupted Use": discard, before the compiler runs, a
  ## directory an earlier use did not finish with, or one holding an object
  ## no complete write produces. A missing directory is a cold cache, and
  ## fine as it is.
  if not dirExists(extendedPath(nimcache)):
    return
  if fileExists(extendedPath(nimcacheInUseMarkerPath(nimcache))):
    discardNimcache(nimcache, "an earlier compile in it did not finish " &
      "(it was interrupted, or the process running it died), so what it " &
      "holds may be half written")
    return
  let empty = zeroByteNimcacheObject(nimcache)
  if empty.len > 0:
    discardNimcache(nimcache, "it holds a zero-byte object file, " &
      extractFilename(empty) & ", which no complete compile writes")

proc markNimcacheInUse(nimcache: string) =
  ## Rule 1: the mark exists, durably, before the compiler's first write.
  ## `replaceFileDurably` syncs the file and then its directory, so a crash
  ## at any later instant finds it. The directory holding the nimcache is the
  ## lock's (or the slot's) and exists, but a caller that names a fresh one
  ## gets it created.
  let marker = nimcacheInUseMarkerPath(nimcache)
  createDir(extendedPath(parentDir(marker)))
  replaceFileDurably(marker, "pid " & $getCurrentProcessId() & "\n")

proc settleNimcacheUse(nimcache: string; useStart: times.Time): bool =
  ## Rule 2: flush what this use wrote, then clear the mark. Returns false,
  ## keeping the mark, when anything could not be flushed -- the next use
  ## then starts cold, which costs time; clearing the mark over data that
  ## may not be on disk could cost a wrong link.
  ##
  ## "What this use wrote" is every regular file whose modification time is
  ## not older than the mark (less `NimcacheWriteTimeSlack`): a warm compile
  ## rewrites a handful of files among hundreds, and flushing only those
  ## keeps the guard from costing what the warm cache saves. The directories
  ## holding them are synced too, and the nimcache itself always, for the
  ## entries Nim renamed or removed.
  let since = useStart - NimcacheWriteTimeSlack
  var dirs = initHashSet[string]()
  if dirExists(extendedPath(nimcache)):
    dirs.incl(extendedPath(nimcache))
    for path in walkDirRec(extendedPath(nimcache), yieldFilter = {pcFile}):
      var written = false
      try:
        written = getLastModificationTime(path) >= since
      except OSError:
        # Removed under us by nothing we know of; it is not ours to vouch for.
        continue
      if written:
        if not syncExistingFileDurably(path):
          return false
        dirs.incl(parentDir(path))
  for dir in dirs:
    syncDirectoryDurably(dir)
  let marker = nimcacheInUseMarkerPath(nimcache)
  try:
    removeFile(extendedPath(marker))
  except OSError:
    return false
  syncDirectoryDurably(parentDir(marker))
  true

proc runLogicalCompilerCommand(command, physical: openArray[string];
    cwd: string; priorNote: var string;
    withEnv: openArray[(string, string)] = [];
    beforeRetry: proc () {.closure.} = nil):
    ProviderCompileExecutionResult =
  ## Launch `physical` (the logical `command` itself, or its argument-file
  ## transport), retrying once on an abnormal compiler termination, and
  ## return the FINAL attempt's result whatever its status: the caller reads
  ## how the compile ended before it raises (`runNimcacheCompilerCommandHeld`
  ## clears its in-use mark only after an ordinary exit). `priorNote` is set
  ## when a retry happened, for the caller's diagnostic, which names the
  ## logical `command`. `beforeRetry` runs between the attempts.
  priorNote = ""
  result = runCommand(physical, cwd = cwd, raiseOnFailure = false,
    withEnv = withEnv)
  if compilerCrashIsRetryable(result.exitCode) and not result.killedByCaller:
    # The compiler died instead of answering, so this run produced no
    # verdict about the recipe -- retrying is not papering over a compile
    # error, it is asking the question that never got answered.
    #
    # Observed on Windows against `agent-harbor`: `nim c` printed its own
    # `[SuccessX]` line, having written the provider binary, and then exited
    # 0xC0000005. Because `just` sets `windows-shell` to `repro exec`, EVERY
    # recipe line is a fresh nested `repro`, so a per-invocation crash
    # probability that is tolerable once becomes a near-certain abort
    # somewhere across a multi-recipe run.
    #
    # The same nimcache is reused deliberately. It is the compiler's own
    # incremental directory, it is already held exclusively by the caller,
    # and re-entering it is what makes the second attempt cost seconds
    # rather than a full rebuild.
    let firstCrash = abnormalTerminationName(result.exitCode)
    priorNote = "note: a first attempt terminated abnormally (" &
      firstCrash & ") and was retried once; the output below is the " &
      "SECOND attempt's.\n"
    if beforeRetry != nil:
      beforeRetry()
    result = runCommand(physical, cwd = cwd, raiseOnFailure = false,
      withEnv = withEnv)

proc runNimcacheCompilerCommandHeld*(command: openArray[string]; cwd = "";
    withEnv: openArray[(string, string)] = []):
    ProviderCompileExecutionResult =
  ## Execute a compiler command whose nimcache the CALLER already holds
  ## exclusively (`runSharedNimcacheCompilerCommand` takes the directory's
  ## lock itself; the interface extraction holds a slot lock instead, see
  ## `acquireInterfaceNimcacheSlot`). Raises `OSError` when the compile does
  ## not succeed. Exported for the test that pins the interrupted-use guard
  ## below (`t_interface_nimcache_survives_an_interrupted_compile`); the
  ## caller's exclusive hold is a precondition this proc cannot check.
  ##
  ## `command` is the LOGICAL compiler argv; callers have already formed every
  ## cache identity from it. When launching it directly would exceed the
  ## platform's process argument limit (Windows' 32,767-unit command line), the
  ## same vector is carried through `--compilerArgsFile`, staged in `cwd` -- the
  ## invocation's own compiler scratch -- for the whole compile including its
  ## retry, and removed afterwards (codetracer-pm
  ## `spec/Nim-Compiler-Argument-Files.md`). Diagnostics keep naming the
  ## logical argv.
  ##
  ## The nimcache (`--nimcache:`) is guarded against an interrupted use, per
  ## Tool-Owned-Caches.md §"Interrupted Use" (see the
  ## block comment above `nimcacheInUseMarkerPath`). This is the one place
  ## both of the spec's named caches pass through -- the provider compile's
  ## position-keyed nimcache and every slot of the extraction's pool -- so the
  ## guard is here and not in either caller.
  if command.len == 0:
    raise newException(OSError, "a compiler command needs a compiler")
  let nimcache = providerNimcachePath(command)
  var physical = @command
  var argsFile = ""
  if compilerArgvExceedsPlatformLimit(command):
    if cwd.len == 0:
      raise newException(OSError, "a compiler command over the platform " &
        "argument limit needs an invocation-owned working directory for " &
        "its argument file: " & command[0])
    argsFile = stageCompilerArgsFile(cwd, command[1 .. ^1])
    physical = physicalCompilerCommand(command[0], argsFile)
  var execution: ProviderCompileExecutionResult
  var priorNote = ""
  var endedInOrder = false
  var useStart: times.Time
  try:
    discardInterruptedNimcache(nimcache)
    useStart = getTime()
    markNimcacheInUse(nimcache)
    # Between a crashed first attempt and its retry the mark stays: that use
    # did not end in order. The retry deliberately reuses the warm directory
    # (`runLogicalCompilerCommand`), but not one holding an object no
    # complete write produces -- that much of rule 4 is cheap to apply here.
    let checkBeforeRetry = proc () =
      let empty = zeroByteNimcacheObject(nimcache)
      if empty.len > 0:
        discardNimcache(nimcache, "the compile that crashed in it left a " &
          "zero-byte object file, " & extractFilename(empty))
    # Any exception from here on leaves `endedInOrder` false and the mark in
    # place. Some of them mean nothing ran (the compiler could not be
    # started), but `runCommand` does not say which, and an engine that did
    # not see the end of the use cannot vouch for it (rule 3). The price of
    # being wrong this way is one cold compile.
    execution = runLogicalCompilerCommand(command, physical, cwd, priorNote,
      withEnv, checkBeforeRetry)
    endedInOrder = abnormalTerminationName(execution.exitCode).len == 0 and
      not execution.killedByCaller
  finally:
    removeStagedCompilerArgsFile(argsFile)
  if endedInOrder:
    var settled = false
    try:
      settled = settleNimcacheUse(nimcache, useStart)
    except CatchableError:
      settled = false
    if not settled:
      writeNimcacheNotice("repro: warning: what this compile wrote to " &
        "the compiler cache " & nimcache & " could not be flushed to disk; " &
        "the cache stays marked in use, so the next compile in it starts " &
        "cold.")
  if execution.exitCode != 0:
    raise commandFailure(command, execution, priorNote)
  execution

proc runSharedNimcacheCompilerCommand(command: openArray[string]; cwd = "";
    withEnv: openArray[(string, string)] = []):
    ProviderCompileExecutionResult =
  ## Execute a compiler command under the lock for its shared Nim cache. The
  ## lock is kernel-owned, so process termination releases it even though the
  ## small lock file remains available for later sessions.
  var lock = acquireProviderNimcacheLock(command)
  try:
    result = runNimcacheCompilerCommandHeld(command, cwd, withEnv)
  finally:
    releaseProviderNimcacheLock(lock)

proc runProviderCompilerCommand*(command: openArray[string]; cwd = "";
    withEnv: openArray[(string, string)] = []):
    ProviderCompileExecutionResult =
  ## ``withEnv``: the compile child's own variables
  ## (`providerCompileSourceEnvironment`).
  runSharedNimcacheCompilerCommand(command, cwd, withEnv)

proc runInterfaceCompilerCommand*(command: openArray[string]; cwd = ""):
    ProviderCompileExecutionResult =
  ## Interface runners reuse one cache for the same toolchain and library set.
  ## Distinct extraction edges may run in separate Reprobuild processes, so
  ## their compiler writes require the same cross-process serialization as
  ## provider compiles.
  runSharedNimcacheCompilerCommand(command, cwd)

# ---------------------------------------------------------------------
# The interface extraction's nimcache: keyed by COMPILE CONFIGURATION,
# outside the action-cache root, used through a small pool of locked slots.
#
# What a nimcache entry depends on. Nim regenerates the C of every module on
# each compile and recompiles an object only when that C, or (with the
# pinned compiler's depfiles, see `boundedNimCompileCommand`) a header it
# includes, changed. So a library module's object depends on the module, the
# toolchain and the options the C was generated and compiled under, and on
# nothing about the recipe being extracted or the action-cache root the
# extraction publishes to. Keying the directory on the recipe's bytes (they
# selected the edge's output directory, which held the nimcache) or on the
# recipe's path (`positionKeyedNimcacheKey`) made every edited recipe and
# every fresh action-cache root recompile ~220 library C files from cold.
#
# What made position keying necessary, and why it does not apply here. The
# PROVIDER compile's main module is the recipe, so every recipe's entry is
# `@mrepro.nim.c` and its link manifest `project-provider.json`: different
# recipes in one directory claim the same names. The extraction's main module
# is a generated runner whose file name is a digest of its source (which
# names the recipe by absolute path), and the recipe it imports is named
# from its path relative to the runner, so different recipes get different
# entries. A slot's only shared names are the library modules' -- the point
# of sharing -- and the runner's link manifest, which each compile rewrites
# whole and which nothing reads afterwards.
#
# Concurrency. Nim's nimcache is unsafe for concurrent use (its incremental
# backend renames and removes entries mid-build), so a directory is used by
# one compile at a time. One directory per configuration would serialise
# concurrent extractions behind one lock -- measured 4.7x slower than
# isolated directories when cold (measured for the provider compile in
# 5cf689c072). A configuration therefore has
# `InterfaceNimcacheSlotCount` slots, each a nimcache with its own lock. An
# extraction takes the LOWEST free slot without waiting, so sequential
# extractions keep landing on slot 0 and only genuinely concurrent ones
# spill into (and warm) the others; it waits only when every slot is busy.
#
# Identity. None of this is the identity of what the extraction produces.
# The extraction edge's action key and output directory still carry the
# recipe's bytes and the action-cache root (`extractInterfaceEdge`), and the
# directory below is an ignored prefix of that edge, like the provider's.
# ---------------------------------------------------------------------

const InterfaceNimcacheSlotCount* = 4
  ## Concurrent extractions of one configuration that each get a nimcache
  ## without waiting. A cold slot costs one full library compile, so this is
  ## small; past it an extraction waits for slot 0 rather than going cold.

proc interfaceExtractionNimcacheRoot*(): string =
  ## Root of the interface extraction's shared nimcache, beside the provider
  ## compile's (`providerCompileNimcacheRoot`, in the user cache directory)
  ## and for the same reasons: machine-local derived state that must survive
  ## a new action-cache root, a writable location when the reprobuild sources
  ## are an immutable store path, and a short prefix on Windows (Nim's mkdir
  ## is MAX_PATH-bound).
  ##
  ## Not the temporary directory, where it used to be, for two reasons.
  ## Reproducibility: the extraction creates the root and so probes every
  ## directory above it, and the monitor records those probes. A temporary
  ## directory is often made per shell (a Nix dev shell's `TMPDIR` is a fresh
  ## `mktemp -d`), so the extraction's record named a directory that a new
  ## shell, or another machine restoring a bundle, does not have, and it
  ## missed there. Trust: on Linux the default temporary directory is the
  ## world-writable `/tmp`, where another local user could create the root
  ## first and own every slot in it, or plant a runner under its predictable
  ## name, and the extraction compiled and ran it with this user's privileges
  ## (reprobuild-pm issue 2026-11-18-interface-extraction-nimcache-pool-lives-
  ## in-the-shared-temporary-directory). The pool holds code this user
  ## executes, so it is a backing store under Tool-Owned-Caches.md §"Trust
  ## Boundary": in this user's private state, and refused when it is not
  ## this user's (`ensureInterfaceNimcacheStoreDir`).
  var cache = getCacheDir()
  when defined(posix):
    # A relative `XDG_CACHE_HOME` is to be ignored (XDG Base Directory
    # specification). Resolved against each process's working directory it
    # would put the pool in the recipe's tree for the edge's child, and the
    # parent's ignored prefix would name another directory.
    # The fallback is the platform default `getCacheDir` would have given
    # without the variable, so the pool stays beside the provider's.
    if cache.len > 0 and not cache.isAbsolute:
      when defined(macosx):
        cache = getHomeDir() / "Library" / "Caches"
      else:
        cache = getHomeDir() / ".cache"
  if cache.len == 0:
    raise newException(ValueError,
      "cannot resolve the user cache directory for the interface nimcache")
  absolutePath(cache) / "repro-nimcache-interface"

proc interfaceExtractionIgnoredInputPrefixes*(): seq[string] =
  ## What the extraction edge's monitor must not record from the shared
  ## nimcache: other extractions rewrite it, so recording it would make an
  ## unchanged extraction miss depending on what else ran (see
  ## `providerCompileIgnoredInputPrefixes`).
  @[absolutePath(interfaceExtractionNimcacheRoot())]

proc interfaceNimcacheConfigKey*(workDir: string;
                                 hostFlags, libFlags: openArray[string];
                                 compileFlags: openArray[string] = []):
    string =
  ## The configuration a slot's objects were produced under: declared cache,
  ## variant, compiler, reprobuild library root, host C flags, library
  ## `--path`s and the compile options of the command. The same components as
  ## `positionKeyedNimcacheKey` WITHOUT the producing project. Callers leave
  ## the recipe's own location out of `compileFlags` (see
  ## `interfaceNimcacheKeyedCompileFlags`).
  var parts = @[InterfaceCacheName,
                "config-keyed",
                "variant=" & activeVariantSignature(),
                nimCompilerPath(),
                absolutePath(workDir)]
  for f in hostFlags:
    parts.add(f)
  for f in libFlags:
    parts.add(f)
  if compileFlags.len > 0:
    parts.add("compile-flags")
    for f in compileFlags:
      parts.add(f)
  fnvHex64(parts)

proc interfaceNimcacheKeyedCompileFlags*(command: openArray[string];
                                         moduleArg: string;
                                         recipeFlags: openArray[string]):
    seq[string] =
  ## `nimcacheKeyedCompileFlags` minus `recipeFlags`: the arguments that name
  ## WHERE the extracted recipe is (its directory on the search path, the
  ## consumer root handed to its macros). They select which modules the
  ## compile reads and what C those generate, and Nim keys both of those
  ## itself (entry names follow module paths; an entry's object is rebuilt
  ## when its C changes). Keeping them in the key would give every project
  ## its own cold directory.
  for arg in nimcacheKeyedCompileFlags(command, moduleArg):
    if arg notin recipeFlags:
      result.add(arg)

proc isNimPrefixPath*(path, prefix: string): bool =
  ## Whether `path` is `prefix` or lies under it, as `nim dump` spells both:
  ## in the host's own separator, so `\` on Windows. Comparing against
  ## `prefix & "/"` alone matched nothing there, and the standard library's
  ## directories reached the extraction's command line as recipe search
  ## paths, in the reverse of the order Nim's own configuration gives them.
  let root = prefix.strip(leading = false, chars = {DirSep, AltSep})
  root.len > 0 and path.startsWith(root) and
    (path.len == root.len or path[root.len] in {DirSep, AltSep})

# Trust in the configuration files above a recipe: see
# `repro_core/nim_configuration_trust`, re-exported from this module.

type ProviderCompileSourceSelection* = object
  ## `providerCompileSourceSelection`'s answer.
  env*: seq[(string, string)]
    ## the compile child's own variables (`providerCompileSourceEnvironment`)
  displaced*: seq[string]
    ## the workspace sibling checkouts the resolver displaced
    ## (`SiblingPackagePaths.displaced`), found where the recipe's
    ## configuration looks; no search path of the compile may lie in one
    ## (`providerCompileLaunchCommand`)

proc providerCompileSourceSelection*(workDir: string; modulePath = ""):
    ProviderCompileSourceSelection =
  ## What the provider compile of ``modulePath`` needs from the source
  ## resolver beyond its command's `--path`s: the child's environment
  ## (`providerCompileSourceEnvironment`, which documents it) and the sibling
  ## checkouts the resolver displaced. One resolution answers both.
  let paths = reproPackagePaths(workDir,
    recipeConfigurationWorkspaceRoots(modulePath),
    recipeRepositoryRoot(modulePath))
  result.displaced = paths.displaced
  result.env = paths.displacedRoots
  # Every other package whose inherited `$<PKG>_SRC` names a tree the
  # resolver did not choose -- typically the value this engine SEEDED, which
  # the provider launch declares by value (`providerCompileLaunchEnv`): a
  # configuration that adds the sibling and then `$<PKG>_SRC` (codetracer's)
  # would otherwise put that tree ahead of the resolver's root, and the
  # compile would take the package from it: the project's io-mon then met
  # the engine's nim-shm-gset (measured 2026-12-03, codetracer's provider
  # compile, a type mismatch on `readPolicyWord`).
  for (envName, root) in paths.chosenRoots:
    var named = false
    for entry in result.env:
      if entry[0] == envName: named = true
    let inherited = getEnv(envName)
    # A value naming the checkout whose `src` the resolver chose is the same
    # tree, spelled as the resolver's candidates spell it.
    if not named and inherited.len > 0 and
        not samePackageRoot(inherited, root) and
        not samePackageRoot(inherited / "src", root):
      result.env.add((envName, root))
  var pinned: seq[string]
  for (envName, _) in paths.displacedRoots:
    if envName in SiblingFirstPackageEnvNames:
      pinned.add(envName)
  if pinned.len > 0:
    let caller = getEnv(SiblingPinnedPackagesEnvVar).strip()
    result.env.add((SiblingPinnedPackagesEnvVar,
      (if caller.len > 0: caller & "," else: "") & pinned.join(",")))

proc providerCompileSourceEnvironment*(workDir: string; modulePath = ""):
    seq[(string, string)] =
  ## The variables the provider compile's `nim c` child gets so that the
  ## recipe's own `config.nims` -- which Nim evaluates itself there, the
  ## recipe being the main module -- selects, for every package the
  ## resolver displaced a sibling for, the root the resolver chose:
  ## `$<PKG>_SRC` = that root (`SiblingPackagePaths.displacedRoots`).
  ## reprobuild's `config.nims` takes `$IO_MON_SRC`, `$STACKABLE_HOOKS_SRC`,
  ## `$REPRO_TEST_ADAPTERS_SRC`, `$RUNQUOTA_SRC` (a checkout root, as
  ## `resolveRunquotaRoot` answers) and the other plain-order packages
  ## first, and a sibling-first package's variable over a stale sibling
  ## (`chooseSiblingSource`, `sskEnvPin`), so its paths and the command's
  ## name one root per package. No `--excludePath` and no second
  ## evaluation of the file.
  ##
  ## The siblings are looked for where the RECIPE's configuration looks
  ## (``modulePath``, `recipeConfigurationWorkspaceRoots`): this compile
  ## resolves its own `--path`s against the SDK tree (in the dev env, the
  ## engine's store copy of the sources) from a scratch directory, and so
  ## never meets the workspace the recipe's `config.nims` reaches as
  ## `../io-mon`.
  ##
  ## A sibling-first package is listed in `$REPRO_SIBLING_PINNED` as well
  ## (`SiblingPinnedPackagesEnvVar`): the file takes `$<PKG>_SRC` over a
  ## sibling only when it can see the sibling is stale, and in this compile it
  ## cannot -- its `PATH` (`providerCompileLaunchEnv`) has no `git`, which
  ## reads as "cannot tell" and keeps the sibling (measured 2026-11-23:
  ## `nim dump` under the provider compile's recorded environment named
  ## `<ws>/nim-shm-gset/src`).
  ##
  ## For the child only (`runProviderCompilerCommand`'s ``withEnv``): never
  ## this process's environment, which the dev env later hands the user's
  ## command, and set by value, so the seeded-root bookkeeping
  ## (`SeededSourceEnvironmentVar`) does not mistake it for a seed.
  providerCompileSourceSelection(workDir, modulePath).env


proc dumpedLibPaths(compiler: string; args: openArray[string]; cwd: string;
    withoutEnv: openArray[string] = [];
    withEnv: openArray[(string, string)] = []): seq[string] =
  ## The search paths of the compile `<compiler> c <args>` as the compiler
  ## stores them: `<compiler> dump <args>` evaluates the same switches and
  ## the main module's configuration chain in a child run in ``cwd`` with
  ## ``withoutEnv`` withdrawn and ``withEnv`` set, and its `lib_paths` are
  ## the compiler's search-path list verbatim. The standard library's
  ## directories, which every compile has anyway, are left out. A failed
  ## evaluation answers nothing; the caller has checked that the chain may
  ## be evaluated (`requireTrustedRecipeConfiguration`).
  let execution =
    try:
      runCommand(@[compiler, "dump", "--dump.format:json", "--hints:off",
        "--warnings:off"] & @args, cwd = cwd, raiseOnFailure = false,
        withoutEnv = withoutEnv, withEnv = withEnv)
    except CatchableError:
      return @[]
  if execution.exitCode != 0:
    return @[]
  let first = execution.output.find('{')
  let last = execution.output.rfind('}')
  if first < 0 or last <= first:
    return @[]
  var dumped: JsonNode
  try:
    dumped = parseJson(execution.output[first .. last])
  except CatchableError:
    return @[]
  let prefix = dumped{"prefixdir"}.getStr()
  for node in dumped{"lib_paths"}.getElems():
    let path = node.getStr()
    if path.len == 0 or isNimPrefixPath(path, prefix):
      continue
    if path notin result:
      result.add(path)

proc recipeConfigSearchPathFlags*(modulePath: string; cwd = ""): seq[string] =
  ## `--path:` flags for the search paths the recipe's OWN configuration
  ## files add: the `config.nims` / `nim.cfg` of the recipe's directory and
  ## of every ancestor, which Nim applies to a compile whose main module is
  ## the recipe -- the provider compile reads them that way.
  ##
  ## The extraction's main module is a generated runner, so Nim would read
  ## the runner directory's chain instead -- the runner lives in a nimcache
  ## slot of the per-user pool (see `extractInterfaceFromModule`) -- and the
  ## extraction passes `--skipParentCfg` so that it reads none of it.
  ## A recipe that reaches its imports through such a file (a root
  ## `config.nims` with `switch("path", thisDir())` and `usesImportPath
  ## "stubs"`) then failed with "cannot open file: stubs/...". The compiler
  ## itself evaluates the chain (`nim dump`), so the paths are exactly the
  ## ones the recipe's own compile would see; the standard library's
  ## directories, which every compile has anyway, are left out.
  ##
  ## Search paths only. Other switches such a file sets (defines, C flags)
  ## are not carried over, as before this was added.
  ##
  ## `--path` decides which module an import resolves to; the module's C and
  ## its entry name follow from that, and Nim keys reuse on both, so these
  ## flags stay out of the nimcache key (`interfaceNimcacheKeyedCompileFlags`)
  ## like the recipe's own directory. A failed evaluation adds nothing.
  ##
  ## `cwd` is the directory the evaluation runs in. The extraction passes its
  ## private compiler directory, like the compile itself: the compiler, and
  ## any `config.nims` it evaluates, must not run in the caller's directory
  ## (Hermetic-Builds-And-Path-Independence.md, "Engine-internal recipe
  ## compiles"). With a main module named, Nim reads its configuration from
  ## that module's directory chain, so the directory changes nothing else.
  ##
  ## The evaluation runs that chain's NimScript with this user's privileges,
  ## so a configuration file above or beside the recipe that another account
  ## wrote or can replace is refused first
  ## (`requireTrustedRecipeConfiguration`): the refusal propagates, unlike a
  ## failed evaluation.
  ##
  ## The evaluation does not see the source roots this engine SEEDED from its
  ## own build (``seedSourcePackageEnvironment``). To a `config.nims` such a
  ## value is indistinguishable from a pinned tree the caller named, so
  ## reprobuild's own one preferred the engine's snapshot of `io-mon` or
  ## `nim-shm-gset` to the workspace's checkouts whenever the caller was not
  ## in the dev shell, and the recipe's configuration then disagreed with the
  ## SDK roots this extraction resolves. Withdrawn for the evaluation only,
  ## the configuration sees what the caller's own `just lint` sees.
  ## They are withdrawn from the child's environment only
  ## (``runCommand``'s ``withoutEnv``), never from this process's.
  requireTrustedRecipeConfiguration(modulePath)
  # Resolved BEFORE the evaluation: a compiler below the recipe-compiler
  # floor raises `RecipeCompilerTooOldError`, which a failed evaluation would
  # otherwise turn into an empty answer with no message.
  let dumpCompiler = nimCompilerPath()
  for path in dumpedLibPaths(dumpCompiler, [absolutePath(modulePath)], cwd,
      withoutEnv = seededSourcePackageEnvironmentNames()):
    let flag = "--path:" & path
    if flag notin result:
      result.add(flag)

proc providerCompileLaunchCommand*(command: openArray[string];
    modulePath, workDir, cwd: string): tuple[argv: seq[string];
    env: seq[(string, string)]] =
  ## What the provider compile of ``modulePath`` launches: ``command`` (its
  ## planned compile, `providerCompileCommand`) and the child's own
  ## variables (`providerCompileSourceSelection`), with an `--excludePath:`
  ## before the module argument for every search path the recipe's own
  ## configuration adds inside a sibling checkout the resolver displaced.
  ##
  ## The recipe is this compile's main module, so the compiler evaluates the
  ## recipe's configuration itself and nothing can drop what that file adds
  ## from the command (the extraction drops it instead,
  ## `applyRecipeConfigurationSearchPaths`). The environment makes a file
  ## that picks `$<PKG>_SRC` OR the sibling pick the resolver's root. A file
  ## that adds BOTH -- codetracer's adds `../io-mon/src` and then
  ## `$IO_MON_SRC`, so that the variable "overrides" the sibling -- still put
  ## the sibling on the search path, behind the chosen root: every module
  ## both trees have came from the chosen root, and every module only the
  ## sibling has from the sibling: one library from two revisions, which
  ## fails as soon as a module only the newer one has uses a symbol the
  ## older one lacks (`cannot export: types.SiteTableServedDetail` when the
  ## sibling is ahead of the named tree). A recipe compile takes each
  ## package from one root, the one the resolver chose.
  ##
  ## Nim processes the command line, then the configuration files, then the
  ## command line again (`loadConfigsAndProcessCmdLine`, compiler/
  ## cmdlinehelper.nim), so an `--excludePath:` on the command removes a root
  ## a configuration file added. It removes only an entry EQUAL to its
  ## argument (compiler/commands.nim, "excludepath"), so the roots come from
  ## the compiler's own evaluation of the same compile: `nim dump` with
  ## ``command``'s compiler and switches, run in ``cwd`` with the same
  ## variables, spelled as the compiler stores them. A configuration that
  ## branches on a define or a path of the command sees what the compile
  ## sees.
  ##
  ## Evaluated only when the resolver displaced a checkout AND Nim would read
  ## a configuration file for the recipe (`recipeHasConfiguration`: a
  ## `config.nims` / `nim.cfg` in its directory or above it, or the recipe's
  ## own `<name>.nims` / `<name>.nim.cfg` / `<name>.nimcfg`): only such a
  ## file can add a path the command does not name. Otherwise ``command`` is
  ## launched unchanged, with no second compiler run. A failed evaluation
  ## excludes nothing, and the compile reports the same failure of the same
  ## file.
  let selection = providerCompileSourceSelection(workDir, modulePath)
  result.env = selection.env
  result.argv = @command
  if selection.displaced.len == 0 or command.len < 2 or
      not recipeHasConfiguration(modulePath):
    return
  # `<compiler> c <switches> <module>` (`boundedNimCompileCommand`); a
  # command of another shape is evaluated by its module alone.
  let dumpArgs =
    if command[1] == "c": command[2 .. ^1] else: @[modulePath]
  var exclusions: seq[string]
  for path in dumpedLibPaths(command[0], dumpArgs, cwd,
      withEnv = selection.env):
    for checkout in selection.displaced:
      if pathIsWithin(path, checkout):
        let flag = "--excludePath:" & path
        if flag notin exclusions: exclusions.add(flag)
        break
  if exclusions.len == 0:
    return
  # The module argument: ``modulePath``, or its file name in a command
  # spelled recipe-relative (`recipeRelativeCompileArgs`). Switches after it
  # would be the program's arguments.
  var moduleAt = result.argv.find(modulePath)
  if moduleAt < 0:
    moduleAt = result.argv.find(extractFilename(modulePath))
  if moduleAt < 0:
    return
  result.argv.insert(exclusions, moduleAt)

when defined(posix):
  const InterfaceNimcacheStoreRole = OwnedDirectoryRole(
    noun: "interface-extraction nimcache directory",
    exposure: "another account could replace the extraction runner or the " &
      "objects it links, and this user's extraction would compile and run " &
      "them",
    remedy: "repro does not repair a store it may not use: remove it, or " &
      "point XDG_CACHE_HOME at a directory only you can write, and build " &
      "again")

when defined(posix):
  proc createMissingPrivateDirs(path: string) =
    ## Create `path` and any missing ancestor at mode 0700, set exactly (the
    ## umask is not consulted). `createDir` follows the umask, and under the
    ## 002 umask of a distribution with per-user groups it made a missing
    ## `~/.cache` 0775, which the pool's parent check then refused. Existing
    ## directories are left as they are.
    if path.len == 0 or dirExists(path):
      return
    createMissingPrivateDirs(parentDir(path))
    if mkdir(path.cstring, Mode(0o700)) == 0:
      if chmod(path.cstring, Mode(0o700)) != 0:
        raiseOSError(osLastError(), path)
    elif errno != EEXIST:
      raiseOSError(osLastError(),
        "cannot create the interface-extraction nimcache's parent " & path)

  proc refuseNimcacheAncestor(root, path, why: string; owner, mode: int) =
    raise newException(OwnedDirectoryError,
      "refusing the interface-extraction nimcache directory " & root &
      ": " & path & " above it " & why & " (owned by uid " & $owner &
      ", mode 0" & toOct(mode and 0o7777, 4) & "), so another account " &
      "could replace the pool and this user's extraction would compile and " &
      "run what it holds; point XDG_CACHE_HOME at a directory only you can " &
      "write, and build again")

proc ensureInterfaceNimcacheStoreDir*(path: string) =
  ## Create `path` (mode 0700) when it is missing, then admit it only when it
  ## is a real directory owned by this user and writable by no other
  ## (Tool-Owned-Caches.md §"Trust Boundary"). Anything else -- another
  ## user's directory, a group- or world-writable one, a symlink -- raises
  ## `OwnedDirectoryError` naming the path, its owner and its mode, and is
  ## left exactly as found. Missing ancestors are created at mode 0700
  ## (`createMissingPrivateDirs`); they are checked by
  ## `requireInterfaceNimcacheRootParent`, not here.
  ##
  ## On Windows the pool is under LOCALAPPDATA, whose ACL already admits only
  ## its user (the same split as `repro_core/owned_directory`).
  when defined(posix):
    createMissingPrivateDirs(parentDir(path))
    ensureOwnedDirectory(path, privateDir = false, InterfaceNimcacheStoreRole)
  else:
    createDir(extendedPath(path))

proc requireInterfaceNimcacheRootParent*(root: string) =
  ## The pool root's own check (`ensureInterfaceNimcacheStoreDir`) is not
  ## enough when another account can replace the root, or any directory on
  ## the way to it, between the check and the compile. So every component of
  ## the path to the root's parent is walked from `/`, resolving symbolic
  ## links one at a time:
  ##
  ## * every directory must be this user's or root's, or -- inside a user
  ##   namespace -- owned by an account the namespace cannot name, but only
  ##   where its container is not writable by group or others
  ##   (`ancestorOwnerIsTrusted`; a sandbox's `/` and the host directories
  ##   above its work area show as the kernel's overflow uid), and
  ##   writable by no other account unless it is sticky, as `/tmp` is (in a sticky directory
  ##   only an entry's owner can rename it). Group write is also accepted
  ##   from this user's private group (`isOwnPrivateGroup`), so a `~/.cache`
  ##   made 0775 under a per-user-group umask is not refused;
  ## * every symbolic link must be this user's or root's (or an unmapped
  ##   owner's under the same container rule as a directory). It lives in a
  ##   directory that passed the rule above, so nobody else can replace it,
  ##   and its target is walked the same way. A link another user left in
  ##   `/tmp` (an `XDG_CACHE_HOME=/tmp/...` they created first) is refused:
  ##   they could repoint it once the pool had been admitted.
  ##
  ## A refusal names the component, its owner and its mode. POSIX only, like
  ## `repro_core/owned_directory`. The parent must already exist.
  when defined(posix):
    let me = int(geteuid())
    var pending: seq[string] = @[]
    for part in parentDir(absolutePath(root)).split('/'):
      pending.add(part)
    var current = "/"
    var hops = 0
    proc containerMode(path: string): int =
      ## Mode of the directory holding `path`; -1 for `/`.
      if path == "/":
        return -1
      var cst: Stat
      if stat(parentDir(path).cstring, cst) != 0:
        return 0o777  # cannot tell: the strictest answer
      int(cst.st_mode) and 0o7777
    proc checkDir(path: string) =
      var st: Stat
      if stat(path.cstring, st) != 0:
        raiseOSError(osLastError(),
          "cannot inspect the interface-extraction nimcache's ancestor " & path)
      let mode = int(st.st_mode) and 0o7777
      let owner = int(st.st_uid)
      let sticky = (mode and 0o1000) != 0
      if not ancestorOwnerIsTrusted(owner, me, containerMode(path)):
        refuseNimcacheAncestor(root, path, "belongs to another account",
          owner, mode)
      if not sticky and ((mode and 0o002) != 0 or
          ((mode and 0o020) != 0 and not isOwnPrivateGroup(st.st_gid))):
        refuseNimcacheAncestor(root, path,
          "is writable by other accounts and not sticky", owner, mode)
    checkDir(current)
    var i = 0
    while i < pending.len:
      let part = pending[i]
      inc i
      if part.len == 0 or part == ".":
        continue
      if part == "..":
        current = parentDir(current)
        if current.len == 0: current = "/"
        continue
      let candidate = current / part
      var st: Stat
      if lstat(candidate.cstring, st) != 0:
        raiseOSError(osLastError(),
          "cannot inspect the interface-extraction nimcache's ancestor " &
          candidate)
      if S_ISLNK(st.st_mode):
        let owner = int(st.st_uid)
        if not ancestorOwnerIsTrusted(owner, me, containerMode(candidate)):
          refuseNimcacheAncestor(root, candidate,
            "is a symbolic link another account owns", owner,
            int(st.st_mode))
        inc hops
        if hops > 40:
          raise newException(OwnedDirectoryError,
            "refusing the interface-extraction nimcache directory " & root &
            ": too many symbolic links on the way to it")
        let target = expandSymlink(candidate)
        var rest: seq[string] = @[]
        for t in target.split('/'):
          rest.add(t)
        pending = rest & pending[i .. ^1]
        i = 0
        if target.isAbsolute:
          current = "/"
        continue
      if not S_ISDIR(st.st_mode):
        raise newException(OwnedDirectoryError,
          "refusing the interface-extraction nimcache directory " & root &
          ": " & candidate & " above it is not a directory")
      checkDir(candidate)
      current = candidate

type InterfaceNimcacheSlot* = object
  dir*: string
    ## The slot's directory; its nimcache is `dir / "nimcache"` and the
    ## extraction runners' sources live directly in it.
  index*: int
  lock: ReproFileLock

proc acquireInterfaceNimcacheSlot*(configDir: string;
                                   slotCount = InterfaceNimcacheSlotCount):
    InterfaceNimcacheSlot =
  ## Exclusive use of one slot of `configDir`: the lowest free one. When all
  ## are busy it polls them all and takes the first to free up -- a warm
  ## slot is worth waiting for (a cold one is a full library compile), and
  ## waiting on one particular slot would idle behind its holder while
  ## another frees. The lock is kernel-owned, so a killed extraction
  ## releases its slot.
  ##
  ## Every level of the store -- the pool root (`configDir`'s parent, whose
  ## own parent must not let another account replace it:
  ## `requireInterfaceNimcacheRootParent`), `configDir`, and the slot -- is
  ## admitted by
  ## `ensureInterfaceNimcacheStoreDir` before it is used: whoever can write
  ## one of them can replace the runner the slot compiles or the objects it
  ## links. The root and `configDir` are checked before any lock file is
  ## created in them.
  let root = parentDir(absolutePath(configDir))
  when defined(posix):
    # The parent first: nothing is created in a parent that is refused.
    createMissingPrivateDirs(parentDir(root))
  requireInterfaceNimcacheRootParent(root)
  ensureInterfaceNimcacheStoreDir(root)
  ensureInterfaceNimcacheStoreDir(configDir)
  let count = max(1, slotCount)
  var pause = 20
  while true:
    for i in 0 ..< count:
      let dir = configDir / ("slot-" & $i)
      var lock: ReproFileLock
      if tryAcquireProviderFileLock(dir & ".lock", lock):
        try:
          ensureInterfaceNimcacheStoreDir(dir)
        except CatchableError:
          releaseProviderNimcacheLock(lock)
          raise
        return InterfaceNimcacheSlot(dir: dir, index: i, lock: lock)
    sleep(pause)
    pause = min(pause * 2, 500)

proc releaseInterfaceNimcacheSlot*(slot: var InterfaceNimcacheSlot) =
  releaseProviderNimcacheLock(slot.lock)

proc publishContentNamedFile*(path, content: string) =
  ## Write `content` at `path`, whose name is a digest of that content (the
  ## extraction runner and its search-path script), publishing it once.
  ##
  ## Published by rename, so a concurrent extraction that derived the same
  ## name never observes a partially written file: the path either does not
  ## exist yet or holds the whole content.
  ##
  ## A file already at `path` is used only when it holds exactly `content`.
  ## The name being a digest of the content says what an honest publisher
  ## wrote, not what is there: the digest is FNV over a predictable source,
  ## and the file is an ignored input of the extraction edge, so nothing else
  ## would notice a substitute. Any other bytes are refused, naming the path,
  ## and left in place (Tool-Owned-Caches.md §"Trust Boundary": a store is
  ## refused, not repaired).
  proc requireSame() =
    let existing =
      try: readFile(extendedPath(path))
      except IOError as err:
        raise newException(IOError, "refusing the interface-extraction " &
          "file " & path & ": it exists but cannot be read (" & err.msg &
          "), so it cannot be shown to hold what this extraction would " &
          "write")
    if existing != content:
      raise newException(IOError, "refusing the interface-extraction file " &
        path & ": its name is the digest of the content this extraction " &
        "would write, but it holds other bytes (" & $existing.len & " bytes, " &
        "expected " & $content.len & "). Something other than an extraction " &
        "wrote it; repro will not compile or run it. Remove it and build " &
        "again")
  if fileExists(extendedPath(path)):
    requireSame()
    return
  let (stageFile, stagePath) =
    createTempFile("extract_runner_stage_", ".tmp", parentDir(path))
  try:
    stageFile.write(content)
  finally:
    close(stageFile)
  try:
    moveFile(extendedPath(stagePath), extendedPath(path))
  except OSError:
    # Windows refuses to replace a file another process holds open. That
    # process published the same name; its copy is ours only if it holds
    # the same bytes.
    try:
      removeFile(extendedPath(stagePath))
    except OSError:
      discard
    if not fileExists(extendedPath(path)):
      raise
    requireSame()

proc providerDynamicEnabled(): bool =
  ## Returns true when ``REPRO_PROVIDER_DYNAMIC`` selects the Tier 1
  ## shared DSL runtime DLL link mode (see
  ## ``reprobuild-specs/Provider-Compile-Tiering.md``). Off by default
  ## until the DLL's dynamic-mode forward declarations land and the
  ## bench has measured the configure-time drop; switching it on today
  ## adds the link arguments to the provider compile but does not yet
  ## shrink the compile, because the umbrella DSL still pulls every
  ## runtime proc body into the per-project binary.
  let raw = getEnv("REPRO_PROVIDER_DYNAMIC").toLowerAscii()
  raw in ["1", "true", "yes", "on"]

const ProviderCompileIsolatedPassthrough* = [
  # Named, not declared by value. Under the monitor's LD_PRELOAD shim the Nim
  # compiler's `dlopen` of pcre resolves only through it (flake.nix
  # `devShells.default.LD_LIBRARY_PATH`; io-mon's dlopen interposition is the
  # durable fix). Its value is still recorded when the compile reads it.
  "LD_LIBRARY_PATH",
  # The installed wrapper's runtime search path, read by `externalHashFlags`
  # to bake rpaths into what the compile links.
  "REPROBUILD_RUNTIME_LIBRARY_PATH",
]
  ## Names an ISOLATED provider-compile launch still takes from the host, on
  ## top of `ProviderCompileEnvironmentPassthrough`.

const RecipeCompileMemoryReservationBytes* = 1'u64 shl 30
  ## The memory each recipe compile reserves for its RunQuota lease: 1 GiB,
  ## passed as the action's `memoryBytes` (a reservation, not a client
  ## estimate) by every constructor of the two recipe-compile edges, the
  ## interface extraction (`repro interface extract edge`) and the provider
  ## compile (`repro provider compile edge@<project>`,
  ## `providerCompileStatsId`). Every path that reads a recipe
  ## builds them through those constructors: `repro build`, `repro lock
  ## refresh`, dev-env activation and the pre-push gate's dependency-set
  ## stage, which on a cold cache compiles every recipe in the pushed repo's
  ## closure.
  ##
  ## Without it the client sent its 128 MiB default, below RunQuota's
  ## memory-heavy threshold (default 512 MiB), so the host's available
  ## memory never held a recipe compile, and a gate over a large closure ran
  ## a host out of memory. Measured peaks are about 0.5-1.0 GiB per compile.
  ## At 1 GiB the memory-fit rule governs every recipe compile: one is
  ## granted only while the host's available memory covers it plus the
  ## floor. Being a reservation, a learned estimate under the compile's
  ## stats id still raises it. Scheduling metadata only: `memoryBytes` is
  ## not part of any action's cache identity.

const InterfaceExtractExpectedMemoryBytes* = 5'u64 shl 29
  ## The peak an interface extraction states beside that reservation: 2.5 GiB
  ## (`BuildAction.expectedMemoryBytes`), so that its lease is sized by this
  ## and not by the figure RunQuota learned. Every project's extraction runs
  ## under the one id `repro interface extract edge`, so one unusual run would
  ## size them all; a daemon that never lowers its figure was seen to reserve
  ## 18.5 GiB for each.
  ##
  ## Measured 2026-12-27 on two 32-thread Linux hosts: the largest peak of the
  ## newest 600 and 228 extractions was 1.87 GiB, and the largest successful
  ## one RunQuota kept, which may count file cache, 2.25 GiB. This is that
  ## plus about a tenth. The provider compile states none: its id names the
  ## project, so it learns a figure for each.

const ProjectDslRuntimeLibStem* = "librepro_project_dsl_runtime"
  ## The shared DSL runtime library's file stem, without the platform's
  ## dynamic-library extension. Named once so the resolver below and the
  ## packaging recipe that ships the file cannot drift apart.

proc dslRuntimeLibDirInLibraryPath*(runtimeLibraryPath, dllExt: string;
                                    probe: proc(path: string): bool): string =
  ## The INSTALLED-PACKAGE arm of ``providerDynamicLibDir``: the first
  ## entry of a ``PathSep``-separated ``$REPROBUILD_RUNTIME_LIBRARY_PATH``
  ## that actually holds ``librepro_project_dsl_runtime.<ext>``.
  ##
  ## Same shape, and the same defect, as
  ## ``repro_cli_support.resolveMonitorShimLibPath``: both name a file
  ## the flake installs out of ``build/lib``, and both looked for it
  ## ONLY under a reprobuild SOURCE CHECKOUT. An installed
  ## ``/usr/bin/repro.real`` is inside no checkout, so
  ## ``<workDir>/build/lib`` is a directory that does not exist there and
  ## the ``-L``/``-l`` pair below would point at nothing — shipping the
  ## library as a ``crRuntimeLibrary`` component would have been payload
  ## with no consumer. The private libdir the package puts it in is
  ## exactly what the wrapper publishes in
  ## ``REPROBUILD_RUNTIME_LIBRARY_PATH``, so that variable answers here
  ## too and no new one is invented.
  ##
  ## The extension and the probe are parameters for the same reason they
  ## are in the shim resolver: the layout this arm exists for is an
  ## installed prefix, which is by construction not the test host's.
  if runtimeLibraryPath.len == 0:
    return ""
  let leaf = ProjectDslRuntimeLibStem & "." & dllExt
  for entry in runtimeLibraryPath.split(PathSep):
    let dir = entry.strip()
    if dir.len == 0:
      continue
    if probe(dir / leaf):
      return dir
  ""

proc providerDynamicLibDir(workDir: string): string =
  ## Filesystem directory that the per-project provider link step
  ## searches for the shared DSL runtime DLL.
  ##
  ## 1. ``<workDir>/build/lib`` — the build script's output location
  ##    (``build/lib/librepro_project_dsl_runtime.{dll,so,dylib}``), and
  ##    the develop-mode default. Kept FIRST so a working tree always
  ##    wins over an installed copy.
  ## 2. The package's private libdir, via
  ##    ``$REPROBUILD_RUNTIME_LIBRARY_PATH`` — see
  ##    ``dslRuntimeLibDirInLibraryPath``.
  const dllExt =
    when defined(windows): "dll"
    elif defined(macosx):  "dylib"
    else:                  "so"
  let developDir = workDir / "build" / "lib"
  if fileExists(extendedPath(developDir / (ProjectDslRuntimeLibStem & "." &
      dllExt))):
    return developDir
  let installed = dslRuntimeLibDirInLibraryPath(
    getEnv("REPROBUILD_RUNTIME_LIBRARY_PATH"), dllExt,
    proc(path: string): bool = fileExists(extendedPath(path)))
  if installed.len > 0:
    return installed
  developDir

proc buildScratchRoot(workDir, scratchDir: string): string =
  if scratchDir.len > 0:
    scratchDir
  else:
    workDir / "build"

proc runnerSdkMismatchOf(compilerFailure, runnerName, runnerSource: string;
                         recipeImports: openArray[string];
                         workDir: string): string =
  ## The mismatch sentence and record (`engineSdkMismatchMessage`) when the
  ## runner compile's first error lies in the runner itself, on a line other
  ## than the ones importing ``recipeImports``; "" otherwise. Those import
  ## lines are found in the runner's own text (`runnerImportLines`), never
  ## assumed. The SDK named is the tree the compile's library flags came
  ## from (`recipeSdkRoot`, the same resolution `reproLibPathFlags` uses).
  let located = locateRunnerError(compilerFailure, runnerName,
    runnerImportLines(runnerSource, recipeImports))
  if not located.found:
    return ""
  let sdkRoot =
    try: recipeSdkRoot(workDir)
    except CatchableError: ""
  var m = EngineSdkMismatch(
    engineVersion: ReprobuildVersion,
    engineRevision: ReprobuildSourceRevision,
    sdkRoot: sdkRoot,
    missing: missingSymbolOf(located.message),
    firstError: located.text)
  m.enginePath =
    try: publicCliImagePath()
    except CatchableError: ""
  if sdkRoot.len > 0:
    # Best effort: an identity that cannot be read is reported as unknown,
    # never allowed to replace the compile error being explained.
    try:
      m.sdkVersion = reprobuildSourceTreeVersion(sdkRoot)
      m.sdkRevision = checkoutHeadRevision(sdkRoot)
    except CatchableError:
      discard
  engineSdkMismatchMessage(m)

proc extractInterfaceFromModuleBody(modulePath, artifactPath,
                                         stubPath: string;
                                         workDir = getCurrentDir();
                                         scratchDir = "";
                                         requireStub = true;
                                         resourceModule = "";
                                         extraPaths: openArray[string] = [];
                                         consumerRoot = "";
                                         useExtractionCache = true;
                                         recipeRelative = false;
                                         relocationAnchors:
                                           openArray[string] = []):
    ProjectInterfaceArtifact =
  ## The extraction itself. Deliberately NOT exported: the only way to
  ## EXTRACT an interface from outside this module is
  ## ``extractInterfaceFromModule``, which forwards here. Every return of this
  ## body is checked against the installed prefix's compiler (N3,
  ## ``requireUsesAdmitInstalledPrefixNim``): the warm short-circuit checks the
  ## already-published artifact it returns, and a cold extraction checks the
  ## runner's staged output BEFORE anything is published at ``artifactPath`` /
  ## ``stubPath`` or a warm record is written, so a refused extraction leaves
  ## nothing of its own and leaves an earlier, admitted artifact at that path
  ## untouched. A caller inside this module (``liftInterfaceArtifact``) is
  ## therefore checked whether it calls this body or the exported entry.
  ##
  ## This does not cover READING an interface already on disk:
  ## ``readInterfaceArtifact`` is exported, and readers take an artifact from
  ## its path without extracting -- e.g. ``repro_tool_profiles``
  ## (``m9r14fLoadInterfaceToolUses``), ``repro_cli_support``
  ## (``producerInterfaceExecutableNames``) and ``repro_agent_backend/stage``
  ## (its fingerprint only). What they find was
  ## published by an extraction that passed the check under the value of
  ## ``$REPRO_INSTALLED_PREFIX_NIM`` it ran with; nothing re-checks a read
  ## against a different value.
  ##
  ## ``useExtractionCache`` controls the built-in warm short-circuit. It is
  ## ``false`` for exactly one caller: the child of the extraction EDGE.
  ##
  ## That short-circuit is keyed by ``interfaceExtractionFingerprint``, whose
  ## source closure is an import walk of the recipe's TEXT. It therefore
  ## cannot see a dependency the recipe acquires during macro expansion — a
  ## ``dslDeps`` package's own ``repro.nim``, or anything a ``staticExec`` in
  ## a macro reads. When the engine has decided the edge must re-run, it did
  ## so from monitored evidence that DOES see those files; consulting the
  ## narrower key inside the child would then veto the engine's decision and
  ## serve the stale artifact the edge was re-run to replace.
  ## ``consumerRoot`` is the project root the extracted recipe belongs to. It
  ## is handed to the recipe's macro expansion as ``-d:reproConsumerRoot`` so
  ## a macro can resolve a declared dependency against the RIGHT workspace.
  ## Defaults to the process working directory, which is what every direct
  ## (test / bootstrap) caller means. The engine-side caller passes it
  ## EXPLICITLY: once the extraction runs as a build edge it runs in a child
  ## process whose cwd is chosen by the engine, so an ambient
  ## ``getCurrentDir()`` there would name the wrong project — and, because the
  ## value is baked into the compiled recipe, would do so silently.
  ##
  ## TI1 (Project-Provider-Runtime-Protocol.milestones.org) — a producer may
  ## declare a RESOURCE MODULE (e.g. gosti's ``src/gosti/repro/
  ## resources.nim``) that carries its ``resourceType`` blocks, plus the extra
  ## ``--path``s that module's imports need. When ``resourceModule`` is given
  ## the extraction runner ALSO imports that module so its module-init
  ## ``registerResourceTypeInterface`` side effects run before the interface is
  ## projected — so ``publicResources`` reflects the producer's REAL resource
  ## types, not a stub. The resource-module driver closure is producer-side
  ## only (compiled once, here, at lift time). ``extraPaths`` are appended as
  ## ``--path:`` flags for the runner compile.
  var fingerprintContext: InterfaceExtractionContext
  var inputFingerprint: ContentDigest
  if useExtractionCache:
    let probe = interfaceExtractionCacheProbe(modulePath, artifactPath,
      stubPath, workDir, requireStub, resourceModule, extraPaths)
    if probe.artifact.isSome:
      # The warm short-circuit answers without compiling; it is checked here,
      # like a cold extraction below, so no return of this body is unchecked
      # (A15 round-7 verification, 2026-11-07).
      result = probe.artifact.get()
      requireUsesAdmitInstalledPrefixNim(
        result.projectInterface.toolUses.mapIt(it.rawConstraint))
      return
    fingerprintContext = probe.fingerprintContext
    inputFingerprint = probe.inputFingerprint
  else:
    fingerprintContext = interfaceExtractionContext(modulePath, workDir,
      includeReproLibFingerprint = true, resourceModule = resourceModule,
      extraPaths = extraPaths)
    inputFingerprint = interfaceExtractionFingerprint(fingerprintContext)

  let moduleDir = parentDir(modulePath)
  let absoluteModuleDir = parentDir(absolutePath(modulePath))
  # Windows: the extract_runner.nim path is passed verbatim to a child
  # `nim c` invocation, and nim opens it via the non-extended Win32 API,
  # so paths longer than MAX_PATH (260 chars) cause `Error: cannot open
  # …extract_runner.nim`. CMake TryCompile workdirs nested inside the
  # generator's per-build worktree blow past that limit, so prefer the
  # system temp dir for the runner scratch tree on Windows.
  let tempParent = absolutePath(
    when defined(windows):
      getTempDir() / "repro-interface-extract"
    else:
      buildScratchRoot(workDir, scratchDir) / "m7-temp")
  createDir(extendedPath(tempParent))
  # createTempDir uses an atomic create-and-retry loop. PID/timestamp names can
  # collide between threads in one process and make compilers share response
  # files; each extraction instead owns an exclusive writable directory.
  let tempRoot = createTempDir("repro-interface-extract-", "", tempParent)
  defer:
    try:
      removeDir(extendedPath(tempRoot))
    except OSError:
      discard
  # M9.R.14b.2: Pin the recipe import to its absolute path so that
  # ``import repro`` does not resolve through Nim's search path. The
  # generic ``import <moduleName>`` form used to ride on
  # ``--path:moduleDir``, but config.nims at the reprobuild root adds
  # ``switch("path", ".")`` which gives Nim the ROOT ``repro.nim``
  # as a SECOND candidate for the bare ``repro`` module identifier.
  # On any from-source recipe (e.g. ``recipes/packages/source/gcc/``
  # whose own ``repro.nim`` collides on the leaf module name with the
  # workspace root's ``repro.nim``), Nim picked the ROOT — silently
  # extracting the wrong project's interface (projectName = "sh"
  # because the merged registry's first package was the stdlib's
  # ``sh`` package via the system_tools chain, NOT the recipe's
  # ``gccSource``). Downstream this surfaced as "root entry point
  # is missing from provider manifest" because the standard provider
  # could not match the gcc recipe's expected entry point against the
  # extracted root project's interface.
  #
  # An absolute-path quoted import sidesteps the path-search ambiguity
  # entirely. Nim treats ``import "<abs path>"`` as a literal file
  # reference; the per-module symbol scope still gives us the
  # ``registeredPackages()`` set as expected by ``artifactFromRegisteredDsl``.
  let absoluteModulePath = absolutePath(modulePath).replace('\\', '/')
  # TI1: when a producer declares a separate RESOURCE MODULE, import it BEFORE
  # the producer's own module so its ``resourceType`` module-init registrations
  # run and ``artifactFromRegisteredDsl`` sees the real resource types. The
  # ``resourceType`` macro emits a module-init proc calling
  # ``registerResourceTypeInterface``; that side effect only executes if the
  # module is actually imported into the extraction runner's compilation unit.
  var resourceImport = ""
  var absoluteResourceModulePath = ""
  if resourceModule.len > 0:
    absoluteResourceModulePath =
      absolutePath(resourceModule).replace('\\', '/')
    resourceImport = "import \"" & absoluteResourceModulePath & "\"\n"
  # The runner lives OUTSIDE the recipe's tree, in a slot of the shared
  # interface nimcache (see the placement note below the source); it imports
  # the recipe by absolute path (scratch only — the edge's key and record
  # name the recipe relative to its own directory). Nim reads the
  # `config.nims` / `nim.cfg` chain of the MAIN module's directory — the
  # runner's — not the recipe's, and the compile skips the ancestors of that
  # directory (`--skipParentCfg`, below); see
  # Hermetic-Builds-And-Path-Independence.md §"Engine-internal recipe
  # compiles" for what that means for a recipe's configuration.
  let runnerSource =
    "import std/os\n" &
    "import repro_interface_artifacts\n" &
    "import repro_project_dsl\n" &
    "import repro_dsl_stdlib/constructors\n" &
    # The runner, not the recipe, is this compile's main module, so it names
    # the recipe it compiles for before importing it: a ``uses:`` back-edge a
    # sibling reaches then resolves to THIS recipe rather than to another
    # checkout of its repository (`declareRootRecipeOfThisCompile`).
    "static: declareRootRecipeOfThisCompile(\"" & absoluteModulePath & "\")\n" &
    resourceImport &
    "import \"" & absoluteModulePath & "\"\n\n" &
    "let artifact = artifactFromRegisteredDsl(paramStr(3))\n" &
    (if recipeRelative:
       # Source locations travel relative to the recipe.
       "var anchors: seq[string] = @[]\n" &
       "for i in 5 .. paramCount(): anchors.add(paramStr(i))\n" &
       "writeInterfaceArtifactRecipeRelative(paramStr(1), artifact, " &
       "paramStr(4), anchors)\n"
     else:
       "writeInterfaceArtifact(paramStr(1), artifact)\n") &
    "writeNimInterfaceStub(paramStr(2), artifact)\n"
  # A placeholder until the runner's directory is chosen below; it is the
  # module argument, so the nimcache key leaves it out either way.
  const runnerPlaceholder = "\x00extract-runner\x00"
  let runnerBin = tempRoot / "extract_runner"
  let hostFlags = hostCCompilerFlags()
  let libFlags = recipeLibPathFlags(workDir, absoluteModulePath)
  let packagePaths = reproPackagePaths(workDir,
    recipeConfigurationWorkspaceRoots(absoluteModulePath),
    recipeRepositoryRoot(absoluteModulePath))
  let packageFlags = packagePaths.flags
  # The engine's own binary and the consumer's root are handed to the recipe's
  # macro expansion. A macro that needs to resolve a declared dependency calls
  # back through `staticExec` (see `internal resolve-package`) rather than
  # reimplementing workspace lookup: it runs at compile time in a scratch
  # directory and can derive neither on its own -- `getProjectPath` points at
  # that scratch dir, not at the consumer.
  #
  # These are ordinary elements of the compile's ARGV, which is the point:
  # when this compile runs as a monitored build edge the argv IS part of the
  # action key, so a define cannot be added without re-keying the edge. The
  # hand-written nimcache key has no such property -- it never
  # mentioned defines, which is how `-d:reproBin` was once introduced,
  # reached the command line, and still had no effect.
  let effectiveConsumerRoot =
    if consumerRoot.len > 0: absolutePath(consumerRoot) else: getCurrentDir()
  let consumerRootDefine = "--define:reproConsumerRoot=" & effectiveConsumerRoot
  let recipePathFlag = "--path:" & moduleDir
  let interfaceDefines = @[
    "--define:reproInterfaceMode",
    # The path that re-enters this engine, NOT `getAppFilename()`: under the
    # portable Linux launcher that names the glibc loader, so the macro's
    # `staticExec("<loader> internal resolve-package …")` failed, its empty
    # output read as "unresolved", and every `dslDeps:` import was dropped
    # without a diagnostic (`publicCliImagePath` in repro_core/source_root).
    "--define:reproBin=" & publicCliImagePath(),
    # NOT workDir. On the cross-repo producer path workDir comes from
    # `reprobuildLibraryWorkDir()`, which resolves through
    # `currentSourcePath()` and therefore names REPROBUILD's own root -- so
    # `-d:reproConsumerRoot=workDir` handed the macro reprobuild instead of
    # the consumer, and every dependency resolved against the wrong
    # workspace.
    consumerRootDefine,
  ] & engineIdentityDefines() & (if getEnv("REPRO_DSLDEPS_DEBUG").len > 0:
         @["--define:reproDslDepsDebug"] else: @[])
  # The `--nimcache:` argument is filled in once the command is complete: its
  # key folds in every compile option (defines, producer paths), so two
  # configurations never share generated C.
  var command = boundedNimCompileCommand()
  command.add(interfaceDefines)
  command.add(@[
    recipePathFlag,
    "--nimcache:",
    "--out:" & runnerBin,
    runnerPlaceholder
  ])
  command.insert(hostFlags, 2)
  command.insert(externalHashFlags(workDir), 2)
  command.insert(packageFlags, 2)
  command.insert(libFlags, 4)
  # Preserve producer resource/search paths. Selected SDK roots are protected
  # after all recipe/configuration paths have been assembled below; Nim gives
  # a later path precedence, so placement after libFlags alone is not safe.
  var producerPathFlags: seq[string] = @[]
  if resourceModule.len > 0:
    producerPathFlags.add("--path:" & parentDir(absolutePath(resourceModule)))
  for extra in extraPaths:
    if extra.len > 0:
      producerPathFlags.add("--path:" & absolutePath(extra))
  if producerPathFlags.len > 0:
    command.insert(producerPathFlags, 4 + libFlags.len)
  # Diagnostic (opt-in via REPRO_INTERFACE_LIST_CMD): make the otherwise-silent
  # interface `nim c` echo every sub-command (the gcc.exe compile/link lines) it
  # issues. Paired with runCommand's Windows timeout-and-dump-sink, the LAST
  # echoed command in the dump names the exact sub-process that wedged, turning a
  # silent multi-hour hang into an actionable error. Inserted among the flags
  # (index 2), never after the runner, or nim treats it as a second input file.
  if getEnv("REPRO_INTERFACE_LIST_CMD").len > 0:
    command.insert(@["--listCmd"], 2)
  # NO ANCESTOR CONFIGURATION. Nim runs the `nim.cfg` / `config.nims` of
  # every ancestor of the main module's directory, and the main module is the
  # runner, in a slot of the pool or in `tempParent`. None of those ancestors
  # is the recipe's (its chain is applied explicitly below), and they need
  # not be this user's: with the pool under `/tmp`, or under an
  # `XDG_CACHE_HOME` that is, any local user could create `/tmp/config.nims`
  # and have it run as this user on every extraction (reprobuild-pm issue
  # 2026-11-18-interface-extraction-nimcache-pool-lives-in-the-shared-
  # temporary-directory). `--skipParentCfg` leaves the compiler's and the
  # user's own configuration, as before.
  # `--skipProjCfg` likewise leaves out the `nim.cfg` / `config.nims` /
  # `<runner>.nim.cfg` of the runner's own directory, which nothing generates:
  # in the per-binary mode the runner sits in the build's scratch, which the
  # pool's ownership checks do not cover. The search-path script
  # (`<runner>.nims`) is loaded outside both switches (`loadConfigs`,
  # compiler/nimconf.nim), so it still applies.
  command.insert(@["--skipParentCfg", "--skipProjCfg"], 2)
  # The recipe's own configuration chain. The runner, not the recipe, is the
  # main module, so Nim would read the runner directory's `config.nims` /
  # `nim.cfg` chain; the search paths the recipe's chain adds are passed
  # explicitly instead (`recipeConfigSearchPathFlags`). Only the selected SDK
  # roots are reasserted afterwards; recipe-only imports retain these paths.
  let recipeConfigFlags = recipeConfigSearchPathFlags(absoluteModulePath,
    cwd = tempRoot)
  applyRecipeConfigurationSearchPaths(command, workDir, runnerPlaceholder,
    recipeConfigFlags, packagePaths,
    recipeConfigurationWorkspaceRoots(absoluteModulePath),
    recipeRepositoryRoot(absoluteModulePath))
  # WHAT IS LAUNCHED. `command` stays the compile's identity: the nimcache
  # key below is computed from it. What runs is `launch.argv`, which leaves
  # the SDK roots' reassertion pairs to a NimScript beside the runner
  # (`splitSearchPathReassertion`, which argues the search path comes out the
  # same). Spelled on the command line they took about 35,000 characters for
  # an installed SDK, over Windows' 32,767-character process command line
  # (`CreateProcessW` error 206), and they grow with every library the SDK
  # adds. The same launch form is used on every platform.
  #
  # The compile runner's argument-file transport (`--compilerArgsFile`, see
  # `runNimcacheCompilerCommandHeld`) would also carry the long form, but
  # only to a compiler that understands that switch. This compile is often
  # run by the Nim found on PATH -- a catalog projection on a host whose Nim
  # is a stock release does exactly that -- so its launch command stays
  # short enough not to need the transport at all.
  #
  # The runner's name is a digest of its source AND of that script. The
  # runner directory is shared (a slot, or `tempParent`), and Nim pairs a
  # main module with the `.nims` of the same name, so two configurations
  # whose scripts differ must not share a runner name; this also means a
  # runner and its script are published once and never rewritten.
  let launch = splitSearchPathReassertion(command, runnerPlaceholder)
  let runnerName =
    "extract_runner_" &
      (if launch.script.len > 0: fnvHex64([runnerSource, launch.script])
       else: fnvHex64([runnerSource])) & ".nim"
  # WHERE THE NIMCACHE AND THE RUNNER LIVE. By default: a slot of the
  # configuration-keyed pool under `interfaceExtractionNimcacheRoot()` (see
  # the block comment above `InterfaceNimcacheSlotCount` for why the key
  # leaves the recipe out and why that is sound), held exclusively from
  # writing the runner until the compile has finished.
  #
  # The runner's source sits IN the slot, not in the per-extraction scratch
  # tree, because its directory reaches every generated C file: Nim puts
  # `-I<main module directory>` on each C compile and records that command
  # in the file's header comment, and it rebuilds an object whenever its C
  # changes. Measured with the dev-shell Nim: the same main source compiled
  # from another directory of the same depth into one nimcache rebuilt 20 of
  # 20 objects; from the same directory, 0. A runner whose directory follows
  # the scratch tree -- a new action-cache root, an edited recipe -- would
  # recompile the whole library every time even with the nimcache shared.
  #
  # What the runner's directory does NOT supply any more is configuration:
  # Nim would run the config files of every ancestor of the main module's
  # directory, and those are not the recipe's -- nor necessarily this
  # user's -- so the compile passes `--skipParentCfg` (above). The recipe's
  # own chain is applied explicitly above.
  #
  # The runner's name is a digest of its source, which names the recipe by
  # absolute path: two recipes never share a runner or its entry, one recipe
  # always finds its own, and editing a recipe's body changes neither. One
  # file per distinct runner source -- bounded, identifiable from its name.
  #
  # `REPRO_PROVIDER_NIMCACHE_MODE=per-binary` isolates each INVOCATION
  # instead: a nimcache in the private `tempRoot` and the runner beside the
  # other extractions of this scratch tree.
  let perBinary = providerNimcacheMode() == "per-binary"
  var slot: InterfaceNimcacheSlot
  let runnerDir =
    if perBinary:
      tempParent
    else:
      let key = interfaceNimcacheConfigKey(workDir, hostFlags, libFlags,
        interfaceNimcacheKeyedCompileFlags(command, runnerPlaceholder,
          @[recipePathFlag, consumerRootDefine] & recipeConfigFlags))
      slot = acquireInterfaceNimcacheSlot(
        interfaceExtractionNimcacheRoot() / key)
      slot.dir
  # The recipe's sibling-import shims (`usesImportCode`) go to a directory
  # this computation owns, named by selector alone: Hermetic-Builds-And-Path-
  # Independence.md §"Per-computation output directories". Under the
  # recipe-relative edge that is the scratch tree of the identity's staging
  # directory -- the same path for every copy of the recipe, emptied under the
  # identity lock before each run, and an ignored input prefix of the edge.
  # The shims' only content is the absolute path of a sibling the compile
  # then reads, and that read is recorded relative to the recipe. Left in the
  # shared temporary directory, keyed by the consumer's absolute path, they
  # were recorded inputs that named the consumer's location, so another copy
  # of the recipe, or the same one after the temporary directory was wiped,
  # could never hit. Only the recipe-relative child sets it: it is the only
  # caller that runs alone in its process and owns its scratch exclusively.
  let shimDirOverride = recipeRelative
  let priorShimDir = getEnv(SiblingShimDirEnv)
  let hadPriorShimDir = existsEnv(SiblingShimDirEnv)
  # The owned shim directory is also handed to the compiler as a `--path`
  # root (below, after the nimcache key is computed). Nim names a module's C
  # file after its SHORTEST path relative to the project, a `--path` root or
  # a nimble root (`mangleModuleName`), and no root lay near this directory:
  # the shim was named after its path from the runner, which carries the whole
  # action-cache root and the 64-character identity, so a long root made a
  # file name over NAME_MAX (283 bytes at a 120-character root on macOS; a
  # newer compiler does not change that, because the name depends on which
  # roots the compile passes). Relative to its own directory the name is
  # `@prepro_sib_<selector>.nim.c`, whatever the root.
  var shimPathFlag = ""
  if shimDirOverride:
    let shimDir = absolutePath(buildScratchRoot(workDir, scratchDir)) /
      "sibling-shims"
    if dirExists(extendedPath(shimDir)):
      removeDir(extendedPath(shimDir))
    createDir(extendedPath(shimDir))
    putEnv(SiblingShimDirEnv, shimDir)
    shimPathFlag = "--path:" & shimDir
  defer:
    if shimDirOverride:
      if hadPriorShimDir: putEnv(SiblingShimDirEnv, priorShimDir)
      else: delEnv(SiblingShimDirEnv)
  var compileExecution: ProviderCompileExecutionResult
  try:
    let runnerPath = runnerDir / runnerName
    # Published once and compared, never trusted by name
    # (`publishContentNamedFile`). `tempParent`, which no lock covers, can
    # see two extractions derive the same name; the rename keeps that safe.
    template publishOnce(path, content: string) =
      publishContentNamedFile(path, content)
    # The script first: a runner is never compiled without it, whichever
    # extraction published either file.
    let searchPathScript = nimSearchPathScriptPath(runnerPath)
    if launch.script.len > 0:
      publishOnce(searchPathScript, launch.script)
    publishOnce(runnerPath, runnerSource)
    let nimcache =
      if perBinary: tempRoot / "nimcache" else: slot.dir / "nimcache"
    var launchCommand = launch.argv
    for i in 0 ..< launchCommand.len:
      if launchCommand[i] == "--nimcache:":
        launchCommand[i] = "--nimcache:" & nimcache
      elif launchCommand[i] == runnerPlaceholder:
        launchCommand[i] = runnerPath
    if shimPathFlag.len > 0:
      # Added to the command that RUNS, after the nimcache key was derived
      # from `launch.argv`: the directory sits under the identity's scratch,
      # so a key that folded it in would give every identity its own cold
      # nimcache pool slot.
      launchCommand.insert(shimPathFlag, 2)
    # `workDir` is the reprobuild library lookup/fingerprint root. Installed
    # Nix packages deliberately point it at their immutable source closure, so
    # it is not a valid compiler working directory: Nim writes relative linker
    # response files (for example `extract_runner_linkerArgs.txt`) into its
    # process CWD. Keep response files and binaries in the extraction's
    # private directory.
    #
    # This holds for a recipe-relative extraction too, whose EDGE runs in the
    # recipe directory: Nim writes `<runner>_linkerArgs.txt` into its cwd for
    # a long link line and deletes it again. That transient entry in the
    # recipe's root changed the root's mtime, which an editable develop
    # override's identity used to fold into its consumers' action keys
    # (measured: every consumer action missed on the second build). The
    # identity no longer carries the mtime, but a transient entry under a
    # producer channel directory would still move the content digest folded
    # into unobserved consumers' keys (`producerChannelContent`), and the
    # recipe tree is the user's either way. The compiler's private cwd is under the
    # edge's scratch, so its reads stay absolute and the edge's record names
    # them relative to the recipe.
    try:
      compileExecution =
        if perBinary: runInterfaceCompilerCommand(launchCommand, cwd = tempRoot)
        else: runNimcacheCompilerCommandHeld(launchCommand, cwd = tempRoot)
    except OSError as err:
      # The runner's text is the ENGINE's, so a compile error located in the
      # runner itself (not at the recipe's or resource module's import line)
      # means the SDK this compile reads does not provide what this engine's
      # runner calls -- typically an SDK older than the engine. Say so first,
      # and carry the record the gate and `repro lock refresh` read
      # (Unified-Locking-And-Hooks.md §13.5, "An engine the recipe's SDK does
      # not match"); the compiler's own output stays in the message.
      let mismatch = runnerSdkMismatchOf(err.msg, runnerName, runnerSource,
        [absoluteModulePath, absoluteResourceModulePath], workDir)
      if mismatch.len > 0:
        err.msg = mismatch & "\n" & err.msg
      # The reported command lacks the roots the script reasserts; name it,
      # or a failure that depends on them cannot be reproduced from the
      # message.
      if launch.script.len > 0:
        err.msg.add("\n(the compile's SDK search-path reassertion is in " &
          searchPathScript & ")")
      # The pool is shared by every extraction on the host with this
      # configuration, so a failure that comes from its contents rather than
      # from the recipe -- objects a crashed compile left half written, which
      # failed every later link through that slot -- must be traceable to the
      # directory, not only to the recipe.
      if not perBinary:
        err.msg.add("\n(the compile used the shared nimcache " & nimcache &
          ")")
      raise
  finally:
    if not perBinary:
      releaseInterfaceNimcacheSlot(slot)
  let runnerExe = compiledExecutablePath(runnerBin)
  if not fileExists(extendedPath(runnerExe)):
    # `runCommand` already raises on non-zero exit, so reaching this branch
    # means the compiler reported success (typically `[SuccessX]`) but did
    # not actually write the binary. This has been observed under
    # fork/resource pressure with certain Nim/clang-wrapper combinations.
    # Capture a directory listing to make the missing-output state visible
    # for future triage instead of just claiming the file is absent.
    let runnerExeDir = runnerExe.splitPath.head
    var listing = ""
    try:
      let lsExec = runCommand(@["ls", "-la", runnerExeDir])
      listing = lsExec.output
    except CatchableError as ex:
      listing = "(failed to list " & runnerExeDir & ": " & ex.msg & ")"
    raise newException(IOError,
      "interface extraction runner was not compiled (exit=" &
        $compileExecution.exitCode &
        ", compiler reported success but produced no binary): " &
        runnerExe & "\ncompiler output:\n" & compileExecution.output &
        "\ndirectory listing of " & runnerExeDir & ":\n" & listing)
  # Windows, and Linux under the portable release archive: the runner dlopens
  # clingo (and more) by leaf name and lives in a temp tree with no libraries
  # of its own. See the proc's docstring and `portableReleaseLibDir`.
  stageHostDynlibsBesideBinary(parentDir(runnerExe))
  ensureExecutable(runnerExe)
  # The runner writes BESIDE the destination, and nothing reaches the
  # destination until the recipe's `uses: nim` is admitted (N3,
  # `requireUsesAdmitInstalledPrefixNim`). Exported readers read an interface
  # from its path without extracting, so a refused extraction must leave no
  # artifact, stub or warm record of its own there, and must not clobber the
  # one an earlier, admitted extraction published (A15 round-6 verification,
  # 2026-11-07). The content does not depend on the path it is written to.
  let stagedArtifact = artifactPath & ".pending"
  let stagedStub =
    if stubPath.len > 0: stubPath & ".pending"
    else: tempRoot / "unrequested-stub.nim"
  proc dropStaged() =
    for path in [stagedArtifact, stagedStub]:
      try:
        if fileExists(extendedPath(path)): removeFile(extendedPath(path))
      except OSError:
        discard
  dropStaged()
  var runnerArgs = @[
    runnerExe,
    absolutePath(stagedArtifact),
    absolutePath(stagedStub),
    absoluteModulePath]
  if recipeRelative:
    runnerArgs.add(absoluteModuleDir)
    for anchor in relocationAnchors:
      runnerArgs.add(anchor)
  try:
    # Under the portable Linux release the runner starts through the bundled
    # loader, so it can load the release's clingo on a host glibc older than
    # the release's (`portableReleaseHelperArgv`).
    let execution = runCommand(portableReleaseHelperArgv(runnerArgs,
      cwd = tempRoot), cwd = tempRoot)
    if not fileExists(extendedPath(stagedArtifact)):
      raise newException(IOError,
        "interface extraction did not write artifact: " & artifactPath &
          "\n" & execution.output)
    let staged =
      if recipeRelative: readInterfaceArtifactRebased(stagedArtifact,
        absoluteModuleDir)
      else: readInterfaceArtifact(stagedArtifact)
    requireUsesAdmitInstalledPrefixNim(
      staged.projectInterface.toolUses.mapIt(it.rawConstraint))
    moveFile(extendedPath(stagedArtifact), extendedPath(artifactPath))
    if stubPath.len > 0 and fileExists(extendedPath(stagedStub)):
      moveFile(extendedPath(stagedStub), extendedPath(stubPath))
  finally:
    dropStaged()
  result =
    if recipeRelative: readInterfaceArtifactRebased(artifactPath,
      absoluteModuleDir)
    else: readInterfaceArtifactWithWarm(artifactPath)
  writeFile(extendedPath(interfaceExtractionCachePath(artifactPath)), toHex(
      inputFingerprint.bytes))
  writeInterfaceExtractionCacheRecord(artifactPath, fingerprintContext,
    inputFingerprint)

proc extractInterfaceFromModule*(modulePath, artifactPath, stubPath: string;
                                 workDir = getCurrentDir();
                                 scratchDir = "";
                                 requireStub = true;
                                 resourceModule = "";
                                 extraPaths: openArray[string] = [];
                                 consumerRoot = "";
                                 useExtractionCache = true;
                                 recipeRelative = false;
                                 relocationAnchors: openArray[string] = [];
                                 buildProjectRoot = ""):
    ProjectInterfaceArtifact =
  ## ``buildProjectRoot``: the project the build is for, when ``modulePath``
  ## is the recipe of one of its cross-repo producers
  ## (`withBuildProjectRoot`); "" otherwise.
  ##
  ## Extract the project interface of ``modulePath`` (see
  ## ``extractInterfaceFromModuleBody``), then refuse it when the
  ## installed prefix's compiler compiles recipes in this process and the
  ## recipe's own ``uses: nim`` range excludes that release
  ## (reprobuild-pm Distribution-And-Packaging.md §5.3, amendment N3,
  ## approved by Zahary Karadjov, 2026-11-04;
  ## ``repro_core/installed_prefix_nim.requireUsesAdmitInstalledPrefixNim``).
  ##
  ## Reading ``$REPRO_INSTALLED_PREFIX_NIM`` here also makes it a monitored
  ## input of the build engine's interface edge, so a cached record of that
  ## edge answers only a run with the same value; the edge needs no check of
  ## its own.
  ##
  ## Every extraction route reaches the extractor through here -- the build
  ## engine's interface edge and its helper process, the dev-env engine,
  ## catalog publication, the home-apply catalog projection and
  ## ``liftInterfaceArtifact`` -- so the check is a property of EXTRACTING an
  ## interface, not a step each caller has to remember (A15 round-4
  ## verification, 2026-11-07, found a text-scanning guard that a
  ## ``when false:`` or a new direct call slipped past). It is not a
  ## property of reading one: see ``extractInterfaceFromModuleBody``, which
  ## checks every artifact it returns, warm or cold, so this entry makes no
  ## check of its own.
  withBuildProjectRoot(buildProjectRoot):
    result = extractInterfaceFromModuleBody(modulePath, artifactPath,
      stubPath, workDir, scratchDir, requireStub, resourceModule, extraPaths,
      consumerRoot, useExtractionCache, recipeRelative, relocationAnchors)

proc providerFingerprintFor*(inputSources: openArray[string];
                             interfaceFingerprint: ContentDigest;
                             workDir = getCurrentDir();
                             libFingerprint = ""): ContentDigest =
  ## ``libFingerprint``: ``reproLibSourceFingerprint(workDir)`` when the
  ## caller already has it.
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.providerSources.v2")
  payload.writeDigest(interfaceFingerprint)
  payload.writeString(
    if libFingerprint.len > 0: libFingerprint
    else: reproLibSourceFingerprint(workDir))
  for path in inputSources:
    payload.writeString(path)
    let content = toBytes(readFile(extendedPath(path)))
    payload.writeU64Le(uint64(content.len))
    payload.add(content)
  blake3DomainDigest(payload, hdActionFingerprint)

# ---------------------------------------------------------------------
# RP1 — Provider-Runtime-Protocol v1 first-class identities.
#
# ``Provider-Runtime-Protocol-v1.md`` §1 pins the exact structure of the
# two provider-edge identities. The pre-RP1 code already hashed a
# ``providerFingerprint`` (source-based) and an ``actionFingerprint``
# (compile-command-based) — those remain the on-disk artifact/freshness
# key and are UNCHANGED here so existing artifacts keep round-tripping.
#
# RP1 layers the *named* v1 identities ON TOP:
#
#   ProviderArtifactId = hash(
#     providerProtocolVersion, frontendRuntimeIdentity,
#     projectSourceSemanticIdentity, generatedEntryPointIds+bodyHashes,
#     providerImplementationImports, publicDependencyInterfaceFingerprints,
#     providerCompileOptions)
#
#   ProviderCompileActionKey = hash(
#     "compile-provider", ProviderArtifactId, nimCompilerIdentity,
#     canonicalSourceInputPaths, declaredProviderCompileInputs)
#
# The ProviderCompileActionKey becomes the engine edge's action key so a
# rebuild with an unchanged key is a cache HIT and — crucially — two
# consumers whose lock resolves the SAME dependency version compute the
# SAME ProviderArtifactId (because ``publicDependencyInterfaceFingerprints``
# and the source semantic identity coincide) and therefore bind the SAME
# cached binary. The interface-vs-provider fingerprint SPLIT (a private
# impl edit NOT re-keying downstream) is deferred to RP6; v1 includes
# ``publicDependencyInterfaceFingerprints`` in the key but does not yet
# split private-impl edits out of ``projectSourceSemanticIdentity``.

const
  ProviderProtocolVersionMirror* = 2'u32
    ## Mirrors ``repro_provider_runtime/types.nim``'s
    ## ``ProviderProtocolVersion``. Held as a local const so the identity
    ## layer does not take a build-graph dependency on the runtime library
    ## (which would form a cycle once RP2 wires the session launcher). Kept
    ## in sync by hand and checked by
    ## ``tests/integration/t_provider_session_protocol_is_isolated_from_recipe_output.nim``.
    ## It MUST move with the wire version: ProviderArtifactId hashes it, and
    ## a stale value would let an engine reuse a cached provider that speaks
    ## the previous wire, which then fails every handshake.

var cachedNimCompilerIdentity = ""
var cachedNimCompilerIdentityPath = ""
  ## The compiler ``cachedNimCompilerIdentity`` describes. The identity is
  ## cached per COMPILER, not per process, for the reason ``nimCompilerPath``
  ## re-reads ``REPRO_NIM_COMPILER``.

proc nimCompilerIdentity*(): string =
  ## Canonical identity of the Nim frontend used to compile providers:
  ## the resolved compiler path plus its ``--version`` banner. Feeds
  ## ``ProviderCompileActionKey`` so a compiler swap re-keys the compile
  ## edge. Cached per compiler path, so one process compiling for two
  ## projects with different pinned compilers keys each one correctly.
  let path = nimCompilerPath()
  if cachedNimCompilerIdentity.len > 0 and cachedNimCompilerIdentityPath == path:
    return cachedNimCompilerIdentity
  var banner = ""
  try:
    banner = runCommand(@[path, "--version"]).output.splitLines()[0].strip()
  except CatchableError:
    banner = ""
  cachedNimCompilerIdentity = path & "\n" & banner
  cachedNimCompilerIdentityPath = path
  cachedNimCompilerIdentity

proc frontendRuntimeIdentity*(workDir = getCurrentDir()): string =
  ## Identity of the frontend/runtime the provider binary links against —
  ## the reprobuild DSL runtime source set. A change to the runtime
  ## re-materializes every provider. Reuses the existing lib-source
  ## fingerprint so it stays consistent with ``providerFingerprintFor``.
  reproLibSourceFingerprint(workDir)

proc commonSourceRoot(paths: openArray[string]): string =
  ## The longest shared directory prefix of the given normalized source
  ## paths. Used to make ``projectSourceSemanticIdentity`` content- and
  ## LAYOUT-addressed rather than absolute-path-addressed, so two consumers
  ## in different directories whose source closures are byte-identical and
  ## laid out identically converge on the same semantic identity (the RP1
  ## sharing property).
  if paths.len == 0:
    return ""
  var prefix = parentDir(normalizedStampPath(paths[0]))
  for i in 1 ..< paths.len:
    let dir = parentDir(normalizedStampPath(paths[i]))
    while prefix.len > 0 and not (dir == prefix or
        dir.startsWith(prefix & "/")):
      let up = parentDir(prefix)
      if up == prefix:
        prefix = ""
        break
      prefix = up
  prefix

proc projectSourceSemanticIdentity*(inputSources: openArray[string];
                                    sourceNames: openArray[string] = []):
    ContentDigest =
  ## The semantic identity of the project's own provider source closure:
  ## the ordered (root-relative path, content) set of the ``.nim`` sources
  ## compiled into the provider. Paths are made relative to the closure's
  ## common root so the identity is content-addressed, not tied to a
  ## consumer's absolute working directory — this is what lets two
  ## consumers of the same dependency version converge on the same
  ## ``ProviderArtifactId`` (the RP1 sharing property). In v1 this is the
  ## whole source closure; RP6 will split the private-impl portion out so
  ## it does not re-key downstream.
  ##
  ## ``sourceNames``, when given (one per source), are the names the
  ## identity uses instead: a recipe-relative provider compile passes each
  ## source as it names it relative to the recipe (``relocatableName``), so
  ## a closure reaching ``../shared`` does not fold the name of the recipe's
  ## own directory into the identity.
  var normalized: seq[string] = @[]
  for path in inputSources:
    normalized.add(normalizedStampPath(path))
  let root = commonSourceRoot(normalized)
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.projectSourceSemanticIdentity.v1")
  for i, path in normalized:
    let relPath =
      if sourceNames.len == normalized.len: sourceNames[i]
      elif root.len > 0 and path == root: extractFilename(path)
      elif root.len > 0 and path.startsWith(root & "/"):
        path[root.len + 1 .. ^1]
      else: extractFilename(path)
    payload.writeString(relPath)
    let content = toBytes(readFile(extendedPath(path)))
    payload.writeU64Le(uint64(content.len))
    payload.add(content)
  blake3DomainDigest(payload, hdActionFingerprint)


# ---------------------------------------------------------------------------
# Shared-Development-Services §4.3's STALE-LIFT PRECONDITION — the recorded
# provenance of a lifted interface artifact.
#
# §4.3 (the block added 2026-10-11): "Before comparing, establish that the
# owner's artifact corresponds to the owner's current definition. If it cannot
# be established -- the artifact is older than the definition, or its
# provenance is unknown -- the decision REFUSES and says the lift is stale,
# naming what to re-run. It does not fall through to 'fingerprint equal'."
#
# WHAT IS RECORDED, AND WHY IT IS THIS AND NOT ONE OF THE THINGS ALREADY HERE.
#
# The recorded value is `projectSourceSemanticIdentity` over the recipe's own
# import closure: the ordered (root-relative path, content) set. It is a PURE
# FUNCTION OF THE OWNER'S DEFINITION -- no absolute path, no `workDir`, no
# compiler identity, no reprobuild library fingerprint -- which is the one
# property the check needs, because the side that RE-ESTABLISHES it is a
# DIFFERENT PROCESS ON A DIFFERENT HOST CONFIGURATION (a consumer's `repro
# up`, reading an artifact the owner's `repro dev-env` wrote).
#
# Three records in this file were candidates and each loses on exactly that
# property:
#
#   * `<artifact>.inputs` / `interfaceExtractionFingerprint` folds in the
#     absolute `modulePath`, the `workDir` (a read-only `/nix/store` path for
#     an installed engine), `nimCompilerPath()`, `libPathFlags` and
#     `reproLibSourceFingerprint`. A consumer recomputing it gets a different
#     digest for ENGINE reasons alone, so every fresh artifact would refuse as
#     stale.
#   * `<artifact>.liftkey` / `interfaceLiftActionKey` has the same defect
#     (`nimCompilerIdentity`, `frontendRuntimeIdentity(workDir)`,
#     `InterfaceFormatVersion`) and is additionally written ONLY by
#     `liftInterfaceArtifact` -- the TI2 typed-contract path -- never by the
#     extraction edge that writes `.repro/dev-env/<segment>/` and
#     `.repro/build/<target>/`, which are the two directories the consumer's
#     resolver actually enumerates.
#   * `<artifact>.inputs.meta`'s `sourceStamps` ARE definition-only, but they
#     are mtime+size stamps rather than content, so a `git checkout` that
#     rewrites mtimes without changing content reports a FALSE stale and a
#     `cp -p` restore reports a FALSE fresh. They are also a private type with
#     a private decoder, and -- measured at `8b39340a0` in this checkout --
#     `.repro/dev-env/default/` carries NEITHER `.inputs` NOR `.inputs.meta`
#     while `.repro/build/repro/` carries both, because the relocatable
#     extraction edge writes its outputs under the action-cache root and only
#     the ARTIFACT and the STUB are copied to the caller's path.
#
# So the stamp is written beside the caller's artifact copy, by whichever
# process publishes those bytes.
#
# IT IS WRITTEN ONLY WHERE THE BYTES ARE PRODUCED OR REPUBLISHED FROM THOSE
# SOURCES, AND THERE IS DELIBERATELY NO `ensure...` VARIANT. A proc that
# stamped an artifact it merely FOUND on disk would compute the identity of
# the CURRENT sources and record it against an OLD artifact -- which is
# precisely the silent attach §4.3 exists to prevent, performed by the
# freshness check itself. If a reader wants such a proc, the answer is no.
# ---------------------------------------------------------------------------

const
  InterfaceProvenanceSchemaId* = "reprobuild.interface-provenance.v1"
    ## First line of the sidecar, verbatim. A sidecar whose first line is
    ## anything else is UNKNOWN provenance, never "assume current": a
    ## schema change is a re-lift, and reading an unknown layout
    ## optimistically is how a stale record gets treated as a fresh one.

type
  InterfaceArtifactProvenance* = object
    ## What a lifted interface artifact was lifted FROM, as recorded
    ## beside it.
    recipeFileName*: string
      ## The recipe's BASENAME (`repro.nim` / `reprobuild.nim`), not its
      ## path. A path would make the record false in every other
      ## worktree of the same project, and the consumer resolves the
      ## recipe from the owner's directory anyway.
    resourceModule*: string
      ## The separate resource module's path RELATIVE TO THE RECIPE'S
      ## DIRECTORY, or "" when the recipe declared none. Relative and not
      ## a basename, because the TI2 producer shape puts it in a
      ## subdirectory (`<root>/repro/resources.nim`) and a basename would
      ## not resolve. Carried because it CHANGES THE CLOSURE: a
      ## re-establishment that ignored it would walk a different source
      ## set than the lift did and report a difference that is an
      ## artefact of the walk.
    extraPaths*: seq[string]
      ## The extra `--path` search roots, recipe-relative, same reason.
    includeSiblingSources*: bool
      ## Which `discoverNimSources` census produced the closure. Same
      ## reason again, and it is the one of the four that is a BOOL --
      ## so a default-constructed record silently claims `false`, which
      ## is why `readInterfaceArtifactProvenance` refuses a sidecar that
      ## does not state it.
    closureIdentity*: string
      ## Lowercase hex of `projectSourceSemanticIdentity` over that
      ## closure. THE comparand.
    sourceDigests*: seq[tuple[path, digest: string]]
      ## Per-source (root-relative path, content digest). Diagnostics
      ## only -- the comparand above is the single value that decides --
      ## and they exist so a refusal can NAME the source that moved
      ## instead of saying only that something did.

proc interfaceArtifactProvenancePath*(artifactPath: string): string =
  ## The sidecar's path. Named `.provenance` rather than reusing one of
  ## the freshness sidecars because it answers a different question: the
  ## others decide whether the ENGINE should re-run the lift, this one
  ## decides whether a THIRD PARTY may compare against the result.
  artifactPath & ".provenance"

proc recipeClosureSourceDigests*(modulePath: string;
                                 resourceModule = "";
                                 extraPaths: openArray[string] = [];
                                 includeSiblingSources = false):
    tuple[identity: string; sources: seq[tuple[path, digest: string]]] =
  ## The owner's definition, as a single comparand plus the per-source
  ## detail a diagnostic needs.
  ##
  ## The closure is RE-DISCOVERED rather than read from a recorded list,
  ## and that is the point: adding an import adds a file, so a check that
  ## re-hashed only the files the record names could not see a definition
  ## grow. The recorded list is compared against this one for NAMING, not
  ## for membership.
  # The same closure the lift keys (``interfaceLiftSources``), declared
  # packages included, so the provenance and the lift cannot disagree on
  # what the definition is.
  let sources = interfaceLiftSources(modulePath, resourceModule, extraPaths,
    includeSiblingSources)
  result.identity =
    toHex(projectSourceSemanticIdentity(sources).bytes).toLowerAscii()
  let root = commonSourceRoot(sources)
  for path in sources:
    let relPath =
      if root.len > 0 and path == root: extractFilename(path)
      elif root.len > 0 and path.startsWith(root & "/"):
        path[root.len + 1 .. ^1]
      else: extractFilename(path)
    let content =
      if fileExists(extendedPath(path)): readFile(extendedPath(path))
      else: ""
    result.sources.add((path: relPath,
      digest: toHex(blake3DomainDigest(toBytes(content),
        hdActionFingerprint).bytes).toLowerAscii()))

proc renderInterfaceArtifactProvenance*(value: InterfaceArtifactProvenance):
    string =
  ## The sidecar's bytes. A line-oriented text format rather than JSON so
  ## this module takes no new import, and strictly keyed so an unknown
  ## line is a refusal rather than a field quietly ignored.
  var lines = @[InterfaceProvenanceSchemaId,
    "recipe " & value.recipeFileName,
    "resource-module " & (if value.resourceModule.len == 0: "-"
                          else: value.resourceModule),
    "sibling-sources " & (if value.includeSiblingSources: "1" else: "0"),
    "closure-identity " & value.closureIdentity]
  for extra in value.extraPaths:
    lines.add("extra-path " & extra)
  for src in value.sourceDigests:
    lines.add("source " & src.digest & " " & src.path)
  lines.join("\n") & "\n"

proc parseInterfaceArtifactProvenance*(text: string):
    Option[InterfaceArtifactProvenance] =
  ## `none` means UNKNOWN PROVENANCE, in every failure mode: a wrong
  ## schema line, a missing required key, an unknown key, a malformed
  ## `source` row. There is no partial success, because a partially
  ## understood record is one whose comparand might have come from a
  ## different scheme.
  var value = InterfaceArtifactProvenance()
  var sawRecipe = false
  var sawResourceModule = false
  var sawSibling = false
  var sawIdentity = false
  var first = true
  for rawLine in text.splitLines():
    let line = rawLine.strip()
    if first:
      first = false
      if line != InterfaceProvenanceSchemaId:
        return none(InterfaceArtifactProvenance)
      continue
    if line.len == 0:
      continue
    let sep = line.find(' ')
    if sep <= 0:
      return none(InterfaceArtifactProvenance)
    let key = line[0 ..< sep]
    let rest = line[sep + 1 .. ^1].strip()
    case key
    of "recipe":
      if sawRecipe or rest.len == 0: return none(InterfaceArtifactProvenance)
      value.recipeFileName = rest
      sawRecipe = true
    of "resource-module":
      if sawResourceModule: return none(InterfaceArtifactProvenance)
      value.resourceModule = (if rest == "-": "" else: rest)
      sawResourceModule = true
    of "sibling-sources":
      if sawSibling or rest notin ["0", "1"]:
        return none(InterfaceArtifactProvenance)
      value.includeSiblingSources = rest == "1"
      sawSibling = true
    of "closure-identity":
      if sawIdentity or rest.len == 0: return none(InterfaceArtifactProvenance)
      value.closureIdentity = rest
      sawIdentity = true
    of "extra-path":
      if rest.len == 0: return none(InterfaceArtifactProvenance)
      value.extraPaths.add(rest)
    of "source":
      let gap = rest.find(' ')
      if gap <= 0: return none(InterfaceArtifactProvenance)
      value.sourceDigests.add((path: rest[gap + 1 .. ^1].strip(),
        digest: rest[0 ..< gap]))
    else:
      # An unknown key is UNKNOWN PROVENANCE, not a field to skip. A
      # writer that added a key this reader does not understand may well
      # have changed what `closure-identity` means.
      return none(InterfaceArtifactProvenance)
  if not (sawRecipe and sawResourceModule and sawSibling and sawIdentity):
    return none(InterfaceArtifactProvenance)
  some(value)

proc readInterfaceArtifactProvenance*(artifactPath: string):
    Option[InterfaceArtifactProvenance] =
  ## The recorded provenance of the artifact at `artifactPath`, or `none`
  ## when there is none to read. ABSENT AND UNREADABLE ARE THE SAME
  ## ANSWER and it is `none`: both are "cannot be established", which
  ## §4.3 makes a refusal.
  let path = interfaceArtifactProvenancePath(artifactPath)
  if not fileExists(extendedPath(path)):
    return none(InterfaceArtifactProvenance)
  try:
    parseInterfaceArtifactProvenance(readFile(extendedPath(path)))
  except CatchableError:
    none(InterfaceArtifactProvenance)

proc writeInterfaceArtifactProvenance*(artifactPath, modulePath: string;
                                       resourceModule = "";
                                       extraPaths: openArray[string] = [];
                                       includeSiblingSources = false) =
  ## Record what the artifact just published at `artifactPath` was lifted
  ## from. Call this ONLY from a site that produced or republished those
  ## bytes from `modulePath`'s closure -- see this section's header for
  ## why there is no `ensure` variant.
  ##
  ## A failure to write is swallowed, exactly as
  ## `writeInterfaceExtractionCacheRecord` swallows its own: the artifact
  ## is still correct, and the consequence of a missing sidecar is a
  ## REFUSAL naming the re-lift rather than a silent attach. That is the
  ## safe direction, and it is the reason this write is allowed to be
  ## best-effort at all.
  try:
    # RECORDED RELATIVE TO THE RECIPE'S OWN DIRECTORY, not as a basename.
    #
    # A basename was the first spelling and it is wrong for the shape
    # this repository actually uses: the TI2 separate-resource-module
    # producer puts its module at `<root>/repro/resources.nim`, whose
    # basename resolves to `<root>/resources.nim` -- a file that does
    # not exist, so every such producer would answer "provenance
    # unknown" and refuse. Relative keeps the record true in any
    # worktree AND resolvable by the reader.
    #
    # A path that is NOT under the recipe's directory falls back to its
    # basename, which the reader will not find and will answer UNKNOWN
    # PROVENANCE for -- a refusal naming the re-lift. That is the safe
    # direction and it is a LIMIT, not a design: an out-of-tree resource
    # module or extra path is not re-establishable from the owner's
    # directory alone, and inventing an absolute path here would make
    # the record false in every other checkout.
    let recipeDir = parentDir(normalizedStampPath(modulePath))
    proc recipeRelative(path: string): string =
      let normalized = normalizedStampPath(path)
      if recipeDir.len > 0 and normalized.startsWith(recipeDir & "/"):
        normalized[recipeDir.len + 1 .. ^1]
      else:
        extractFilename(normalized)
    var extras: seq[string] = @[]
    for extra in extraPaths:
      if extra.len > 0:
        extras.add(recipeRelative(extra))
    let closure = recipeClosureSourceDigests(modulePath, resourceModule,
      extraPaths, includeSiblingSources)
    writeFile(extendedPath(interfaceArtifactProvenancePath(artifactPath)),
      renderInterfaceArtifactProvenance(InterfaceArtifactProvenance(
        recipeFileName: extractFilename(normalizedStampPath(modulePath)),
        resourceModule:
          if resourceModule.len == 0: ""
          else: recipeRelative(resourceModule),
        extraPaths: extras,
        includeSiblingSources: includeSiblingSources,
        closureIdentity: closure.identity,
        sourceDigests: closure.sources)))
  except CatchableError:
    discard

proc computeProviderArtifactId*(
    inputSources: openArray[string];
    interfaceFingerprint: ContentDigest;
    generatedEntryPointIds: openArray[string] = [];
    entryPointBodyHashes: openArray[string] = [];
    providerImplementationImports: openArray[string] = [];
    publicDependencyInterfaceFingerprints: openArray[string] = [];
    providerCompileOptions: openArray[string] = [];
    workDir = getCurrentDir();
    sourceNames: openArray[string] = [];
    frontendIdentity = ""): ContentDigest =
  ## The v1 ``ProviderArtifactId`` (Provider-Runtime-Protocol-v1.md §1).
  ## ``frontendIdentity``: ``frontendRuntimeIdentity(workDir)`` when the
  ## caller already has it.
  ##
  ## ``publicDependencyInterfaceFingerprints`` is the SHARING key: two
  ## consumers whose lock resolves the same dependency version pass the
  ## same fingerprints here and — with identical source semantic identity —
  ## compute the same id, hence bind the same cached artifact.
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.providerArtifactId.v1")
  payload.writeU32Le(ProviderProtocolVersionMirror)
  payload.writeString(
    if frontendIdentity.len > 0: frontendIdentity
    else: frontendRuntimeIdentity(workDir))
  payload.writeDigest(projectSourceSemanticIdentity(inputSources, sourceNames))
  # The interface fingerprint is the project's own public-signature
  # identity; carried so an interface-only change re-keys the artifact.
  payload.writeDigest(interfaceFingerprint)
  var entryIds = @generatedEntryPointIds
  entryIds.sort(system.cmp[string])
  payload.writeStringSeq(entryIds)
  var bodyHashes = @entryPointBodyHashes
  bodyHashes.sort(system.cmp[string])
  payload.writeStringSeq(bodyHashes)
  var imports = @providerImplementationImports
  imports.sort(system.cmp[string])
  payload.writeStringSeq(imports)
  # Public dependency interface fingerprints are order-normalized so two
  # consumers that list the same deps in different orders still converge.
  var depFingerprints = @publicDependencyInterfaceFingerprints
  depFingerprints.sort(system.cmp[string])
  payload.writeStringSeq(depFingerprints)
  var compileOptions = @providerCompileOptions
  compileOptions.sort(system.cmp[string])
  payload.writeStringSeq(compileOptions)
  blake3DomainDigest(payload, hdActionFingerprint)

proc computeProviderCompileActionKey*(
    providerArtifactId: ContentDigest;
    canonicalSourceInputPaths: openArray[string];
    declaredProviderCompileInputs: openArray[string] = []): ContentDigest =
  ## The v1 ``ProviderCompileActionKey`` (Provider-Runtime-Protocol-v1.md
  ## §1) — the engine edge's action key. Keyed by ``nimCompilerIdentity``
  ## so a compiler swap forces a recompile even when the artifact id is
  ## unchanged.
  var payload: seq[byte] = @[]
  payload.writeString("compile-provider")
  payload.writeDigest(providerArtifactId)
  payload.writeString(nimCompilerIdentity())
  var sourcePaths: seq[string] = @[]
  for path in canonicalSourceInputPaths:
    sourcePaths.add(normalizedStampPath(path))
  sourcePaths.sort(system.cmp[string])
  payload.writeStringSeq(sourcePaths)
  var declared: seq[string] = @[]
  for path in declaredProviderCompileInputs:
    declared.add(normalizedStampPath(path))
  declared.sort(system.cmp[string])
  payload.writeStringSeq(declared)
  blake3DomainDigest(payload, hdActionFingerprint)

proc providerFreshnessCachePath(artifactPath: string): string =
  artifactPath & ".inputs"

proc writeProviderFreshnessCacheRecord(artifactPath, modulePath: string;
                                       workDir: string;
                                       artifact: ProviderCompileArtifact) =
  let record = ProviderFreshnessCacheRecord(
    modulePath: normalizedStampPath(modulePath),
    workDir: normalizedStampPath(workDir),
    outputBinaryPath: normalizedStampPath(artifact.outputBinaryPath),
    sourceStamps: fileStamps(artifact.inputSources),
    reproLibStamps: reproLibStampsForCache(workDir),
    outputBinaryStamp: fileStamp(artifact.outputBinaryPath),
    interfaceFingerprint: artifact.interfaceFingerprint,
    providerFingerprint: artifact.providerFingerprint,
    reproLibFingerprint: reproLibSourceFingerprint(workDir),
    outputBinaryFingerprint: artifact.outputBinaryFingerprint)
  try:
    writeFile(extendedPath(providerFreshnessCachePath(artifactPath)),
      toByteString(encodeProviderFreshnessCacheRecord(record)))
  except CatchableError:
    discard

proc readProviderFreshnessCacheRecord(path: string):
    Option[ProviderFreshnessCacheRecord] =
  if not fileExists(extendedPath(path)):
    return none(ProviderFreshnessCacheRecord)
  try:
    return some(decodeProviderFreshnessCacheRecord(fromByteString(readFile(extendedPath(path)))))
  except CatchableError:
    return none(ProviderFreshnessCacheRecord)

proc providerFreshnessRecordMatches(record: ProviderFreshnessCacheRecord;
                                    modulePath, outputBinaryPath: string;
                                    workDir: string;
                                    inputSources: openArray[string];
                                    interfaceFingerprint,
                                    providerFingerprint,
                                    outputBinaryFingerprint: ContentDigest): bool =
  (modulePath.len == 0 or record.modulePath == normalizedStampPath(modulePath)) and
    record.workDir == normalizedStampPath(workDir) and
    record.outputBinaryPath == normalizedStampPath(outputBinaryPath) and
    record.interfaceFingerprint == interfaceFingerprint and
    record.providerFingerprint == providerFingerprint and
    record.reproLibFingerprint.len > 0 and
    record.outputBinaryFingerprint == outputBinaryFingerprint and
    record.sourceStamps == fileStamps(inputSources) and
    record.reproLibStamps == reproLibStampsForCache(workDir) and
    record.outputBinaryStamp == fileStamp(outputBinaryPath)

proc cachedProviderFreshnessByMetadata(artifactPath, modulePath,
                                       outputBinaryPath: string;
                                       workDir: string;
                                       inputSources: openArray[string];
                                       cached: ProviderCompileArtifact):
    bool =
  let record = readProviderFreshnessCacheRecord(
    providerFreshnessCachePath(artifactPath))
  if record.isNone:
    return false
  providerFreshnessRecordMatches(record.get(), modulePath, outputBinaryPath,
    workDir, inputSources, cached.interfaceFingerprint, cached.providerFingerprint,
    cached.outputBinaryFingerprint)

proc normalizedProviderOutputPath*(outputBinaryPath: string): string =
  # On Windows, the Nim compiler emits executables with a .exe suffix even
  # when `--out:` is given without one. Normalize the requested path so the
  # rest of the pipeline (cache lookup, startProcess) sees the real artifact
  # location. ExeExt is "" on POSIX so this is a no-op there.
  when defined(windows):
    if outputBinaryPath.endsWith("." & ExeExt) or ExeExt.len == 0:
      outputBinaryPath
    else:
      outputBinaryPath & "." & ExeExt
  else:
    outputBinaryPath

proc providerCompileIgnoredInputPrefixes*(scratchDir = "";
                                          cacheHome = ""): seq[string] =
  ## Prefixes the provider-compile edge's monitor must NOT record as inputs.
  ##
  ## The compile reads back what it just wrote into its own derived state: the
  ## Nim incremental cache (`<user-cache>/repro-nimcache-provider/<key>`) and the
  ## per-recipe scratch tree. Recording those as inputs is wrong twice over:
  ##
  ##   * the nimcache is SHARED by key across recipes and across `repro`
  ##     sessions on purpose (cross-recipe `.o` reuse), so any OTHER provider
  ##     compile that lands in the same directory rewrites files this edge
  ##     recorded — and a warm build that changed nothing then misses its cache
  ##     nondeterministically, depending only on what else ran;
  ##   * the scratch tree contains freshly created directories that do not even
  ##     exist on the next run.
  ##
  ## Everything here is machine-local derived state. The real inputs — the
  ## recipe, the reprobuild libs, the toolchain, the config files — live
  ## elsewhere and stay recorded. This mirrors the identical treatment the
  ## interface-extraction edge gives its own scratch (`extractInterfaceEdge`).
  ## `cacheHome` is the nimcache base the edge's launch names
  ## (`providerCompileLaunchEnv`), so both name the same directory.
  result = @[absolutePath(providerCompileNimcacheRoot(cacheHome))]
  if scratchDir.len > 0:
    result.add(absolutePath(scratchDir))

proc providerCompileOutputs*(artifactPath, outputBinaryPath: string):
    seq[string] =
  ## Every file one provider compile writes and that a later run reads back —
  ## the provider binary, the compile artifact, and the freshness sidecar
  ## (``<artifact>.inputs``, written by ``writeProviderFreshnessCacheRecord``).
  ##
  ## All three must be DECLARED outputs of the provider-compile edge, for the
  ## same reason ``interfaceExtractionOutputs`` lists all four of the
  ## extraction's: an action-cache hit restores exactly the declared set, so
  ## declaring only the binary and the artifact would leave the sidecar
  ## absent. The in-process freshness probe would then miss and every direct
  ## (non-edge) caller would re-compile — a silent loss of the cache rather
  ## than an error.
  result = @[normalizedProviderOutputPath(outputBinaryPath), artifactPath]
  result.add(providerFreshnessCachePath(artifactPath))

when defined(linux):
  # Linux io-mon injects its shim with ``LD_PRELOAD``. A statically linked ELF
  # never consults the dynamic loader, so the shim cannot be loaded into it and
  # its reads are unobservable. An edge whose compiler is such a binary must
  # not make a monitor-completeness claim, hence must not be cacheable.
  #
  # This lives here rather than in ``repro_cli_support`` because BOTH edge
  # constructors (``repro_cli_support`` and ``repro_dev_env_engine``) need the
  # same answer; the dev-env one previously hard-coded ``cacheable = true``
  # and would have published an incomplete-evidence entry in exactly this
  # configuration.
  proc elfU16At(bytes: string; offset: int): uint16 =
    if offset < 0 or offset + 2 > bytes.len:
      return 0'u16
    uint16(ord(bytes[offset])) or
      (uint16(ord(bytes[offset + 1])) shl 8)

  proc elfU32At(bytes: string; offset: int): uint32 =
    if offset < 0 or offset + 4 > bytes.len:
      return 0'u32
    uint32(ord(bytes[offset])) or
      (uint32(ord(bytes[offset + 1])) shl 8) or
      (uint32(ord(bytes[offset + 2])) shl 16) or
      (uint32(ord(bytes[offset + 3])) shl 24)

  proc elfU64At(bytes: string; offset: int): uint64 =
    if offset < 0 or offset + 8 > bytes.len:
      return 0'u64
    result = 0'u64
    for i in 0 ..< 8:
      result = result or (uint64(ord(bytes[offset + i])) shl (8 * i))

  proc elfHasProgramInterpreter(path: string): bool =
    ## True for ELF files that go through the dynamic loader. Linux io-mon uses
    ## LD_PRELOAD, so a static ELF provider compiler cannot load the shim after
    ## exec and must not make a cacheable monitor-completeness claim.
    let raw = readFile(extendedPath(path))
    if raw.len < 52:
      return false
    if raw[0] != char(0x7f) or raw[1] != 'E' or raw[2] != 'L' or raw[3] != 'F':
      return false
    if ord(raw[5]) != 1: # little-endian ELF
      return false
    const PtInterp = 3'u32
    let elfClass = ord(raw[4])
    var phoff: int
    var phentsize: int
    var phnum: int
    case elfClass
    of 1: # ELF32
      phoff = int(elfU32At(raw, 28))
      phentsize = int(elfU16At(raw, 42))
      phnum = int(elfU16At(raw, 44))
    of 2: # ELF64
      if raw.len < 64:
        return false
      let phoff64 = elfU64At(raw, 32)
      if phoff64 > uint64(int.high):
        return false
      phoff = int(phoff64)
      phentsize = int(elfU16At(raw, 54))
      phnum = int(elfU16At(raw, 56))
    else:
      return false
    if phoff <= 0 or phentsize < 4 or phnum <= 0:
      return false
    for i in 0 ..< phnum:
      let entry = phoff + i * phentsize
      if entry < 0 or entry + 4 > raw.len:
        return false
      if elfU32At(raw, entry) == PtInterp:
        return true
    false

  proc linuxElfWithoutProgramInterpreter(path: string): bool =
    try:
      let raw = readFile(extendedPath(path))
      if raw.len < 4 or raw[0] != char(0x7f) or raw[1] != 'E' or
          raw[2] != 'L' or raw[3] != 'F':
        return false
      not elfHasProgramInterpreter(path)
    except CatchableError:
      false

proc providerCompileMonitorInjectable*(compilerCommand: openArray[string]):
    bool =
  ## Whether io-mon can observe the compiler this plan will spawn. False only
  ## on Linux with a static-ELF compiler (see above). When false the
  ## provider-compile edge must be declared ``cacheable = false``: its monitor
  ## evidence would be incomplete, and an edge that publishes on incomplete
  ## evidence fails by serving a stale binary rather than by erroring.
  when defined(linux):
    if compilerCommand.len > 0 and
        linuxElfWithoutProgramInterpreter(compilerCommand[0]):
      return false
  true

proc providerCompileCacheable*(plan: ProviderCompilePlan): bool =
  providerCompileMonitorInjectable(plan.compilerCommand)

type
  ReproRtlMode* = enum
    ## Typed-Extension-Interfaces M4c — the RTL mode of a provider-LIBRARY
    ## build (§4.4). It is part of the library edge's action key: a
    ## nimRtl-shared artifact and a standalone C-ABI artifact are DISTINCT
    ## cache entries and never confused. Rendered as SEMANTIC compiler
    ## ``--define``s, so it flows into ``providerCompileOptions`` →
    ## ``ProviderArtifactId`` → ``ProviderCompileActionKey`` automatically.
    rtlStandaloneCAbi   ## ``--app:lib`` only — the portable C-ABI boundary,
                        ## no nimRtl coupling; interoperates with ANY host.
    rtlNimRtlShared     ## ``--app:lib -d:useNimRtl -d:reproNimRtlShared`` —
                        ## the Nim-native fast path; sound ONLY when host +
                        ## library share one pinned ``nimrtl`` (matched Nim
                        ## version + ORC). Emits the ``*_direct`` no-marshal
                        ## entry points + the ``SymRtlProbe`` presence symbol.

proc rtlModeDefines*(mode: ReproRtlMode): seq[string] =
  ## The extra compiler flags that render an ``ReproRtlMode`` as a LIBRARY
  ## build. Both modes are ``--app:lib``; nimRtl-shared additionally shares the
  ## runtime and emits the fast-path surface. These are semantic compile
  ## options (they change the emitted symbols), so appending them re-keys the
  ## provider-compile action deterministically.
  case mode
  of rtlStandaloneCAbi: @["--app:lib"]
  of rtlNimRtlShared:   @["--app:lib", "--define:useNimRtl",
                          # mirrors ``library_abi.ReproRtlSharedDefine``; held
                          # as a local literal so this identity layer takes no
                          # build-graph dependency on ``repro_resources``.
                          "--define:reproNimRtlShared"]

proc providerCompileCommand*(modulePath, outputBinaryPath: string;
                             workDir = getCurrentDir();
                             scratchDir = "";
                             extraFlags: openArray[string] = []): seq[string] =
  # `extraFlags` are further compile options (a library build's `--app:lib`
  # and RTL defines, a caller's `--passL`/`--define`s). They are placed
  # before the module argument and, like every other compile option of the
  # command, key the nimcache: a caller must pass them HERE rather than
  # inserting them into the returned command, or two configurations would
  # share one directory of generated C.
  #
  # The Nim provider nimcache holds generated C/object files with long
  # `@m..@s..nim.c` names. When `outputBinaryPath` lands deep inside a
  # CMake TryCompile scratch tree, a nimcache placed next to it overflows
  # Windows' 260-char MAX_PATH. The nimcache is a pure build intermediate,
  # so anchor it under the short scratch root that the interface extractor also
  # uses.
  #
  # POSITION-KEYED (Tool-Owned-Caches.md): the nimcache is keyed on this
  # recipe's PRODUCING PROJECT -- `modulePath`, the `repro.nim` SOURCE, not
  # `outputBinaryPath`, because the provider binary is a build artefact whose
  # location the engine chooses and may change without the project changing.
  # Recipes must NOT share one directory: Nim names a module's entry from the
  # main module's directory and the link manifest from the output basename,
  # and both are invariant here (every recipe's definition is `repro.nim`,
  # every provider links as `project-provider`), so sharers were different
  # POSITIONS overwriting each other's `@mrepro.nim.c` and
  # `project-provider.json`.
  # This is intermediate storage, not an authority for reuse of the compile:
  # complete monitored compile actions are served (or not) by the engine's
  # action cache. Per-object reuse INSIDE this directory is now the pinned
  # compiler's own decision, taken against each object's `-MD -MF` header
  # closure as well as its `.sha1` (see `boundedNimCompileCommand`).
  # `REPRO_PROVIDER_NIMCACHE_MODE=per-binary` narrows the key further, to the
  # output binary path.
  let hostFlags = hostCCompilerFlags()
  let libFlags = recipeLibPathFlags(workDir, modulePath)
  let packageFlags = reproPackagePathFlags(workDir, modulePath)
  # The nimcache root stays independent of the per-recipe scratch/out tree
  # to bound intermediate storage (auto-recurse has one scratchDir per recipe)
  # and so the SAME recipe rebuilt in a fresh scratch dir still finds its own
  # populated directory -- the spec's stability guarantee. Anchor it under a
  # stable user-cache root on every platform; the full path is then
  # `<user-cache>/repro-nimcache-provider/<positionKey>`, where the key scopes by
  # producing project + declared cache + variant + toolchain + library set,
  # so:
  #   * recipes A and B never collide, whether or not they run concurrently;
  #   * different projects / toolchains / variants get different keys;
  #   * a second `repro` invocation of the SAME recipe lands back on the
  #     SAME directory, already populated (no session token re-keys it).
  # Using the user cache rather than the workDir also keeps this working
  # when workDir is a read-only immutable store path, and on Windows the
  # short LOCALAPPDATA root avoids the MAX_PATH overflow that nested CMake
  # TryCompile scratch trees hit (Nim's mkdir does not use the \\?\
  # extended-length prefix).
  let nimcacheRoot = providerCompileNimcacheRoot()
  # The position key folds in the finished command's compile options, so the
  # `--nimcache:` argument is filled in last (see the end of this proc).
  result = boundedNimCompileCommand()
  result.add(@[
    # Provider compiles are often nested inside latency-sensitive graph
    # construction paths. The default stays serial to avoid observed GCC 15
    # vregs ICEs and unbounded nested compiler bursts. Hosts with a validated
    # toolchain can opt into bounded concurrency through the environment.
    "--define:reproProviderMode",
  ] & engineIdentityDefines() & @[
    # A recipe-relative compile names the module by its file name and runs
    # in its directory; its search path is then that directory, `.`.
    "--path:" & (if parentDir(modulePath).len > 0: parentDir(modulePath)
                 else: "."),
    "--nimcache:",
    "--out:" & outputBinaryPath,
    modulePath
  ])
  result.insert(hostFlags, 2)
  result.insert(externalHashFlags(workDir), 2)
  result.insert(packageFlags, 2)
  result.insert(libFlags, 2)
  if providerDynamicEnabled():
    # Tier 1 shared DSL runtime DLL: opt-in via ``REPRO_PROVIDER_DYNAMIC=1``.
    # The define switches the DSL umbrella module into dynamic mode and
    # the link flags point at the DLL location produced by
    # ``scripts/build_apps.sh``.
    #
    # The absolute DLL path is also baked into the per-project provider
    # via ``--define:reproProviderDynamicLibPath=<abs>`` so the
    # ``{.dynlib.}`` consumer can ``dlopen``/``LoadLibrary`` the DLL
    # directly when the per-project binary is launched from a directory
    # where the default DLL search order would not find it — notably
    # the deep CMake ``TryCompile`` scratch dirs that the
    # cmake-reprobuild generator hands the engine. On POSIX the link
    # step still emits an rpath so the binary is also self-locating
    # when copied around.
    let libDir = providerDynamicLibDir(workDir)
    let dllExt =
      when defined(windows): "dll"
      elif defined(macosx):  "dylib"
      else:                  "so"
    let dllAbsPath = absolutePath(libDir / ("librepro_project_dsl_runtime." & dllExt))
    var dynamicFlags = @[
      "--define:reproProviderDynamic",
      "--define:reproProviderDynamicLibPath=" & dllAbsPath,
      "--passL:-L" & libDir,
      "--passL:-lrepro_project_dsl_runtime"
    ]
    when not defined(windows):
      dynamicFlags.add("--passL:-Wl,-rpath," & libDir)
    for flag in dynamicFlags:
      result.insert(flag, 2)
  # Flags after the module argument are run arguments, so these go before it.
  for flag in extraFlags:
    result.insert(flag, result.len - 1)
  protectSdkCompilePaths(result, workDir, modulePath, packageFlags,
    recipeConfigurationWorkspaceRoots(modulePath),
    recipeRepositoryRoot(modulePath))
  let nimcache =
    if providerNimcacheMode() == "per-binary":
      nimcacheRoot / providerNimcacheKey(outputBinaryPath)
    else:
      nimcacheRoot / positionKeyedNimcacheKey(ProviderCacheName, modulePath,
        workDir, hostFlags, libFlags,
        nimcacheKeyedCompileFlags(result, modulePath))
  for i in 0 ..< result.len:
    if result[i] == "--nimcache:":
      result[i] = "--nimcache:" & nimcache
      break

proc providerCompileConfigurationIdentity*(command: openArray[string]):
    ContentDigest =
  ## Stable identity of a provider compile command with output-location noise
  ## removed. Interface extraction uses the same frontend/C toolchain as the
  ## provider compile, so this lets its monitored edge key that toolchain while
  ## a lock refresh reconstructs the original identity from the durable
  ## provider artifact. The output and nimcache paths are derived state only.
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.providerCompileConfiguration.v1")
  for arg in command:
    if arg.startsWith("--out:") or arg.startsWith("--nimcache:"):
      continue
    payload.writeString(arg)
  blake3DomainDigest(payload, hdActionFingerprint)

proc providerLibraryCompileCommand*(modulePath, outputBinaryPath: string;
                                    mode: ReproRtlMode;
                                    workDir = getCurrentDir();
                                    scratchDir = "";
                                    extraFlags: openArray[string] = []):
    seq[string] =
  ## The provider-LIBRARY compile command (M4c). Same base as
  ## ``providerCompileCommand`` (full repro ``--path`` set + host flags +
  ## ``-d:reproProviderMode``), rendered as a shared library in the requested
  ## ``ReproRtlMode``. The RTL-mode ``--define``s are inserted BEFORE the
  ## trailing module-path argument (flags after it are treated as run args),
  ## so they land in ``providerCompileOptions`` and re-key the compile action
  ## per mode — a nimRtl-shared artifact and a standalone C-ABI artifact are
  ## DISTINCT cache entries (§4.4).
  ## They and ``extraFlags`` also key the nimcache, so the two modes never
  ## share a directory of generated C.
  result = providerCompileCommand(modulePath, outputBinaryPath, workDir,
    scratchDir, rtlModeDefines(mode) & @extraFlags)

proc providerLibraryCompileActionKey*(modulePath, outputBinaryPath: string;
                                      interfaceFingerprint: ContentDigest;
                                      mode: ReproRtlMode;
                                      workDir = getCurrentDir();
                                      scratchDir = ""): ContentDigest =
  ## The action key for a provider-LIBRARY build in a given ``ReproRtlMode``
  ## (M4c). Reuses the RP1 ``ProviderArtifactId`` machinery — the RTL-mode
  ## ``--define``s enter ``providerCompileOptions``, so the two modes yield
  ## DISTINCT keys by construction. This lets an engine cache/reuse the
  ## nimRtl-shared and standalone C-ABI builds independently before the full
  ## §4.3 library build-edge lands.
  let absoluteModulePath = absolutePath(modulePath)
  let normalizedOutputPath = absolutePath(
    normalizedProviderOutputPath(outputBinaryPath))
  let sources = recipeSourceClosure(absoluteModulePath)
  let command = providerLibraryCompileCommand(absoluteModulePath,
    normalizedOutputPath, mode, workDir, scratchDir)
  var compileOptions: seq[string] = @[]
  for i in 1 ..< command.len:
    let arg = command[i]
    if arg.startsWith("--out:") or arg.startsWith("--nimcache:") or
        arg == normalizedOutputPath or arg == absoluteModulePath:
      continue
    compileOptions.add(arg)
  let providerArtifactId = computeProviderArtifactId(
    sources, interfaceFingerprint,
    providerCompileOptions = compileOptions, workDir = workDir)
  computeProviderCompileActionKey(providerArtifactId, sources, sources)

proc recipeRelativeProviderDefines*(anchors: openArray[string]):
    seq[string] =
  ## The defines that make a provider compile RECIPE-RELATIVE: the DSL then
  ## records the recipe's source sites relative to the recipe
  ## (``repro_core/relocation.recipeSourceName``), outside ``anchors``.
  ## Hermetic-Builds-And-Path-Independence.md §"Engine-internal recipe
  ## compiles"; Provider-Runtime-Protocol-v1.md, "Paths in responses".
  ##
  ## And `--excessiveStackTrace:off`: Nim then names a stack-trace frame by
  ## the source file's name instead of its absolute path. With it on, the
  ## binary held the absolute path of the recipe and of every module it
  ## compiled, so the edge's output embedded the checkout and the library
  ## roots, and Caching-Architecture D4 kept its record from crossing
  ## checkouts (Edge-Derived-Identities.md §7.2 step 2). Only diagnostics
  ## change: a frame reads `repro.nim(12) f` instead of
  ## `/home/u/proj/repro.nim(12) f`.
  ##
  ## And a `-ffile-prefix-map=<anchor>=.` for each anchor that is not a host
  ## system directory (the reprobuild checkout, the library directories,
  ## the action-cache and store roots): the C sources compiled into the
  ## provider (a vendored `blake3.c`, say) otherwise put their absolute
  ## path into the binary through `__FILE__` in every `assert`, which D4
  ## reads as an embedded root. Caching-Architecture D4 names this flag as
  ## the route to a path-free C output. The system directories are left
  ## alone: a store path there is bound by its NAR hash, not by D4. A
  ## directory under `/opt` or `/var` is mapped like any other (only `/opt`
  ## and `/var` themselves are left alone): those hold checkouts and
  ## installed trees, an installed engine's workspace under `/opt/ws` say,
  ## and left unmapped such a tree's path stayed in the binary, so its
  ## record could never cross hosts (`withLibraryAnchorRoots` names those
  ## directories for the same reason).
  result = @["--define:reproRecipeRelative",
    "--define:reproRecipeAnchors=" & anchors.join(":"),
    "--excessiveStackTrace:off"]
  const systemRoots = ["/nix", "/etc", "/usr", "/proc", "/sys", "/dev",
    "/run", "/bin", "/sbin", "/lib", "/lib32", "/lib64"]
  for anchor in anchors:
    var system = anchor in ["/opt", "/var"]
    for root in systemRoots:
      if anchor == root or anchor.startsWith(root & "/"):
        system = true
        break
    if not system and anchor.isAbsolute and anchor.len > 1:
      result.add("--passC:" & quoteShell("-ffile-prefix-map=" & anchor & "=."))

proc recipeRelativeCompileArgs*(command: openArray[string];
                                modulePath: string): seq[string] =
  ## A recipe compile command as the recipe-relative compile keys and
  ## records it: the recipe module by its file name, the recipe's own
  ## directory as `.` (the edge runs there), and the search directories of
  ## the packages the recipe declares (``declaredPackagePathDirs``) relative
  ## to the recipe. Those packages are siblings of the recipe in its
  ## workspace and move with it, so naming them absolutely would bind every
  ## identity of the compile to one location of the workspace; they are
  ## likewise never relocation anchors (``declaredPackagePathDirs`` is the
  ## list the engine leaves out of them).
  ##
  ## The one mapping for every place that spells a command this way: the
  ## recipe-relative provider-compile plan, the artifact it records, and the
  ## compile-configuration identity an interface extraction is keyed on,
  ## which a lock refresh reconstructs from that recorded artifact.
  let absoluteModule = absolutePath(modulePath)
  let recipeDir = parentDir(absoluteModule)
  var relocated = initTable[string, string]()
  relocated["--path:" & recipeDir] = "--path:."
  for dir in declaredPackagePathDirs(absoluteModule):
    let flag = "--path:" & dir
    if flag notin relocated:
      relocated[flag] = "--path:" &
        relativePath(dir, recipeDir).replace('\\', '/')
  for arg in command:
    if arg == absoluteModule or arg == modulePath:
      result.add(extractFilename(modulePath))
    else:
      result.add(relocated.getOrDefault(arg, arg))

type ProviderKeyNamer* = proc (text: string): string {.closure.}
  ## How the recipe-relative provider compile spells, in its two
  ## identities, a compile option or a source name that holds a host
  ## directory: the identity when nil.

proc recipeRelativeProviderCompilePlan*(plan: ProviderCompilePlan;
    modulePath, outputBinaryPath: string;
    relocationAnchors: openArray[string];
    keyName: ProviderKeyNamer = nil): ProviderCompilePlan =
  ## ``plan`` (an ordinary provider-compile plan of ``modulePath``) as the
  ## RECIPE-RELATIVE provider-compile edge plans it
  ## (Hermetic-Builds-And-Path-Independence.md §"Engine-internal recipe
  ## compiles"), writing ``outputBinaryPath``. The compile is told to record
  ## the recipe's source sites relative to the recipe
  ## (``recipeRelativeProviderDefines``), and its two identities name what
  ## lies beside the recipe relative to it - the sources, ``--path:.`` - so a
  ## byte-identical copy of the recipe at another path, in another worktree or
  ## under another work root plans the SAME ``ProviderArtifactId`` and
  ## ``ProviderCompileActionKey``. ``relocationAnchors`` are the edge's
  ## anchors (``effectiveAnchors``). Derived rather than re-planned: the
  ## sources, fingerprints and library identity are the caller's.
  ##
  ## ``keyName`` rewrites the host directories an anchor or an anchored
  ## source name holds (reprobuild's action-cache root and store root) to
  ## a host-independent spelling, in the two identities only: the command
  ## the compile runs keeps the real paths. A plan made with it names the
  ## edge's output directory, which is then the same logical path for a
  ## user with another action-cache or store root
  ## (Edge-Derived-Identities.md §3.2 and §7.2 step 2, decision 24). The
  ## edge's own plan is made without it, as the compile helper inside the
  ## edge makes it, so the two agree on what the artifact records.
  let name = proc (text: string): string =
    if keyName == nil: text else: keyName(text)
  let absoluteModulePath = absolutePath(modulePath)
  let recipeDir = parentDir(absoluteModulePath)
  let normalizedOutputPath = absolutePath(
    normalizedProviderOutputPath(outputBinaryPath))
  var command: seq[string] = @[]
  for arg in plan.compilerCommand:
    command.add(if arg.startsWith("--out:"): "--out:" & normalizedOutputPath
                else: arg)
  # Before the trailing module argument: flags after it are run args.
  for flag in recipeRelativeProviderDefines(relocationAnchors):
    command.insert(flag, command.len - 1)
  let relocatedCommand = recipeRelativeCompileArgs(command, absoluteModulePath)
  var compileOptions: seq[string] = @[]
  for i in 1 ..< command.len:
    let arg = command[i]
    if arg.startsWith("--out:") or arg.startsWith("--nimcache:") or
        arg == normalizedOutputPath or arg == absoluteModulePath:
      continue
    compileOptions.add(name(relocatedCommand[i]))
  var sourceNames: seq[string] = @[]
  for source in plan.inputSources:
    sourceNames.add(name(relocatableName(source, recipeDir,
      relocationAnchors)))
  let frontend =
    if plan.frontendRuntimeIdentity.len > 0: plan.frontendRuntimeIdentity
    else: frontendRuntimeIdentity(plan.workDir)
  result = plan
  result.frontendRuntimeIdentity = frontend
  result.outputBinaryPath = normalizedOutputPath
  result.compilerCommand = command
  result.providerArtifactId = computeProviderArtifactId(
    plan.inputSources, plan.interfaceFingerprint,
    providerCompileOptions = compileOptions, workDir = plan.workDir,
    sourceNames = sourceNames, frontendIdentity = frontend)
  result.providerCompileActionKey = computeProviderCompileActionKey(
    result.providerArtifactId, sourceNames, sourceNames)
  result.compileEdge = providerCompileEdge(plan.inputSources,
    normalizedOutputPath, command, plan.interfaceFingerprint,
    plan.providerFingerprint, workDir = plan.workDir,
    knownActionFingerprint = some(result.providerCompileActionKey))

proc providerCompilePlan*(modulePath, outputBinaryPath: string;
                          interfaceFingerprint: ContentDigest;
                          workDir = getCurrentDir();
                          scratchDir = "";
                          includeSiblingSources = false;
                          recipeRelative = false;
                          relocationAnchors: openArray[string] = []):
    ProviderCompilePlan =
  ## ``recipeRelative``: the plan of the recipe-relative provider-compile edge
  ## (``recipeRelativeProviderCompilePlan``); ``relocationAnchors`` are its
  ## anchors.
  # The compiler runs in an exclusive scratch CWD, so every path that belongs
  # to the provider itself must be independent of that CWD.
  let absoluteModulePath = absolutePath(modulePath)
  let normalizedOutputPath = absolutePath(
    normalizedProviderOutputPath(outputBinaryPath))
  let sources = recipeSourceClosure(absoluteModulePath,
    includeSiblingSources = includeSiblingSources)
  # Hashed once: it feeds both the provider fingerprint and the artifact id.
  let frontend = frontendRuntimeIdentity(workDir)
  let providerFingerprint = providerFingerprintFor(sources, interfaceFingerprint,
    workDir, libFingerprint = frontend)
  let command = providerCompileCommand(absoluteModulePath,
    normalizedOutputPath, workDir, scratchDir)
  # RP1: derive the v1-named identities. The ``providerCompileOptions`` set is
  # the compiler command minus the compiler path and the ``--out:``/nimcache
  # intermediate flags (which are output-location noise, not semantic inputs).
  var compileOptions: seq[string] = @[]
  for i in 1 ..< command.len:
    let arg = command[i]
    if arg.startsWith("--out:") or arg.startsWith("--nimcache:") or
        arg == normalizedOutputPath or arg == absoluteModulePath:
      continue
    compileOptions.add(arg)
  let providerArtifactId = computeProviderArtifactId(
    sources, interfaceFingerprint,
    providerCompileOptions = compileOptions, workDir = workDir,
    frontendIdentity = frontend)
  let providerCompileActionKey = computeProviderCompileActionKey(
    providerArtifactId, sources, sources)
  # The engine edge is keyed by the v1 ProviderCompileActionKey so the
  # action-cache HIT/rebuild decision follows the v1 identity exactly.
  let edge = providerCompileEdge(sources, normalizedOutputPath, command,
    interfaceFingerprint, providerFingerprint, workDir = workDir,
    knownActionFingerprint = some(providerCompileActionKey))
  result = ProviderCompilePlan(
    inputSources: sources,
    outputBinaryPath: normalizedOutputPath,
    compilerCommand: command,
    compileEdge: edge,
    interfaceFingerprint: interfaceFingerprint,
    providerFingerprint: providerFingerprint,
    providerArtifactId: providerArtifactId,
    providerCompileActionKey: providerCompileActionKey,
    workDir: workDir,
    frontendRuntimeIdentity: frontend,
    # Same input set ``providerFingerprintFor`` just hashed, stamped rather
    # than read: the recipe closure plus the reprobuild library sources.
    # ``reproLibStampsForCache`` is empty for an immutable-store workDir,
    # where those files cannot change and so need no snapshot.
    fingerprintInputStamps: fileStamps(sources) &
      reproLibStampsForCache(workDir))
  if recipeRelative:
    result = recipeRelativeProviderCompilePlan(result, absoluteModulePath,
      normalizedOutputPath, relocationAnchors)

proc providerCompileArtifactFresh*(artifactPath, outputBinaryPath: string;
                                   interfaceFingerprint,
                                   providerFingerprint: ContentDigest;
                                   workDir = getCurrentDir()): bool =
  let normalizedOutputPath = normalizedProviderOutputPath(outputBinaryPath)
  if not (fileExists(extendedPath(artifactPath)) and fileExists(extendedPath(normalizedOutputPath))):
    return false
  try:
    let cached = readProviderCompileArtifact(artifactPath)
    if cached.providerFingerprint != providerFingerprint:
      return false
    if cached.interfaceFingerprint != interfaceFingerprint:
      return false
    if cached.outputBinaryPath != normalizedOutputPath:
      return false
    if cachedProviderFreshnessByMetadata(artifactPath, "", normalizedOutputPath,
        workDir, cached.inputSources, cached):
      return true
    if cached.outputBinaryFingerprint != casDigest(toBytes(readFile(
        extendedPath(normalizedOutputPath)))):
      return false
    return true
  except CatchableError:
    false

# ---------------------------------------------------------------------
# Post-execution consistency of the provider-compile edge.
#
# ``providerCompileArtifactFresh`` above answers a PLANNING question: "may I
# skip the compile?". Asking it again AFTER the edge has run asks something it
# was never able to answer, and gets it wrong in one specific, expensive way.
#
# ``providerFingerprint`` covers the recipe's source closure AND — through
# ``reproLibSourceFingerprint`` — every reprobuild library source. The plan
# hashes those before the edge is scheduled; the compile then runs for minutes
# in a child process and hashes them again when it writes the artifact. If any
# of those files is rewritten in between, the two digests differ *by
# construction* and neither is wrong: the child's artifact faithfully
# describes the binary it just produced from the sources that were there. The
# planning-time comparison then rejects a perfectly good artifact, and the
# only thing it says about it is "is stale".
#
# So the post-execution question is asked directly instead: does the artifact
# describe THIS compile, of THIS project, into THIS binary? Those properties
# are time-invariant and are checked strictly. The fingerprint is reconciled
# against the inputs as they stand now, and when it still does not match, the
# files that moved are named.
# ---------------------------------------------------------------------

type
  ProviderCompileConsistency* = object
    ## The verdict of ``providerCompileConsistencyAfterExecution``.
    fresh*: bool
      ## The artifact may be used.
    reconciled*: bool
      ## True when ``fresh`` was reached only after re-deriving the expected
      ## fingerprint from the inputs as they stand now — i.e. an input was
      ## rewritten while the compile ran. The artifact is usable; the caller
      ## should say so rather than pass over it silently.
    detail*: string
      ## Human-readable explanation. Non-empty whenever ``fresh`` is false,
      ## and also on the ``reconciled`` path. Always names the specific input,
      ## path or digest that produced the verdict.
    foreignFingerprint*: bool
      ## True when the artifact is internally consistent (right interface,
      ## right binary path, binary bytes as described) but records a
      ## ``providerFingerprint`` that is neither the planned one nor the one
      ## the inputs produce now: it describes a compile of a DIFFERENT input
      ## set. Only a cache or an earlier run can leave such an artifact.
      ## ``verifyProviderCompileEdge`` recompiles a SERVED artifact on any
      ## rejection, this one included; the flag tells this verdict apart
      ## from the identity and self-consistency rejections above it.
    recompiled*: bool
      ## Set by ``verifyProviderCompileEdge`` when ``fresh`` was reached by
      ## re-running the edge without the cache after its served outputs were
      ## rejected. ``detail`` then says what was rejected and why.

proc describeStampChange(before: FileStamp; after: FileStamp): string =
  if before.kind != after.kind:
    return " (" & $before.kind & " -> " & $after.kind & ")"
  var parts: seq[string] = @[]
  if before.sizeBytes != after.sizeBytes:
    parts.add("size " & $before.sizeBytes & " -> " & $after.sizeBytes)
  if before.mtimeNs != after.mtimeNs:
    parts.add("mtime " & $before.mtimeNs & " -> " & $after.mtimeNs)
  if parts.len == 0:
    return ""
  " (" & parts.join(", ") & ")"

proc changedFingerprintInputs(plan: ProviderCompilePlan): seq[string] =
  ## The fingerprint inputs whose on-disk stamp no longer matches the one the
  ## plan recorded. This is the answer to "what changed?" — the whole reason
  ## ``fingerprintInputStamps`` is carried across the edge.
  for recorded in plan.fingerprintInputStamps:
    let current = fileStamp(recorded.path)
    if current != recorded:
      result.add(recorded.path & describeStampChange(recorded, current))

proc renderChangedInputs(changed: openArray[string]): string =
  const maxListed = 10
  if changed.len == 0:
    return "  no declared provider-compile input changed on disk\n"
  result = "  provider-compile inputs that changed while the compile ran (" &
    $changed.len & "):\n"
  for i, entry in changed:
    if i >= maxListed:
      result.add("    ... and " & $(changed.len - maxListed) & " more\n")
      break
    result.add("    " & entry & "\n")

proc providerCompileConsistencyAfterExecution*(plan: ProviderCompilePlan;
                                               artifactPath: string):
    ProviderCompileConsistency =
  ## Validate the artifact the provider-compile edge just produced or
  ## restored. See the block comment above for why this is NOT
  ## ``providerCompileArtifactFresh``.
  let normalizedOutputPath = normalizedProviderOutputPath(plan.outputBinaryPath)
  if not fileExists(extendedPath(artifactPath)):
    return ProviderCompileConsistency(fresh: false,
      detail: "the compile artifact is missing: " & artifactPath)
  if not fileExists(extendedPath(normalizedOutputPath)):
    return ProviderCompileConsistency(fresh: false,
      detail: "the provider binary the artifact should describe is missing: " &
        normalizedOutputPath)
  var cached: ProviderCompileArtifact
  try:
    cached = readProviderCompileArtifact(artifactPath)
  except CatchableError as err:
    return ProviderCompileConsistency(fresh: false,
      detail: "the compile artifact could not be decoded: " & err.msg)

  # (1) Identity of the thing compiled. Neither of these can drift under a
  # running compile: both are decided before the edge is scheduled, so a
  # mismatch means the artifact belongs to a DIFFERENT compile.
  if cached.interfaceFingerprint != plan.interfaceFingerprint:
    return ProviderCompileConsistency(fresh: false,
      detail: "the artifact was produced for a different project interface\n" &
        "  interface requested: " & toHex(plan.interfaceFingerprint.bytes) &
        "\n  interface recorded:  " & toHex(cached.interfaceFingerprint.bytes) &
        "\n")
  if cached.outputBinaryPath != normalizedOutputPath:
    return ProviderCompileConsistency(fresh: false,
      detail: "the artifact describes a different provider binary\n" &
        "  binary requested: " & normalizedOutputPath &
        "\n  binary recorded:  " & cached.outputBinaryPath & "\n")

  # (2) Self-consistency: the artifact must describe the binary that is
  # actually on disk. This is the check that catches a cache serving the
  # wrong payload, and it is exact rather than stamp-based on purpose.
  var actualBinaryFingerprint: ContentDigest
  try:
    actualBinaryFingerprint = casDigest(toBytes(readFile(
      extendedPath(normalizedOutputPath))))
  except CatchableError as err:
    return ProviderCompileConsistency(fresh: false,
      detail: "the provider binary could not be read back: " & err.msg)
  if cached.outputBinaryFingerprint != actualBinaryFingerprint:
    return ProviderCompileConsistency(fresh: false,
      detail: "the provider binary on disk is not the one the artifact " &
        "describes\n  binary: " & normalizedOutputPath &
        "\n  artifact records: " & toHex(cached.outputBinaryFingerprint.bytes) &
        "\n  binary hashes to: " & toHex(actualBinaryFingerprint.bytes) & "\n")

  # (3) The source fingerprint. Unlike (1) and (2) this one CAN drift while
  # the compile runs, so a mismatch against the plan is re-derived against the
  # inputs as they stand before it is called a failure.
  if cached.providerFingerprint == plan.providerFingerprint:
    return ProviderCompileConsistency(fresh: true)

  let changed = changedFingerprintInputs(plan)
  # "Now" is read from the files themselves, never from the library
  # fingerprint memo or the per-computation source-list scope
  # (``reproLibSourceFingerprint``). Both of those answer "the same as last
  # time" whenever the stamps they trust are unchanged, so a "now" taken
  # through them equals the plan BY CONSTRUCTION whenever the plan came from
  # them too -- and the verdict then reported "planned == now" for an input
  # set nobody had re-read, and rejected an artifact that matched the sources
  # as they are. The compile child never uses the memo, so this is the same
  # reading it made.
  var currentFingerprint: ContentDigest
  var currentReadable = true
  var currentLibFingerprint = ""
  try:
    currentLibFingerprint = hashReproLibSources(
      reproLibSourcesUncached(plan.workDir))
    currentFingerprint = providerFingerprintFor(plan.inputSources,
      plan.interfaceFingerprint, plan.workDir,
      libFingerprint = currentLibFingerprint)
  except CatchableError:
    currentReadable = false
  # A plan whose library fingerprint the sources no longer produce while no
  # recorded stamp moved was planned from a memo that has gone stale. Drop
  # the memo, so the next plan re-reads the sources instead of planning the
  # same wrong key again.
  let libMemoStale = currentReadable and
    plan.frontendRuntimeIdentity.len > 0 and
    plan.frontendRuntimeIdentity != currentLibFingerprint
  if libMemoStale:
    dropReproLibFingerprintMemo(plan.workDir)
  let libNote =
    if libMemoStale:
      "  the plan's reprobuild library fingerprint is not the one its " &
        "sources hash to now (" & plan.workDir & "); its memo was dropped\n"
    else: ""
  if currentReadable and currentFingerprint == cached.providerFingerprint:
    return ProviderCompileConsistency(fresh: true, reconciled: true,
      detail: "provider-compile inputs changed while the compile ran, or " &
        "the plan was computed from a stale memo; the artifact matches the " &
        "inputs as they stand now and was accepted\n" &
        renderChangedInputs(changed) & libNote)

  ProviderCompileConsistency(fresh: false, foreignFingerprint: true,
    detail: "the artifact does not match the sources it was compiled from\n" &
      renderChangedInputs(changed) & libNote &
      "  providerFingerprint planned:  " &
        toHex(plan.providerFingerprint.bytes) & "\n" &
      "  providerFingerprint recorded: " &
        toHex(cached.providerFingerprint.bytes) & "\n" &
      "  providerFingerprint now:      " &
        (if currentReadable: toHex(currentFingerprint.bytes)
         else: "<a provider-compile input could not be read>") & "\n")

type
  ProviderCompileEdgeRun* = object
    ## What one execution of the provider-compile edge did, as
    ## ``verifyProviderCompileEdge`` needs to know it.
    compiled*: bool
      ## The edge launched a compile in this run. False when its outputs
      ## were restored from a cache or accepted as already up to date.
    provenance*: string
      ## Where the outputs came from, for diagnostics: the engine's status,
      ## cache decision and reason for the edge.

  ProviderCompileEdgeRunner* = proc (forceRebuild: bool): ProviderCompileEdgeRun
    ## Runs the provider-compile edge once, leaving its artifact at the path
    ## given to ``verifyProviderCompileEdge``. ``forceRebuild`` asks for a
    ## compile that no cache may satisfy. It raises on a failed edge.

proc indentDetail(detail: string): string =
  for line in detail.splitLines:
    if line.len > 0:
      result.add("  " & line & "\n")

proc verifyProviderCompileEdge*(plan: ProviderCompilePlan;
                                artifactPath: string;
                                runEdge: ProviderCompileEdgeRunner):
    ProviderCompileConsistency =
  ## Run the provider-compile edge and check what it left with
  ## ``providerCompileConsistencyAfterExecution``. When the outputs were
  ## SERVED (no compile ran) and the check rejects them, the edge is run
  ## again with ``forceRebuild`` and checked again, instead of failing the
  ## build.
  ##
  ## Why a rejected served artifact is recompiled rather than reported: the
  ## check has just established that the artifact describes some other
  ## compile, and whatever cache entry or earlier run left it will serve it
  ## again on every later build. Reporting it would fail every build until
  ## somebody found and cleared that entry by hand, which the build itself
  ## can do: a compile the cache cannot satisfy replaces both the artifact
  ## and the entry.
  ##
  ## An artifact the edge COMPILED in this run is not retried: the same
  ## compile of the same inputs would record the same thing. The verdict's
  ## ``detail`` then says the edge compiled, and names how both runs
  ## arrived at their outputs when there were two, so the source of a bad
  ## artifact is in the error rather than left to be guessed.
  let first = runEdge(false)
  result = providerCompileConsistencyAfterExecution(plan, artifactPath)
  if result.fresh:
    return
  if first.compiled:
    result.detail.add("  the edge compiled the provider in this run (" &
      first.provenance & "), so a recompile would record the same " &
      "fingerprint\n")
    return
  let rejected = result
  # Nothing of the rejected artifact may survive into the second run: it is
  # neither an input nor something the forced compile should find in place.
  try:
    removeFile(extendedPath(artifactPath))
  except CatchableError, OSError:
    discard
  let second = runEdge(true)
  result = providerCompileConsistencyAfterExecution(plan, artifactPath)
  if result.fresh:
    result.recompiled = true
    result.detail = "the provider-compile edge's outputs were served " &
      "without a compile (" & first.provenance & ") and do not describe " &
      "this compile, so the provider was recompiled without the cache:\n" &
      indentDetail(rejected.detail) & result.detail
    return
  result.detail = "the provider-compile edge's outputs were served without " &
    "a compile (" & first.provenance & ") and were rejected:\n" &
    indentDetail(rejected.detail) &
    "recompiling without the cache (" & second.provenance & ") left an " &
    "artifact that is rejected too:\n" & indentDetail(result.detail)

proc readFreshProviderCompileArtifact*(artifactPath, modulePath,
                                       outputBinaryPath: string;
                                       interfaceFingerprint: ContentDigest;
                                       workDir = getCurrentDir()):
    Option[ProviderCompileArtifact] =
  ## UNSOUND AS A GATE IN FRONT OF THE PROVIDER-COMPILE EDGE. Its key is a
  ## TEXT import walk of the recipe (``discoverNimSources``), so anything the
  ## compile acquires without an ``import``/``include`` statement — a
  ## ``staticRead`` payload, a ``staticExec`` result, a dependency a macro
  ## resolves during expansion — is invisible to it, and it fails by serving a
  ## stale provider binary behind a green build rather than by erroring. The
  ## equivalent gate on the interface-extraction edge was removed for exactly
  ## this reason (Compiles-Are-Normal-Edges.md; reprobuild 66bdb188).
  ##
  ## It survives for two callers only:
  ##
  ##   * the in-process ``compileProviderBinary`` path (tests, bootstrap),
  ##     which has no engine to defer to; and
  ##   * ``staticFreshnessFallbackProvider`` below, i.e. the one configuration
  ##     where the engine edge provably cannot publish.
  ##
  ## Do NOT reintroduce it in front of a cacheable provider-compile edge. The
  ## engine decides whether that edge re-runs, from the monitored read set.
  let normalizedOutputPath = normalizedProviderOutputPath(outputBinaryPath)
  if not (fileExists(extendedPath(artifactPath)) and fileExists(extendedPath(normalizedOutputPath))):
    return none(ProviderCompileArtifact)
  try:
    let cached = readProviderCompileArtifact(artifactPath)
    if cached.interfaceFingerprint != interfaceFingerprint:
      return none(ProviderCompileArtifact)
    if cached.outputBinaryPath != normalizedOutputPath:
      return none(ProviderCompileArtifact)
    let sources = recipeSourceClosure(modulePath, includeSiblingSources = true)
    if cachedProviderFreshnessByMetadata(artifactPath, modulePath,
        normalizedOutputPath, workDir, sources, cached):
      return some(cached)
    let providerFingerprint = providerFingerprintFor(sources,
      interfaceFingerprint, workDir)
    if cached.providerFingerprint != providerFingerprint:
      return none(ProviderCompileArtifact)
    if cached.outputBinaryFingerprint != casDigest(toBytes(readFile(
        extendedPath(normalizedOutputPath)))):
      return none(ProviderCompileArtifact)
    writeProviderFreshnessCacheRecord(artifactPath, modulePath, workDir, cached)
    return some(cached)
  except CatchableError:
    return none(ProviderCompileArtifact)

proc staticFreshnessFallbackProvider*(plan: ProviderCompilePlan;
                                      artifactPath, modulePath,
                                      outputBinaryPath: string;
                                      interfaceFingerprint: ContentDigest;
                                      workDir = getCurrentDir()):
    Option[ProviderCompileArtifact] =
  ## The ONLY surviving short-circuit in front of the provider-compile edge.
  ##
  ## In the normal configuration this returns ``none`` unconditionally: the
  ## compile is an ordinary monitored edge and the engine's action cache — keyed
  ## on the argv plus everything the compile was OBSERVED to read — is what
  ## decides whether it re-runs. That is strictly stronger than the text
  ## closure, and it is what makes a ``staticRead``/``staticExec`` dependency an
  ## input by construction rather than by somebody's list.
  ##
  ## It returns the hand-keyed freshness answer in exactly one state: when
  ## ``providerCompileCacheable(plan)`` is false, i.e. Linux with a static-ELF
  ## compiler that ``LD_PRELOAD`` cannot inject the io-mon shim into. There the
  ## edge can neither publish nor hit, and — because the compiler's own reads
  ## are unobservable in that state — the engine's evidence is no more complete
  ## than the text closure is. Without this fallback such a host would pay a
  ## full provider compile (measured ~5 min) on EVERY build, for no gain in
  ## soundness: a monitored edge is never eligible for the engine's
  ## outputs-present short-circuit (``needsExecutionForPolicy``), so it always
  ## launches when the action cache is unavailable.
  ##
  ## Narrowing it to that state is the point: on every host where the shim can
  ## be injected, the unsound key is not consulted at all.
  if providerCompileCacheable(plan):
    return none(ProviderCompileArtifact)
  readFreshProviderCompileArtifact(artifactPath, modulePath, outputBinaryPath,
    interfaceFingerprint, workDir)

proc compileProviderBinary*(modulePath, outputBinaryPath: string;
                            interfaceFingerprint: ContentDigest;
                            artifactPath = "";
                            workDir = getCurrentDir();
                            scratchDir = "";
                            useFreshnessCache = true;
                            recipeRelative = false;
                            relocationAnchors: openArray[string] = []):
    ProviderCompileArtifact =
  ## ``useFreshnessCache`` controls the built-in warm short-circuit. It is
  ## ``false`` for exactly one caller: the child of the provider-compile EDGE
  ## (``repro __repro-compile-provider``). This mirrors
  ## ``extractInterfaceFromModule``'s ``useExtractionCache``.
  ##
  ## The short-circuit is keyed by ``providerFingerprintFor``, whose source
  ## closure is an import walk of the recipe's TEXT. It cannot see a dependency
  ## the compile acquires without an import statement — a ``staticRead``
  ## payload, a ``staticExec`` result, a module a macro resolves during
  ## expansion. When the engine has decided the edge must re-run, it did so
  ## from monitored evidence that DOES see those files; consulting the narrower
  ## key inside the child would veto the engine's decision and re-publish the
  ## very stale binary the edge was re-run to replace.
  ##
  ## ``recipeRelative`` (the child of the recipe-relative edge): compile with
  ## ``recipeRelativeProviderDefines`` and write an artifact that names the
  ## recipe's files relative to the recipe, with no freshness sidecar — the
  ## caller's own artifact and sidecar are written by the CLI from ITS plan
  ## (``publishRecipeRelativeProviderCompile``).
  let plan = providerCompilePlan(modulePath, outputBinaryPath,
    interfaceFingerprint, workDir, scratchDir,
    includeSiblingSources = useFreshnessCache,
    recipeRelative = recipeRelative, relocationAnchors = relocationAnchors)
  if useFreshnessCache and artifactPath.len > 0 and
      providerCompileArtifactFresh(artifactPath,
        plan.outputBinaryPath, interfaceFingerprint, plan.providerFingerprint,
        plan.workDir):
    return readProviderCompileArtifact(artifactPath)
  createDir(extendedPath(parentDir(plan.outputBinaryPath)))
  let compilerCwdRoot =
    if scratchDir.len > 0:
      absolutePath(scratchDir)
    else:
      absolutePath(parentDir(plan.outputBinaryPath))
  createDir(extendedPath(compilerCwdRoot))
  # Nim writes linker response files relative to CWD. Allocate that CWD with
  # an atomic create-and-retry operation so concurrent compiles in the same
  # process cannot collide even when their clocks and PID are identical.
  let compilerCwd = createTempDir("provider-compiler-cwd-", "",
    compilerCwdRoot)
  defer:
    try:
      removeDir(extendedPath(compilerCwd))
    except OSError:
      discard
  # The compile's main module is the recipe, so Nim evaluates the
  # configuration files of its directory and of every directory above it
  # with this user's privileges. One that another account wrote or can
  # replace is refused before the compiler starts.
  requireTrustedRecipeConfiguration(modulePath)
  # Keep the immutable library lookup root (`workDir`) out of the write path.
  # Nim emits relative linker response files in CWD even though `--nimcache`
  # and `--out` are absolute.
  let launch = providerCompileLaunchCommand(plan.compilerCommand,
    absolutePath(modulePath), plan.workDir, compilerCwd)
  let execution = runProviderCompilerCommand(launch.argv, compilerCwd,
    launch.env)
  if not fileExists(extendedPath(plan.outputBinaryPath)):
    raise newException(IOError,
      "provider compilation did not write binary: " & plan.outputBinaryPath &
        "\n" & execution.output)
  # Windows, and Linux under the portable release archive (see
  # `portableReleaseLibDir`): the provider binary links repro's DSL, which pulls in
  # `repro_solver` and its module-init clingo dlopen — the same requirement the
  # interface-extract runner has. The provider is spawned directly from its own
  # scratch directory (`repro_provider_runtime/runtime.nim`), so LoadLibrary
  # searches THAT directory, not repro's bin. Without this the provider aborts
  # at startup with `could not load: clingo.dll` on any host that does not
  # carry clingo on PATH.
  stageHostDynlibsBesideBinary(parentDir(plan.outputBinaryPath))
  result = ProviderCompileArtifact(
    inputSources: plan.inputSources,
    outputBinaryPath: plan.outputBinaryPath,
    compilerCommand: plan.compilerCommand,
    compileEdge: plan.compileEdge,
    interfaceFingerprint: interfaceFingerprint,
    providerFingerprint: plan.providerFingerprint,
    outputBinaryFingerprint: casDigest(toBytes(readFile(
        extendedPath(plan.outputBinaryPath)))),
    executionResult: execution)
  if recipeRelative:
    # The edge's artifact is one of its declared outputs, shared with every
    # copy of the recipe and, through the published-trace transport, with
    # other hosts (Edge-Derived-Identities.md §7.2 step 2). It records no
    # path of this host: the caller composes its own artifact from ITS plan
    # (`publishRecipeRelativeProviderCompile`) and reads only the binary's
    # fingerprint and the execution's status from this one, and lock
    # refresh's durable check reads only the fingerprint. The compiler
    # command, the sources, the edge and a successful compile's console
    # text all named the action cache, the recipe and the library checkouts,
    # so Caching-Architecture D4 kept the edge's record from crossing hosts.
    # The binary is named relative to the edge's output directory.
    result.outputBinaryPath = "provider" / extractFilename(plan.outputBinaryPath)
    result.inputSources = @[]
    result.compilerCommand = @[]
    # A well-formed edge with nothing host-specific in it: the decoder
    # rebuilds the edge from the recorded working directory, which must be a
    # path (`.`, the edge's output directory).
    result.compileEdge = providerCompileEdge([], result.outputBinaryPath, [],
      interfaceFingerprint, plan.providerFingerprint, workDir = ".")
    result.executionResult.output = ""
    if artifactPath.len > 0:
      writeProviderCompileArtifact(artifactPath, result)
    return
  if artifactPath.len > 0:
    writeProviderCompileArtifact(artifactPath, result)
    writeProviderFreshnessCacheRecord(artifactPath, modulePath, workDir, result)

proc encodeInterfaceFingerprintArg*(digest: ContentDigest): string =
  ## The interface fingerprint as the recipe-relative provider-compile edge
  ## passes it on its argv (``--interface-fingerprint``). The caller's
  ## interface ARTIFACT is not an input of that edge: it lives in the work
  ## root's metadata directory and names source locations at the caller's
  ## location, so its path and bytes would bind the edge to one location.
  $ord(digest.algorithm) & "." & $ord(digest.domain) & "." &
    toHex(digest.bytes).toLowerAscii

proc decodeInterfaceFingerprintArg*(text: string): ContentDigest =
  let parts = text.split('.')
  if parts.len != 3 or parts[2].len != 64:
    raise newException(ValueError, "malformed interface fingerprint: " & text)
  result.algorithm = HashAlgorithm(parseInt(parts[0]))
  result.domain = HashDomain(parseInt(parts[1]))
  for i in 0 ..< 32:
    result.bytes[i] = byte(parseHexInt(parts[2][2 * i .. 2 * i + 1]))

const RelocatableProviderVerdict* = "relocatable"
  ## The whole content (plus a newline) of a recipe-relative provider
  ## compile's verdict file when its binary does not embed the recipe's
  ## location. Anything else names the location-bound string it found.

proc recipeRelativeProviderVerdictPath*(edgeArtifactPath: string): string =
  ## Where the recipe-relative provider-compile edge records whether its
  ## binary may be served to another location of the recipe. A declared
  ## output of the edge, beside its artifact, so a cache hit restores the
  ## verdict together with the binary it describes.
  parentDir(edgeArtifactPath) / "relocation-verdict"

proc isComponentByte(c: char): bool =
  ## A byte that continues a path component. Deliberately not `@`: Nim
  ## stores a string literal behind a capacity word whose last byte is `@`
  ## (the literal flag), so every literal in a binary is preceded by one.
  c in {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-', '+', '~'}

proc isEmbeddedPathByte(c: char): bool =
  c == '/' or isComponentByte(c)

proc precededByNimStringHeader(binaryBytes: string; at, len: int): bool =
  ## Whether the `len` bytes at `at` are the payload of a Nim string
  ## literal: the machine word before them is the literal's capacity, its
  ## length with the string-literal flag set (`NIM_STRLIT_FLAG`, the second
  ## highest bit). Checked for 8 and 4 byte words in either byte order, so
  ## the answer does not depend on which target the binary was built for.
  for width in [8, 4]:
    if at < width:
      continue
    let expected = uint64(len) or (1'u64 shl (width * 8 - 2))
    var little, big = 0'u64
    for i in 0 ..< width:
      little = little or (uint64(ord(binaryBytes[at - width + i])) shl (8 * i))
      big = (big shl 8) or uint64(ord(binaryBytes[at - width + i]))
    if little == expected or big == expected:
      return true
  false

proc embeddedSourceIsLineInformation(binaryBytes: string;
                                     at, stop: int): bool =
  ## Whether the source file path at `at ..< stop` is compiler line
  ## information rather than a value the program can act on
  ## (`providerLocationEmbedding`, "WHAT IS EXEMPT").
  ##
  ## Nim renders a position as `<file>(<line>, <column>)`; that text is a
  ## diagnostic wherever it stands.
  var i = stop
  if i < binaryBytes.len and binaryBytes[i] == '(':
    inc i
    let lineStart = i
    while i < binaryBytes.len and binaryBytes[i] in {'0'..'9'}:
      inc i
    if i > lineStart and i + 1 < binaryBytes.len and
        binaryBytes[i] == ',' and binaryBytes[i + 1] == ' ':
      i += 2
      let columnStart = i
      while i < binaryBytes.len and binaryBytes[i] in {'0'..'9'}:
        inc i
      if i > columnStart and i < binaryBytes.len and binaryBytes[i] == ')':
        return true
  # Otherwise only a bare file name the compiler emitted as a C string
  # literal (a stack-trace frame): the path is the whole string, between
  # two terminators, and it is not the payload of a Nim string literal. On
  # a little-endian target the literal's capacity word ends in `@`, so the
  # terminator test already rejects it; the header test is what rejects it
  # where the word ends in a zero byte (big-endian, a length that is a
  # multiple of 256).
  if stop < binaryBytes.len and binaryBytes[stop] != '\0':
    return false
  if at > 0 and binaryBytes[at - 1] != '\0':
    return false
  not precededByNimStringHeader(binaryBytes, at, stop - at)

proc providerLocationEmbedding*(binaryBytes, recipeDir: string): string =
  ## The first string in a compiled provider that names the directory it was
  ## compiled in, or "" when it names none.
  ##
  ## WHY THIS IS CHECKED. A recipe-relative provider compile is shared by
  ## every copy of a byte-identical recipe (`recipeCompileOutputDir`), which
  ## is only sound if the binary does not depend on where it was compiled.
  ## The DSL names its own source sites relative to the recipe, but Nim
  ## makes `currentSourcePath()` and `instantiationInfo(fullPaths = true)`
  ## absolute, and a recipe may bake them into the graph it evaluates:
  ## CodeTracer's recipe computes `projectRootPath = parentDir(
  ## currentSourcePath())` in a `const` and puts `projectRootPath / "libs/..."`
  ## on every `nim js` command line. Served at another location, that
  ## binary evaluated to the OTHER copy's absolute paths, so the copy's
  ## actions compiled against the other copy's tree, and the shared binary
  ## changed under it whenever another copy recompiled it — an action key
  ## that moved between two builds of an unchanged tree.
  ##
  ## WHAT IS EXEMPT. Compiler line information, and nothing else. Every
  ## provider carries the absolute path of each source file beside the
  ## recipe that way; a recipe that asks for its location does not get it
  ## from there. Line
  ## information has two shapes (`embeddedSourceIsLineInformation`): the
  ## whole of a C string literal `<recipeDir>/<file>.nim` (or `.nims`) naming
  ## a source file that exists there, and that name followed by Nim's
  ## rendered position, `(<line>, <column>)`, as an assertion message
  ## carries it.
  ##
  ## WHAT BINDS. Any other spelling: the directory itself, a path under it
  ## that is not a source file, and the SAME source file path held as a Nim
  ## string value. `currentSourcePath()` in the recipe evaluates to exactly
  ## the path the line information spells, so the path alone cannot tell
  ## them apart; how it is stored does. A Nim string literal is preceded by
  ## its capacity word, and a path folded into a longer constant is preceded
  ## or followed by the rest of it. isonim-tui's recipe derived an output
  ## directory from `currentSourcePath().parentDir().lastPathPart` at run
  ## time; while a source file path was exempt wherever it appeared, that
  ## provider was served to a second worktree and wrote into the first.
  ##
  ## WHAT IT CANNOT SEE. A `cstring` constant holding the source path
  ## (`const src: cstring = currentSourcePath()`) is emitted as a bare C
  ## string literal, byte for byte the shape of a stack-trace frame, and a
  ## C compiler that pools literals may store the two as one. It stays
  ## exempt. So does a value that happens to end in `(<line>, <column>)`.
  if recipeDir.len == 0:
    return ""
  let dir = recipeDir.strip(leading = false, chars = {'/'})
  if dir.len == 0:
    return ""
  var start = 0
  while true:
    let at = binaryBytes.find(dir, start)
    if at < 0:
      return ""
    start = at + 1
    # Only a whole path component: `/a/proj` must not match `/a/projX`, nor
    # `/x/a/proj` (a longer path that merely ends in the same components).
    # What runs into the match from the left is another path only if it
    # holds a `/`; `-I/a/proj` is this directory behind a flag, and binds.
    if at > 0 and isComponentByte(binaryBytes[at - 1]):
      var left = at - 1
      var longerPath = false
      while left >= 0 and isEmbeddedPathByte(binaryBytes[left]):
        if binaryBytes[left] == '/':
          longerPath = true
          break
        dec left
      if longerPath:
        continue
    var stop = at + dir.len
    if stop < binaryBytes.len and binaryBytes[stop] != '/' and
        isEmbeddedPathByte(binaryBytes[stop]):
      continue
    while stop < binaryBytes.len and isEmbeddedPathByte(binaryBytes[stop]):
      inc stop
    let embedded = binaryBytes[at ..< stop]
    if embedded.len > dir.len + 1:
      let rel = embedded[dir.len + 1 .. ^1]
      if (rel.endsWith(".nim") or rel.endsWith(".nims")) and
          embeddedSourceIsLineInformation(binaryBytes, at, stop) and
          fileExists(extendedPath(dir / rel)):
        continue
    return embedded

proc publishRecipeRelativeProviderCompile*(plan: ProviderCompilePlan;
    edgeArtifactPath, artifactPath, modulePath: string;
    workDir = getCurrentDir();
    edgeBinaryPath = ""): ProviderCompileArtifact =
  ## The caller's side of a recipe-relative provider compile: the edge wrote
  ## its binary and a recipe-relative artifact under the action-cache root
  ## (shared by every copy of the recipe); the caller's binary
  ## (``plan.outputBinaryPath``), artifact and freshness sidecar are composed
  ## here from the CALLER's plan, which names this copy's files. Each file
  ## is rewritten only when its bytes change, so a served edge leaves the
  ## caller's files - and every key on their mtimes - untouched.
  let edge = readProviderCompileArtifact(edgeArtifactPath)
  # `edgeBinaryPath`: where the edge's binary is NOW. A per-computation
  # edge recorded the staging path it was compiled to, and the engine has
  # since moved it to its computation directory
  # (Hermetic-Builds-And-Path-Independence.md §"Per-computation output
  # directories").
  let edgeBinary =
    if edgeBinaryPath.len > 0: normalizedProviderOutputPath(edgeBinaryPath)
    else: normalizedProviderOutputPath(edge.outputBinaryPath)
  let binary = normalizedProviderOutputPath(plan.outputBinaryPath)
  var current = false
  if fileExists(extendedPath(binary)):
    try:
      current = casDigest(toBytes(readFile(extendedPath(binary)))) ==
        edge.outputBinaryFingerprint
    except CatchableError:
      current = false
  if not current:
    createDir(extendedPath(parentDir(binary)))
    let staged = binary & ".tmp." & $getCurrentProcessId()
    copyFile(extendedPath(edgeBinary), extendedPath(staged))
    setFilePermissions(extendedPath(staged),
      getFilePermissions(extendedPath(edgeBinary)))
    moveFile(extendedPath(staged), extendedPath(binary))
    discard stageHostDynlibsBesideBinary(parentDir(binary))
  result = ProviderCompileArtifact(
    inputSources: plan.inputSources,
    outputBinaryPath: plan.outputBinaryPath,
    compilerCommand: plan.compilerCommand,
    compileEdge: plan.compileEdge,
    interfaceFingerprint: plan.interfaceFingerprint,
    providerFingerprint: plan.providerFingerprint,
    outputBinaryFingerprint: edge.outputBinaryFingerprint,
    executionResult: edge.executionResult)
  let encoded = toByteString(encodeProviderCompileArtifact(result))
  var unchanged = false
  if fileExists(extendedPath(artifactPath)):
    try:
      unchanged = readFile(extendedPath(artifactPath)) == encoded
    except CatchableError:
      unchanged = false
  if not unchanged:
    createDir(extendedPath(parentDir(artifactPath)))
    let staged = artifactPath & ".tmp." & $getCurrentProcessId()
    writeFile(extendedPath(staged), encoded)
    moveFile(extendedPath(staged), extendedPath(artifactPath))
  if not unchanged or
      not fileExists(extendedPath(providerFreshnessCachePath(artifactPath))):
    writeProviderFreshnessCacheRecord(artifactPath, modulePath, workDir, result)

# ---------------------------------------------------------------------
# TI1 — the interface-lift EDGE.
#
# Project-Interface-Artifacts-And-Import-Modes.md §"Automatic Interface
# Lifting" makes the interface artifact a first-class build product. TI1
# turns the LIFT into a cached, content-addressed engine build edge —
# mirroring RP1's provider-compile edge — so a producer's interface is
# lifted ONCE and read from cache, not re-extracted per consumer (the
# RP5a ``staticExec``-per-consumer workaround this replaces).
#
# Two identities, exactly parallel to RP1's (artifact-id vs action-key):
#
#   InterfaceLiftActionKey = hash(
#     "lift-interface", interfaceFormatVersion, nimCompilerIdentity,
#     canonicalSourceInputPaths+content (producer closure + resource
#     module closure), resource-module identity, extra-path set)
#     — the engine edge's action key. Input-keyed: any source edit (public
#       OR private) re-keys the LIFT so the edge re-runs. This is correct:
#       a private edit must still re-run the lift to CONFIRM the public
#       surface is unchanged; the confirmation is cheap and the RESULT is
#       the InterfaceFingerprint, which is what actually gates downstream.
#
#   InterfaceFingerprint = hash(ProjectInterface public surface only)
#     — the OUTPUT identity (``interfaceFingerprint`` above). Excludes
#       ``build:``/driver bodies + private helpers by CONSTRUCTION: it
#       hashes the projected ``ProjectInterface`` (public exec/lib/resource
#       decls + signatures), never the source closure. So a private/driver
#       edit re-runs the lift but yields the SAME InterfaceFingerprint —
#       the load-bearing TI3-readiness property established here.

const
  InterfaceFormatVersion* = EnvelopeVersion
    ## The "relevant frontend/interface format version" the spec's
    ## ``InterfaceFingerprint`` names — reuses the codec envelope version so a
    ## format bump re-keys every lift.

proc interfaceLiftActionKey*(
    canonicalSourceInputPaths: openArray[string];
    resourceModule = "";
    extraPaths: openArray[string] = [];
    workDir = getCurrentDir()): ContentDigest =
  ## The TI1 ``InterfaceLiftActionKey`` — the engine edge's action key,
  ## analogous to RP1's ``ProviderCompileActionKey``. Keyed by the canonical
  ## (root-relative path, content) source set, the resource-module identity,
  ## the extra ``--path`` set, the Nim frontend identity, and the interface
  ## format version. Content-addressed (paths made relative to the source
  ## closure root, like ``projectSourceSemanticIdentity``) so two consumers
  ## whose lift inputs are byte-identical converge on the same key.
  var normalized: seq[string] = @[]
  for path in canonicalSourceInputPaths:
    normalized.add(normalizedStampPath(path))
  let root = commonSourceRoot(normalized)
  var payload: seq[byte] = @[]
  payload.writeString("lift-interface")
  payload.writeU32Le(uint32(InterfaceFormatVersion))
  payload.writeString(nimCompilerIdentity())
  payload.writeString(frontendRuntimeIdentity(workDir))
  for path in normalized:
    let relPath =
      if root.len > 0 and path == root: extractFilename(path)
      elif root.len > 0 and path.startsWith(root & "/"):
        path[root.len + 1 .. ^1]
      else: extractFilename(path)
    payload.writeString(relPath)
    let content =
      if fileExists(extendedPath(path)): toBytes(readFile(extendedPath(path)))
      else: @[]
    payload.writeU64Le(uint64(content.len))
    payload.add(content)
  payload.writeString(
    if resourceModule.len > 0: extractFilename(normalizedStampPath(resourceModule))
    else: "")
  var extras: seq[string] = @[]
  for extra in extraPaths:
    if extra.len > 0:
      extras.add(extractFilename(normalizedStampPath(extra)))
  extras.sort(system.cmp[string])
  payload.writeStringSeq(extras)
  blake3DomainDigest(payload, hdActionFingerprint)

proc interfaceLiftMetadata(declaredInputs, declaredOutputs: openArray[string];
                           interfaceLiftActionKey: ContentDigest): DynamicValue =
  var inputValues: seq[DynamicValue] = @[]
  for value in declaredInputs:
    inputValues.add(cborText(value))
  var outputValues: seq[DynamicValue] = @[]
  for value in declaredOutputs:
    outputValues.add(cborText(value))
  cborMap([
    entry("kind", cborText("interfaceLift")),
    entry("schema", cborUInt(1)),
    entry("declaredInputs", cborArray(inputValues)),
    entry("declaredOutputs", cborArray(outputValues)),
    entry("interfaceLiftActionKey", digestHexValue(interfaceLiftActionKey))
  ])

proc interfaceLiftPlan*(modulePath, artifactPath, stubPath: string;
                        resourceModule = "";
                        extraPaths: openArray[string] = [];
                        workDir = getCurrentDir();
                        scratchDir = ""): InterfaceLiftPlan =
  ## TI1: build the interface-lift edge plan for a producer. The declared
  ## inputs are the producer's source closure (plus the resource-module
  ## closure when declared); the declared outputs are the interface artifact +
  ## stub. The engine edge is keyed by the ``InterfaceLiftActionKey``.
  let sources = interfaceLiftSources(modulePath, resourceModule, extraPaths)
  let actionKey = interfaceLiftActionKey(sources, resourceModule, extraPaths,
    workDir)
  let declaredInputs = sources
  var declaredOutputs = @[artifactPath]
  if stubPath.len > 0:
    declaredOutputs.add(stubPath)
  let process = directProcess(corepaths.normalizedPath(nimCompilerPath()), [],
    corepaths.normalizedPath(workDir))
  let edge = InterfaceLiftEdge(
    actionSpec: ActionSpec(
      actionId: stableIdFromDigest(actionKey),
      process: process,
      dependencyPolicy: automaticMonitorGatheringPolicy(),
      metadata: interfaceLiftMetadata(declaredInputs, declaredOutputs,
        actionKey)),
    declaredInputs: declaredInputs,
    declaredOutputs: declaredOutputs,
    actionFingerprint: actionKey)
  InterfaceLiftPlan(
    modulePath: modulePath,
    resourceModule: resourceModule,
    extraPaths: @extraPaths,
    artifactPath: artifactPath,
    stubPath: stubPath,
    inputSources: sources,
    liftEdge: edge,
    interfaceLiftActionKey: actionKey,
    workDir: workDir,
    scratchDir: scratchDir)

proc interfaceArtifactFresh*(plan: InterfaceLiftPlan): bool =
  ## TI1: is the on-disk interface artifact a cache HIT for this plan? Fresh
  ## iff the artifact exists AND the recomputed ``InterfaceLiftActionKey`` is
  ## unchanged (the extraction cache record already gates the underlying
  ## extractor on the same input closure). A stale artifact returns false and
  ## the lift edge re-runs.
  if plan.artifactPath.len == 0 or
      not fileExists(extendedPath(plan.artifactPath)):
    return false
  try:
    let sidecar = interfaceLiftActionKeyPath(plan.artifactPath)
    if not fileExists(extendedPath(sidecar)):
      return false
    let stored = readFile(extendedPath(sidecar)).strip()
    stored == toHex(plan.interfaceLiftActionKey.bytes)
  except CatchableError:
    false

proc liftInterfaceArtifact*(plan: InterfaceLiftPlan): ProjectInterfaceArtifact =
  ## TI1: MATERIALIZE the interface-lift edge — run the lift once and cache
  ## the ``ProjectInterfaceArtifact`` keyed by the ``InterfaceLiftActionKey``.
  ## A second call with an unchanged input closure is a cache HIT (the
  ## underlying ``extractInterfaceFromModule`` short-circuits on its own
  ## extraction cache; here we additionally short-circuit on the action-key
  ## sidecar so the lift edge is not re-run). The persisted artifact round-
  ## trips through the existing ``ProjectInterfaceArtifact`` codec.
  if interfaceArtifactFresh(plan):
    # A fresh lift runs no extraction, so it answers N3's `uses: nim` check
    # here, as `extractInterfaceFromModule` does on the other path.
    result = readInterfaceArtifactWithWarm(plan.artifactPath)
    requireUsesAdmitInstalledPrefixNim(
      result.projectInterface.toolUses.mapIt(it.rawConstraint))
    return
  # The consumer root for a LIFT is the lifted recipe's OWN project root, not
  # the process cwd. This path lifts a PRODUCER's interface while the process
  # is sitting in a CONSUMER's directory, so an ambient ``getCurrentDir()``
  # would compile the producer's recipe with the consumer's root baked in —
  # and would give a different answer for every consumer that lifted it.
  result = extractInterfaceFromModule(plan.modulePath, plan.artifactPath,
    plan.stubPath, plan.workDir, scratchDir = plan.scratchDir,
    requireStub = plan.stubPath.len > 0,
    resourceModule = plan.resourceModule, extraPaths = plan.extraPaths,
    consumerRoot = parentDir(absolutePath(plan.modulePath)))
  try:
    writeFile(extendedPath(interfaceLiftActionKeyPath(plan.artifactPath)),
      toHex(plan.interfaceLiftActionKey.bytes))
  except CatchableError:
    discard
  # Shared-Development-Services §4.3's stale-lift precondition. Recorded
  # HERE, where the bytes were just produced from this plan's module, and
  # NOT in the `interfaceArtifactFresh` short-circuit above: that branch
  # returns an artifact it merely found, and stamping it would record the
  # CURRENT closure against an artifact of unknown age. `extraPaths` is
  # passed so the recorded closure is the one the lift actually walked;
  # `includeSiblingSources` is left at its default, and the sidecar
  # records which census it used so the re-establishment walks the same
  # one.
  writeInterfaceArtifactProvenance(plan.artifactPath, plan.modulePath,
    resourceModule = plan.resourceModule, extraPaths = plan.extraPaths)
