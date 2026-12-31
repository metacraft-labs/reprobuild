from repro_core/process_streams import drainStream, drainStdoutAndStderr
import std/[algorithm, json, options, os, osproc, sequtils, sets, streams, strtabs, strutils, tables, tempfiles, times, net, jsonutils]
from std/sysrand import urandom

import blake3
import cbor
# Blessed escape hatches for ambient binary resolution/execution. This module is
# the class-2 "PATH-only" tier of Package-Model.md:263-268 — it resolves tools
# BEFORE a store exists, so it cannot route through a typed execution profile.
# Using the hatches states that explicitly instead of leaving bare findExe /
# execCmdEx calls that read like an oversight. See
# docs/ambient-execution-linter.md.
import repro_core
import repro_core/ambient_execution
import repro_core/link_target
import repro_core/host_tar
import repro_core/powershell_zip as repro_core_powershell_zip
# GC roots for the store paths a Nix tool realization is recorded under.
import repro_core/nix_store_roots
import repro_core/process_env
import repro_core/nix_wrapper_libc
export nix_wrapper_libc
import repro_core/nix_eval
import repro_core/nix_realise
import repro_core/nix_receipt
import repro_core/edge_determinism
import repro_core/nix_evaluation_policy
import repro_core/nix_store_identity
# The tarball provisioner runs as a built-in executor on the build engine's
# scheduler thread, possibly while the engine's worker pool is live, so its
# extraction commands are released without ``osproc.close``'s double close of
# the merged stdout/stderr descriptor (see ``repro_core/process_close``).
from repro_core/process_exec import execCmdExCloseOnce
import repro_core/paths as corepaths
import repro_core/source_root
from repro_core/cli_images import graphHelperImagePath
from repro_cli_support/self_spawn_image import selfSpawnIoMonitorPath,
  internalIoMonitorArgs
import repro_core/installed_prefix_nim
export installed_prefix_nim
from repro_core/c_compiler import BuiltCCompilerPath,
  cCompilerOverrideInstruction
import repro_domain_types
import repro_dsl_stdlib/nixpkgs_pin
import repro_hash
import repro_interface_artifacts
# GM4b: realization selection — the one implementation shared by a recipe's
# `uses:` and a home profile's `package` reference.
import repro_tool_profiles/realization_selection
export realization_selection
# ReproOS M7 deliverable 3: the resolver's provisioning pin (committed lock or
# curator policy), re-checked by the planners below.
import repro_interface_artifacts/provisioning_pins
# The probe a realized prefix's declared executable has to pass, and the
# reason it gives when it does not. Exported because the home archive
# realizer applies the same rule to the arms it owns, and because the catalog
# conformance sweeps assert against the verdicts rather than against message
# text (Provisioning-Contributions.md §"Conformance And Trust").
import repro_tool_profiles/declared_executable
export declared_executable
# The Scoop removal policy (opt-in, install provenance, app-wide hold) that
# `repro home apply` / `rollback` apply to a dropped Scoop package
# (Scoop-Catalog-Adapter.md § Removal, Store Roots, and Two-Stage Migration).
import repro_tool_profiles/scoop_removal
export scoop_removal
from repro_tool_profiles/junction_aware_remove import removeJunctionAware
import repro_local_store
# Binary-cache substitution for realized tool prefixes. Adding these imports
# is what closes the gap where a package realized by URL+digest never
# consulted the shared cache at all — see `substituteToolPrefix` below.
import repro_binary_cache_client/cache_key
import repro_binary_cache_client/compat_check
import repro_binary_cache_client/types as bcClientTypes
import repro_peer_cache/auth as peerAuth
import repro_binary_cache_client/caches_config
import repro_binary_cache_client/in_process as bcInProcess
import repro_binary_cache_server/types as bcTypes
import repro_project_dsl/install_mirror_resolver
import repro_core/target_object_check
import repro_project_dsl/reprobuild_packages_catalog
# Tarball realization is a build-graph edge (Dependency-Provisioning-In-Build-
# Graph.md sections 2 and 4): this module builds the `bakForeignProvision`
# edges, registers the `"tarball"` provisioner's executor with the engine, and
# runs the provisioning subgraph through `runBuild`.
import repro_build_engine
import nimcrypto/[hash, sha2]
# ReproOS M7 sibling (7): stat evidence of the resolved executable, checked on
# every tool-identity cache hit.
import repro_tool_profiles/executable_evidence
export executable_evidence
import repro_tool_profiles/[archive_inputs, archive_steps, archive_digest,
  cached_prefix]
import repro_tool_profiles/elf_relocation
# Binary-cache coverage of provisioned prefixes: the post-extraction step
# hook of the tarball edge, the staging-path leak scan, and the identity of
# the tools a build step ran with.
import repro_tool_profiles/[post_extract_step, prefix_portability]
export post_extract_step, prefix_portability
# The gem-closure post-extraction step; importing it registers the step
# implementation and its declaration reader.
import repro_tool_profiles/gem_closure_step
export gem_closure_step
import repro_dsl_stdlib/packages_schema
# The realization helpers ``installationToolRoles`` names; importing them
# registers their package definitions, which ``extractorToolUses`` resolves
# a role against (``patchelf``: the ELF relocation of an archive).
import repro_dsl_stdlib/packages/[lessmsi, wix3, innounp, php, jdk, patchelf]
from repro_project_dsl import PackageDef, PackageUseDef, registeredPackages, registeredProvisioningContributions,
  DepKindTarget, DepKindNative, DepKindRuntime
export archive_inputs
# repro_local_store provides the M56 unified store. Every adapter
# (Nix / tarball / Scoop) calls `registerInUnifiedStore` after laying
# out its realized prefix on disk so the same SQLite-backed
# `index.db` records every prefix the system has materialized
# regardless of which adapter produced it.

type
  ToolProvisioningMode* = enum
    tpmUnspecified
    tpmPathOnly
    tpmNix
    tpmTarball
    tpmScoop
    tpmFromSource
      ## M9.Q: from-source provisioning. The resolver looks for a sibling
      ## recipe at ``recipes/packages/source/<name>/repro.nim``, then
      ## checks whether its build artifact at
      ## ``recipes/packages/source/<name>/.repro/output/<name>/<name>``
      ## (or ``<name>.exe`` on Windows) exists and is executable. If so,
      ## the tool's bin dir threads into ``pathSearchList``. If the
      ## recipe is missing or unbuilt, the resolver fails closed with a
      ## structured diagnostic naming the recipe path and the build
      ## command an operator would invoke. v1 does NOT auto-recurse;
      ## auto-build is M9.Q.1 follow-up. The principle of from-source
      ## provisioning as a real mode is what matters in v1.

  AdapterStrength* = enum
    asWeak
    asStrong

  CachePortability* = enum
    cpLocalOnly
    cpPortable

  PracticalHardening* = enum
    phNone                       # adapter not applicable (path/nix/tarball)
    phPinned                     # exact version, no execution profile
    phPinnedAndProfileVerified   # exact version + manifest + exec profile
    phRanged                     # range pin, no execution profile
    phRangedAndProfileVerified   # range pin + manifest + exec profile

  EScoopMissing* = object of CatchableError
  EScoopBucketMissing* = object of CatchableError
  EScoopVersionMismatch* = object of CatchableError
  EScoopVersionDrift* = object of CatchableError
  EScoopManifestUnreadable* = object of CatchableError
  EScoopManifestChecksumMismatch* = object of CatchableError
  EScoopInstallFailed* = object of CatchableError
  EScoopProfileChecksumMismatch* = object of CatchableError
  EScoopJunctionFailed* = object of CatchableError

  ToolProbeKind* = enum
    tpkVersion
    tpkChecksum
    tpkCapability

  ToolProbeSpec* = object
    kind*: ToolProbeKind
    name*: string
    args*: seq[string]
    scratchStateEnv*: seq[string]
      ## Environment variables naming where the tool keeps writable state.
      ## Each is pointed at a private directory created for this one probe
      ## and removed after it, so a tool whose identity query rewrites its
      ## state (``nimble --version`` rewrites ``nimbledata2.json`` under
      ## ``NIMBLE_DIR``) changes nothing outside the probe's own scratch.
      ## How the probe is run, not what it asks: kept out of every
      ## fingerprint and envelope, like ``probeTimeoutSeconds``. The
      ## directory's path is fresh on every run, so where the probe's output
      ## names it (nimble prints ``Using the environment variable:
      ## NIMBLE_DIR='<dir>'``), ``runProbe`` records ``probeStateToken``
      ## instead: the output is fingerprinted and must not move per run.

  ToolProbeResult* = object
    spec*: ToolProbeSpec
    exitCode*: int
    output*: string
    timedOut*: bool
      ## M75: true when the probe was killed by the wall-clock timeout
      ## (`probeTimeoutSeconds`) rather than exiting on its own. A
      ## timed-out probe is a STRUCTURED outcome — never an infinite
      ## block — and carries the sentinel `exitCode`
      ## `probeTimeoutExitCode`.

  ProducerAuxDirs* = object
    ## Cross-Repo-Source-Consumption SC-3: a from-source sibling LIBRARY
    ## producer's realized aux-channel dirs, threaded onto the consuming
    ## action's ``CPATH``/``LIBRARY_PATH``/``LD_LIBRARY_PATH``/
    ## ``PKG_CONFIG_PATH``/``CMAKE_PREFIX_PATH`` via the profile's existing
    ## aux fields. A NEW source, the SAME channels.
    includeDirs*: seq[string]
    libDirs*: seq[string]
    pkgConfigDirs*: seq[string]
    cmakePrefixDirs*: seq[string]

  ProducerExecutableDirs* = object
    ## Cross-repo executable producers are resolved from their own realized
    ## bin dirs without perturbing the PATH used to fingerprint other tools.
    binDirs*: seq[string]

  PathOnlyToolProfile* = object
    installMethod*: string
    packageSelector*: string
    packageId*: string
    nixSelector*: string
    tarballUrl*: string
    tarballMirrors*: seq[string]
    tarballSelectedUrl*: string
    tarballCacheHit*: bool
    tarballSha256*: string
    archiveType*: string
    stripComponents*: int
    declaredExecutablePath*: string
    nixExpressionFile*: string
    realizedStorePaths*: seq[string]
    selectedStorePath*: string
    lockIdentity*: string
    realizationBoundary*: string
    executableName*: string
    pathSearchList*: seq[string]
      ## The directories the resolver walked. Kept on the profile because
      ## the engine threads it onto the action's ``PATH`` and several
      ## freshness checks probe it — but deliberately NOT part of
      ## ``profileFingerprint``. Where we looked is not evidence about
      ## what we found; see ``resolvedExecutableContentDigest``.
    resolvedExecutablePath*: string
    resolvedExecutableDigest*: string
      ## blake3 content digest of ``resolvedExecutablePath``'s bytes, or
      ## ``""`` / ``"missing"`` / ``"unreadable"`` sentinels. This is the
      ## profile's content identity and IS fingerprinted: it is what makes
      ## dropping ``pathSearchList`` from the key sound rather than a
      ## stale-serve hole.
    provisioningReceipt*: string
      ## The receipt of the provisioning edge that realized this tool
      ## (Dependency-Provisioning-In-Build-Graph.md section 4.2), or "" when
      ## no provisioning edge did. NOT fingerprinted: it is a stable path
      ## whose CONTENT changes with the realization. Consumers declare it as
      ## an input (section 3, step 5) through ``ToolActionIdentity`` and the
      ## engine's ``withProvisioningReceiptInputs``.
    executableEvidence*: ExecutableEvidence
      ## Stat evidence of ``resolvedExecutablePath`` taken when the digest
      ## was computed (codec v10). NOT fingerprinted -- it says when to
      ## re-hash, not what the tool is: a touch that leaves the bytes alone
      ## refreshes it without moving any fingerprint. See
      ## ``verifyResolvedExecutable``.
    exportedExecutables*: seq[string]
      ## Absolute paths of the further executables the realization exports
      ## beside the declared one (a ``tarball`` arm's ``extraExecutable``
      ## entries, resolved inside the realized prefix). A tool-identity
      ## reference that names one of them by file name resolves to this
      ## profile and puts that executable's directory on the action's PATH
      ## (``mkToolIdentityResolver``): a C toolchain whose project declares
      ## only ``gcc`` still supplies its own ``ar``. Threaded like
      ## ``pathSearchList``: it locates files the digested realization
      ## already names, so it is not fingerprinted.
    # M9.R.14e.1 — additional search-path channels populated by the
    # from-source resolver when the sibling recipe's install tree carries
    # the relevant artefacts. The engine threads each list onto a
    # dedicated env var at action fork time:
    #
    #   * ``pkgConfigSearchList``  → ``PKG_CONFIG_PATH``
    #     points at ``lib/pkgconfig`` + ``share/pkgconfig`` dirs in the
    #     staged install tree, so a recipe depending on ``wayland`` finds
    #     ``wayland-client.pc`` without having to set the env var by hand.
    #   * ``cmakePrefixList``      → ``CMAKE_PREFIX_PATH``
    #     points at the install-prefix root (e.g. ``build/out/usr``) so
    #     cmake-based recipes use ``find_package`` against from-source
    #     siblings.
    #   * ``cpathList``            → ``CPATH``
    #     points at ``include/`` dirs so the compiler picks up headers
    #     a recipe staged from source.
    #   * ``libraryPathList``      → ``LIBRARY_PATH`` and
    #                                ``LD_LIBRARY_PATH``
    #     points at ``lib/`` dirs so the linker resolves ``-lwayland-client``
    #     at link time AND the test executor at run time.
    #
    # Each list is empty for non-from-source profiles (path/nix/tarball/
    # scoop) — those adapters already deliver a single store path whose
    # standard FHS layout works through their existing PATH plumbing.
    # The from-source profile populates them per-recipe so a Wayland
    # consumer (libxkbcommon, wlroots, sway, ...) finds the right
    # ``wayland-client.pc`` without any per-recipe scripting.
    pkgConfigSearchList*: seq[string]
    cmakePrefixList*: seq[string]
    cpathList*: seq[string]
    libraryPathList*: seq[string]
    probes*: seq[ToolProbeResult]
    adapterStrength*: AdapterStrength
    cachePortability*: CachePortability
    practicalHardening*: PracticalHardening
    scoopBucket*: string
    scoopApp*: string
    scoopPinnedVersion*: string
    scoopPreferredVersion*: string
    scoopResolvedVersion*: string
    scoopManifestChecksum*: string
    scoopDeclaredManifestChecksum*: string
    scoopExecutionProfileChecksum*: string
    scoopRequiresExecutionProfile*: bool
    scoopRoot*: string
    scoopJunctionTarget*: string
    kind*: string
      ## The provisioning mode this tool was resolved under, in its
      ## ``--tool-provisioning`` spelling (``path``, ``nix``, ``tarball``,
      ## ``scoop``, ``from-source``): the invocation's mode, or the mode a
      ## per-tool override named. A reader of the identity file or its
      ## inspection can then tell a ``path`` SDK from a ``tarball`` one
      ## without knowing how the invocation was run. Codec v12. NOT
      ## fingerprinted: the realizing arm's own fields (``installMethod``,
      ## the archive, the prefix) are, and they are what the tool IS; this
      ## records how it was selected.
    overriddenBy*: string
      ## Where the per-tool override that selected ``kind`` was written:
      ## ``flag``, ``env``, ``config:<path>``, or empty when the tool was
      ## resolved under the invocation's mode. Codec v12. NOT
      ## fingerprinted, for the same reason as ``kind``.
    profileFingerprint*: ContentDigest
      ## NEVER set this in an object literal. Construct the profile, then
      ## call ``refreshProfileIdentity`` — that is the only place the
      ## field is computed, and skipping it leaves the type's zero value,
      ## which is not a distinct identity: all unsealed profiles carry
      ## ``0000…0000`` and compare EQUAL to one another. See
      ## ``refreshProfileIdentity`` for the collision this actually
      ## produced.

  ToolActionIdentity* = object
    providerEntrypointId*: string
    installMethod*: string
    packageSelector*: string
    packageId*: string
    nixSelector*: string
    tarballUrl*: string
    tarballMirrors*: seq[string]
    tarballSelectedUrl*: string
    tarballSha256*: string
    archiveType*: string
    stripComponents*: int
    declaredExecutablePath*: string
    nixExpressionFile*: string
    realizedStorePaths*: seq[string]
    selectedStorePath*: string
    lockIdentity*: string
    realizationBoundary*: string
    executableName*: string
    subcommand*: string
    pathSearchList*: seq[string]
      ## Threaded onto the action environment; NOT fingerprinted. See the
      ## matching field on ``PathOnlyToolProfile``.
    resolvedExecutablePath*: string
    resolvedExecutableDigest*: string
      ## Mirror of the profile's content identity, copied through by
      ## ``actionIdentityFor`` and fingerprinted into
      ## ``actionFingerprint``.
    provisioningReceipt*: string
      ## Mirror of ``PathOnlyToolProfile.provisioningReceipt``. The CLI's
      ## tool-identity projection hands it to the engine, which declares it
      ## as an input of every action that uses this tool.
    exportedExecutables*: seq[string]
      ## Mirror of ``PathOnlyToolProfile.exportedExecutables``.
    # M9.R.14e.1 — mirror of ``PathOnlyToolProfile``'s extra search-path
    # channels. The provider-compile pass copies these fields out of the
    # resolved profile and into the per-action identity so the CLI's
    # ``mkToolIdentityResolver`` projection can hand them to the engine
    # at action-launch time.
    pkgConfigSearchList*: seq[string]
    cmakePrefixList*: seq[string]
    cpathList*: seq[string]
    libraryPathList*: seq[string]
    probes*: seq[ToolProbeResult]
    actionFingerprint*: ContentDigest
    adapterStrength*: AdapterStrength
    cachePortability*: CachePortability
    practicalHardening*: PracticalHardening
    scoopBucket*: string
    scoopApp*: string
    scoopPinnedVersion*: string
    scoopPreferredVersion*: string
    scoopResolvedVersion*: string
    scoopManifestChecksum*: string
    scoopExecutionProfileChecksum*: string
    scoopRoot*: string
    scoopJunctionTarget*: string

  PathOnlyBuildIdentity* = object
    projectName*: string
    interfaceFingerprint*: ContentDigest
    profiles*: seq[PathOnlyToolProfile]
    actionIdentities*: seq[ToolActionIdentity]

  NixAcquisitionPlan* = object
    packageSelector*: string
    packageId*: string
    nixSelector*: string
    declaredExecutablePath*: string
    nixExpressionFile*: string
    nixpkgsRef*: string
    nixpkgsRev*: string
    nixpkgsNarHash*: string
    lockIdentity*: string

  TarballAcquisitionPlan* = object
    record*: InterfaceTarballProvisioning
      ## Complete canonical declaration, serialized with the edge plan.
    digestAlgorithm*: string
    digestValue*: string
    installationToolsIdentity*: string
    packageSelector*: string
    packageId*: string
    url*: string
    mirrors*: seq[string]
    sha256*: string
    archiveType*: string
    declaredExecutablePath*: string
    declaredExecutableAlias*: string
      ## Optional second name the realized executable is exposed under. See
      ## ``TarballProvisioningDef.executableAlias``.
    declaredPrunePaths*: seq[string]
      ## Prefix-relative paths deleted after extraction. See
      ## ``TarballProvisioningDef.prunePaths``.
    declaredNonRedistributable*: bool
      ## Realize, but never PUBLISH. See
      ## ``TarballProvisioningDef.nonRedistributable``.
    declaredLauncher*: string
      ## Interpreter a script payload is run through. See
      ## ``TarballProvisioningDef.launcher``.
    declaredClosureManifest*: string
      ## Recipe-relative manifest of additional archives realize unpacks
      ## into the prefix. See ``TarballProvisioningDef.closureManifest``.
    closureManifestRoot*: string
      ## Directory the manifest path is resolved against — the recipe's own
      ## directory. Carried on the plan because the realizer is reached from
      ## several entry points (in-process, the store daemon) and only the
      ## resolver knows where the declaration came from.
    stripComponents*: int
    lockIdentity*: string
    postExtract*: PostExtractStepDecl
      ## The arm's post-extraction step; the zero value when it has none.
      ## Serialized with the plan, so the edge executor runs the step the
      ## declaration named.
    stepInputs*: seq[RealizedInputIdentity]
      ## The identities of the provisioned tools ``postExtract`` runs with,
      ## resolved by the edge executor from its dependency edges' receipts
      ## (and the declaration's external inputs). Not serialized: it is a
      ## fact about this host's realized dependencies, read at execution.
    stepTools*: seq[PostExtractStepTool]
      ## Where those tools are realized on this host. Not serialized.

  ScoopAcquisitionPlan* = object
    packageSelector*: string
    packageId*: string
    bucket*: string
    app*: string
    version*: string
    preferredVersion*: string
    manifestChecksum*: string
    manifestUrl*: string
    declaredExecutablePath*: string
    requiresExecutionProfileChecksum*: bool
    lockIdentity*: string

const
  ArtifactMagic = [byte(ord('R')), byte(ord('B')), byte(ord('T')), byte(ord('P'))]
  # v7 — M9.R.14e.1 added the from-source search-path channels
  # (``pkgConfigSearchList`` / ``cmakePrefixList`` / ``cpathList`` /
  # ``libraryPathList``) to ``PathOnlyToolProfile`` + ``ToolActionIdentity``
  # so the engine can thread them onto per-action env vars at fork time.
  # v8 — ``resolvedExecutableDigest`` on both the profile and the action
  # identity. The digest is a KEY input, so it has to survive the
  # artifact round-trip: a field that is fingerprinted but not serialized
  # would make a cached identity re-hash to a different fingerprint on
  # every read.
  # v9 — ``provisioningReceipt`` on both the profile and the action
  # identity, so a cached identity still tells the engine which provisioning
  # edge's receipt its consumers depend on.
  # v10 — ``executableEvidence`` on the profile (ReproOS M7 sibling (7); it
  # was "v9" on the campaign line, renumbered when it merged after
  # ``agents``' own v9): the stat evidence every cache hit compares before
  # trusting the digest. A v9 or older profile reads back with no evidence,
  # so its first hit re-hashes (and a changed executable is then a miss)
  # instead of being trusted.
  # v11 — ``exportedExecutables`` on both the profile and the action
  # identity. A v10 or older artifact reads back with none, so a reference
  # to an exported executable resolves to nothing until the identity is
  # resolved again (the tool-identity cache key moves with the interface).
  # v12 — the per-tool provisioning ``kind`` and ``overriddenBy`` of every
  # profile. A v11 or older profile
  # reads back with both empty: it was resolved before per-tool overrides
  # existed, so its kind is the invocation's and nothing overrode it.
  ArtifactVersion = 12'u16
  NixMaterializationMagic = [byte(ord('R')), byte(ord('B')), byte(ord('N')), byte(ord('M'))]
  NixMaterializationVersion = 3'u16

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

proc toByteString(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

proc fromByteString(text: string): seq[byte] =
  result = newSeq[byte](text.len)
  for i, ch in text:
    result[i] = byte(ord(ch))

proc digestHex(digest: ContentDigest): string =
  toHex(digest.bytes)

proc strengthName(strength: AdapterStrength): string =
  case strength
  of asWeak: "weak"
  of asStrong: "strong"

proc portabilityName(portability: CachePortability): string =
  case portability
  of cpLocalOnly: "local-only"
  of cpPortable: "portable"

proc practicalHardeningName*(value: PracticalHardening): string =
  case value
  of phNone: "none"
  of phPinned: "pinned"
  of phPinnedAndProfileVerified: "pinned-and-profile-verified"
  of phRanged: "ranged"
  of phRangedAndProfileVerified: "ranged-and-profile-verified"

proc splitPathList(pathValue: string): seq[string] =
  if pathValue.len == 0:
    return @[]
  result = pathValue.split(PathSep)

proc configuredProbes*(packageSelector, executableName: string): seq[
    ToolProbeSpec] =
  if (packageSelector == "7zip" or packageSelector.startsWith("7zip@")) and
      executableName.toLowerAscii() in ["7z", "7z.exe"]:
    # 7-Zip has no --version switch; `i` prints the version banner and
    # supported formats without opening or modifying an archive.
    return @[ToolProbeSpec(kind: tpkVersion, name: "version", args: @["i"])]
  if executableName == "tmux":
    return @[ToolProbeSpec(kind: tpkVersion, name: "version", args: @["-V"])]
  if executableName == "sddm":
    # SDDM 0.21 ignores --version and starts the display-manager daemon.
    # Its documented --help path prints usage and exits immediately.
    return @[ToolProbeSpec(kind: tpkCapability, name: "help", args: @["--help"])]
  if executableName == "xvfb-run":
    return @[ToolProbeSpec(kind: tpkVersion, name: "help", args: @["--help"])]
  if executableName.toLowerAscii() in ["nimble", "nimble.exe"]:
    # `nimble --version` loads and rewrites `$NIMBLE_DIR/nimbledata2.json`
    # (default `~/.nimble`), truncating it first. Other nimbles on the host
    # read that file concurrently, and one that reads it mid-rewrite fails
    # on an empty ledger. Give the probe a ledger of its own.
    return @[ToolProbeSpec(kind: tpkVersion, name: "version",
      args: @["--version"], scratchStateEnv: @["NIMBLE_DIR"])]
  @[ToolProbeSpec(kind: tpkVersion, name: "version", args: @["--version"])]

proc shellCommand(args: openArray[string]): string =
  args.mapIt(quoteShell(it)).join(" ")

# ---------------------------------------------------------------------------
# M75: probe timeout + process-tree kill.
#
# Any executable probe that IS run (an `--version`-style invocation) is
# bounded by a hard wall-clock timeout. A misbehaving probe — a GUI
# binary that launches the full application and never exits, or a
# console tool stuck in an infinite loop — can therefore NEVER hang
# `repro home apply`. On timeout the probe process AND its entire child
# process tree are killed (a GUI app spawns helper children — Chrome's
# GPU / renderer processes — that outlive a bare parent-kill), and the
# probe result is recorded as a structured `timedOut` outcome.
const
  probeStateToken* = "<probe-state>"
    ## Stands for a probe's private state directory in its recorded
    ## output; see ``ToolProbeSpec.scratchStateEnv``.
  probeTimeoutSeconds* = 10
    ## Hard wall-clock bound on every executable probe. 10s is generous
    ## for an `--version` print by a legitimate console tool yet short
    ## enough that a hung probe surfaces quickly.
  probeTimeoutExitCode* = 124
    ## Sentinel exit code recorded for a probe killed by the timeout —
    ## the conventional `timeout(1)` exit status. Distinguishes a
    ## timed-out probe from a probe that genuinely exited 0 or non-zero.

proc killProcessTree(pid: int) =
  ## Kill the process `pid` AND its entire descendant process tree. A
  ## bare parent-kill is not enough: a GUI application spawns helper
  ## children that keep running (and keep the apply effectively
  ## blocked / leave orphans) after the parent dies.
  when defined(windows):
    # `taskkill /T` walks the child process tree; `/F` forces
    # termination. This reaps the whole tree, not just the root.
    discard execCmdEx("taskkill /T /F /PID " & $pid)
  else:
    # POSIX: signal the process group. The child is started in its own
    # session/group below, so a negative-pid kill hits the whole tree.
    discard execCmdEx("kill -KILL -" & $pid & " 2>/dev/null")
    discard execCmdEx("kill -KILL " & $pid & " 2>/dev/null")

proc runProbe(executablePath: string; spec: ToolProbeSpec): ToolProbeResult =
  ## Run an executable probe under a hard wall-clock timeout.
  ##
  ## The probe is launched with `startProcess` (NOT a blocking
  ## `execCmdEx`/`execProcess`) so the wait is bounded: the parent polls
  ## `peekExitCode` against a deadline `probeTimeoutSeconds` in the
  ## future, and on expiry kills the probe's whole process tree. The
  ## probe's stdout+stderr are redirected to a temp file rather than an
  ## OS pipe — a process that fills a pipe buffer while the parent is
  ## blocked in a wait would deadlock; a file sink cannot back-pressure.
  result.spec = spec
  let tmpDir = getTempDir()
  let outPath = tmpDir / ("repro-probe-" & $getCurrentProcessId() & "-" &
    spec.name & "-" & $epochTime().int & ".log")
  # The probe command line: the executable plus the probe args, each
  # `quoteShell`-quoted, with stdout+stderr redirected to a temp FILE.
  # A file sink (not an OS pipe) is deliberate — a chatty probe that
  # fills a pipe buffer while the parent is in a bounded wait could
  # DEADLOCK; a file cannot back-pressure.
  #
  # The shell is invoked via the explicit `args` form
  # (`startProcess(shell, args = @["/c"|"-c", cmdLine])`), NOT
  # `poEvalCommand`: `poEvalCommand` mangles a `>` redirection operator
  # embedded in the command (it is passed to the probe as a literal
  # argument instead of being interpreted by the shell), whereas the
  # `args` form hands `cmd`/`sh` one quoted blob it parses itself —
  # redirection and all.
  let inner = (@[executablePath] & spec.args).mapIt(quoteShell(it)).join(" ")
  # A probe of a tool that keeps writable state gets that state in a
  # directory of its own (see ``ToolProbeSpec.scratchStateEnv``). The rest of
  # the environment is inherited unchanged; a nil table inherits all of it.
  var probeEnv: StringTableRef = nil
  var stateDir = ""
  if spec.scratchStateEnv.len > 0:
    try:
      stateDir = createTempDir("repro-probe-state-", "")
    except OSError as err:
      result.exitCode = -1
      result.output = "probe failed to start: cannot create its state " &
        "directory: " & err.msg
      return
    probeEnv = newStringTable(
      when defined(windows): modeCaseInsensitive else: modeCaseSensitive)
    for key, value in envPairs():
      probeEnv[key] = value
    for name in spec.scratchStateEnv:
      probeEnv[name] = stateDir
  defer:
    if stateDir.len > 0:
      try: removeDir(extendedPath(stateDir))
      except CatchableError: discard
  var process: Process
  try:
    when defined(windows):
      let cmdLine = inner & " > " & quoteShell(outPath) & " 2>&1"
      process = startProcess("cmd.exe", args = @["/c", cmdLine],
        env = probeEnv, options = {})
    else:
      # `poDaemon` asks Nim's POSIX process launcher to put the child in
      # its own process group. That gives `killProcessTree` a portable
      # negative-pid target without depending on a `setsid(1)` binary
      # being present (macOS does not ship one by default).
      let cmdLine = inner & " > " & quoteShell(outPath) & " 2>&1"
      process = startProcess("/bin/sh", args = @["-c", cmdLine],
        env = probeEnv, options = {poDaemon})
  except OSError as err:
    result.exitCode = -1
    result.output = "probe failed to start: " & err.msg
    return

  # Probes are non-interactive; leaving the parent pipe open makes tools such
  # as bzip2 wait for input even after printing their version.
  process.inputStream.close()
  let deadline = epochTime() + probeTimeoutSeconds.float
  var exitCode = -1
  var timedOut = false
  # The poll interval starts at 1 ms and doubles to 50 ms. Most probes
  # (`--version`, the loader's `--verify`) exit within a few milliseconds,
  # and a flat 50 ms first sleep would make each of them cost 50 ms; the
  # cap keeps a long probe from spinning.
  var pollMs = 1
  try:
    while true:
      let code = process.peekExitCode()
      if code != -1:
        exitCode = code
        break
      if epochTime() >= deadline:
        timedOut = true
        # Kill the WHOLE tree — the launched `cmd.exe`/`sh` plus the
        # probe binary plus any GUI helper children it spawned.
        killProcessTree(process.processID)
        # Reap the now-killed parent so no zombie/handle leaks.
        discard process.waitForExit()
        break
      sleep(pollMs)
      pollMs = min(pollMs * 2, 50)
  finally:
    process.close()

  var captured = ""
  if fileExists(extendedPath(outPath)):
    try: captured = readFile(extendedPath(outPath))
    except CatchableError: discard
    try: removeFile(extendedPath(outPath))
    except CatchableError: discard
  if stateDir.len > 0:
    # The resolved spelling first: it can be longer than the created one
    # (macOS `/var` -> `/private/var`) and contain it.
    var spellings = @[stateDir]
    try:
      let resolved = expandFilename(stateDir)
      if resolved != stateDir: spellings.insert(resolved, 0)
    except CatchableError: discard
    for spelling in spellings:
      captured = captured.replace(spelling, probeStateToken)

  if timedOut:
    result.timedOut = true
    result.exitCode = probeTimeoutExitCode
    result.output =
      "probe '" & spec.name & "' timed out after " &
      $probeTimeoutSeconds & "s and was killed (process tree reaped)\n" &
      captured
  else:
    result.exitCode = exitCode
    result.output = captured

proc collectConfiguredProbes(executablePath, packageSelector,
                             executableName: string): seq[ToolProbeResult] =
  for probe in configuredProbes(packageSelector, executableName):
    result.add(runProbe(executablePath, probe))

proc resolvedExecutableContentDigest*(path: string): string =
  ## The CONTENT identity of the executable a tool profile resolved to.
  ##
  ## The profile fingerprint used to hash ``pathSearchList`` — the
  ## verbatim ``$PATH`` the resolver walked. Where we LOOKED is not
  ## evidence about what we FOUND: two hosts with a byte-identical
  ## ``$PATH`` can still ship different ``/usr/bin/gcc``, and two hosts
  ## with different ``$PATH`` can resolve the identical binary. Hashing
  ## the search list therefore bought no soundness while making every
  ## action-cache key a function of the caller's shell.
  ##
  ## ``resolvedExecutablePath`` alone cannot replace it — it is a path
  ## STRING. Dropping the search list without adding a content identity
  ## would let two hosts whose ``/usr/bin/gcc`` differ in content key
  ## identically, trading over-invalidation for a stale-serve hole. This
  ## digest is what closes that: same path + different bytes ⇒ different
  ## key.
  ##
  ## Deliberately NOT memoized on ``(path, size, mtime)``: an in-place
  ## replacement of equal size within one filesystem timestamp tick is
  ## precisely the case the digest exists to catch, and a stat-keyed memo
  ## would reopen the hole it closes. The read is a cold-path cost, paid
  ## once per tool profile per resolution (and tool identities are
  ## themselves cached on disk).
  if path.len == 0:
    return ""
  if not fileExists(extendedPath(path)):
    return "missing"
  try:
    result = "blake3:" & blake3.toHex(blake3.digest(readFile(extendedPath(path))))
  except CatchableError:
    # An unreadable resolved executable is a real, distinguishable state.
    # Returning a sentinel keeps the key stable and never silently equal
    # to a readable file's digest.
    result = "unreadable"

proc sealExecutable*(path: string):
    tuple[digest: string; evidence: ExecutableEvidence] =
  ## ``resolvedExecutableContentDigest(path)`` together with the stat
  ## evidence of the bytes that were read: stat, hash, stat again. The
  ## evidence is recorded only when both stats agree (the file did not change
  ## under the read), stamped with the moment hashing STARTED -- the
  ## reference the racy window is measured from (see ``executable_evidence``).
  if path.len == 0:
    return (digest: "", evidence: ExecutableEvidence())
  let started = nowNs()
  let before = statExecutable(path)
  result.digest = resolvedExecutableContentDigest(path)
  let after = statExecutable(path)
  if before.ok and after.ok and sameFileState(before.evidence, after.evidence):
    result.evidence = before.evidence
    result.evidence.recordedAtNs = started

proc profileFingerprintFor(profile: PathOnlyToolProfile): ContentDigest =
  var payload: seq[byte] = @[]
  # v7 — the profile fingerprint now keys on WHAT WAS RESOLVED, not on
  # WHERE THE RESOLVER LOOKED. ``pathSearchList`` (the verbatim host
  # ``$PATH`` in path-only mode) is no longer hashed; the resolved
  # executable's blake3 content digest is hashed in its place. See
  # ``resolvedExecutableContentDigest`` for why the swap is sound in both
  # directions, and
  # ``tests/unit/t_tool_profile_keys_on_resolution_not_search_path.nim``
  # for the paired assertions.
  #
  # Dropping the search list loses nothing for the non-path adapters
  # either: nix/tarball/scoop/from-source profiles derive
  # ``pathSearchList`` from ``selectedStorePath`` /
  # ``resolvedExecutablePath`` / the recipe artefact dir, all of which
  # remain hashed below. Only path-only mode ever put ambient host state
  # in there.
  #
  # v6 → v7 mechanically invalidates every profile cached under the old
  # scheme, which is required: an old profile carries no
  # ``resolvedExecutableDigest`` and must not be re-used as if it did.
  payload.writeString("reprobuild.toolProfile.v7")
  payload.writeString(profile.installMethod)
  payload.writeString(profile.packageSelector)
  payload.writeString(profile.packageId)
  payload.writeString(profile.nixSelector)
  payload.writeString(profile.tarballUrl)
  payload.writeStringSeq(profile.tarballMirrors)
  payload.writeString(profile.tarballSelectedUrl)
  payload.writeString(profile.tarballSha256)
  payload.writeString(profile.archiveType)
  payload.writeU32Le(uint32(max(profile.stripComponents, 0)))
  payload.writeString(profile.declaredExecutablePath)
  payload.writeString(profile.nixExpressionFile)
  payload.writeStringSeq(profile.realizedStorePaths)
  payload.writeString(profile.selectedStorePath)
  payload.writeString(profile.lockIdentity)
  payload.writeString(profile.realizationBoundary)
  payload.writeString(profile.executableName)
  payload.writeString(profile.resolvedExecutablePath)
  payload.writeString(profile.resolvedExecutableDigest)
  payload.writeStringSeq(profile.pkgConfigSearchList)
  payload.writeStringSeq(profile.cmakePrefixList)
  payload.writeStringSeq(profile.cpathList)
  payload.writeStringSeq(profile.libraryPathList)
  for probe in profile.probes:
    payload.writeByte(byte(ord(probe.spec.kind)))
    payload.writeString(probe.spec.name)
    payload.writeStringSeq(probe.spec.args)
    payload.writeU32Le(uint32(max(probe.exitCode, 0)))
    payload.writeString(probe.output)
  payload.writeByte(byte(ord(profile.adapterStrength)))
  payload.writeByte(byte(ord(profile.cachePortability)))
  payload.writeByte(byte(ord(profile.practicalHardening)))
  payload.writeString(profile.scoopBucket)
  payload.writeString(profile.scoopApp)
  payload.writeString(profile.scoopPinnedVersion)
  payload.writeString(profile.scoopPreferredVersion)
  payload.writeString(profile.scoopResolvedVersion)
  payload.writeString(profile.scoopManifestChecksum)
  payload.writeString(profile.scoopDeclaredManifestChecksum)
  payload.writeString(profile.scoopExecutionProfileChecksum)
  payload.writeByte(byte(ord(profile.scoopRequiresExecutionProfile)))
  payload.writeString(profile.scoopRoot)
  payload.writeString(profile.scoopJunctionTarget)
  blake3DomainDigest(payload, hdActionFingerprint)

proc actionFingerprintFor(identity: ToolActionIdentity): ContentDigest =
  var payload: seq[byte] = @[]
  # See ``profileFingerprintFor`` — v6 → v7 swaps the hashed
  # ``pathSearchList`` for the resolved executable's content digest, for
  # the same reason and with the same paired guarantees. The action
  # identity keys a second, parallel structure; if the digest reached the
  # profile but not here, the action fingerprint would still be blind to
  # the tool's content.
  payload.writeString("reprobuild.toolAction.v7")
  payload.writeString(identity.providerEntrypointId)
  payload.writeString(identity.installMethod)
  payload.writeString(identity.packageSelector)
  payload.writeString(identity.packageId)
  payload.writeString(identity.nixSelector)
  payload.writeString(identity.tarballUrl)
  payload.writeStringSeq(identity.tarballMirrors)
  payload.writeString(identity.tarballSelectedUrl)
  payload.writeString(identity.tarballSha256)
  payload.writeString(identity.archiveType)
  payload.writeU32Le(uint32(max(identity.stripComponents, 0)))
  payload.writeString(identity.declaredExecutablePath)
  payload.writeString(identity.nixExpressionFile)
  payload.writeStringSeq(identity.realizedStorePaths)
  payload.writeString(identity.selectedStorePath)
  payload.writeString(identity.lockIdentity)
  payload.writeString(identity.realizationBoundary)
  payload.writeString(identity.executableName)
  payload.writeString(identity.subcommand)
  payload.writeString(identity.resolvedExecutablePath)
  payload.writeString(identity.resolvedExecutableDigest)
  payload.writeStringSeq(identity.pkgConfigSearchList)
  payload.writeStringSeq(identity.cmakePrefixList)
  payload.writeStringSeq(identity.cpathList)
  payload.writeStringSeq(identity.libraryPathList)
  for probe in identity.probes:
    payload.writeByte(byte(ord(probe.spec.kind)))
    payload.writeString(probe.spec.name)
    payload.writeStringSeq(probe.spec.args)
    payload.writeU32Le(uint32(max(probe.exitCode, 0)))
    payload.writeString(probe.output)
  payload.writeByte(byte(ord(identity.adapterStrength)))
  payload.writeByte(byte(ord(identity.cachePortability)))
  payload.writeByte(byte(ord(identity.practicalHardening)))
  payload.writeString(identity.scoopBucket)
  payload.writeString(identity.scoopApp)
  payload.writeString(identity.scoopPinnedVersion)
  payload.writeString(identity.scoopPreferredVersion)
  payload.writeString(identity.scoopResolvedVersion)
  payload.writeString(identity.scoopManifestChecksum)
  payload.writeString(identity.scoopExecutionProfileChecksum)
  payload.writeString(identity.scoopRoot)
  payload.writeString(identity.scoopJunctionTarget)
  blake3DomainDigest(payload, hdActionFingerprint)

proc refreshProfileIdentity*(profile: var PathOnlyToolProfile) =
  ## The single place a profile's identity is sealed: hash the resolved
  ## executable's bytes, then fingerprint.
  ##
  ## ## The invariant, and what actually holds it up
  ##
  ## ``profileFingerprint`` is assigned in exactly two places in this
  ## repository: here, and ``readPathOnlyBuildIdentity`` reading one back
  ## off disk. No object literal sets it. So a profile's fingerprint is
  ## either computed here or it is the type's zero value —
  ## ``0000…0000`` — and a zero-valued fingerprint is NOT a distinct
  ## identity: every unsealed profile carries the same one and they all
  ## compare EQUAL.
  ##
  ## That was not a hypothetical. ``mkAuxChannelProducerProfile`` (the
  ## SC-3 library-channel adapter) returned an object literal and never
  ## sealed, so two cross-repo library producers with entirely different
  ## realized include / lib directories both fingerprinted ``0000…0000``
  ## and were indistinguishable to everything downstream that keys on the
  ## field. Whether a docstring here claims otherwise does not change
  ## that; the claim has to be paid for at the construction sites. Both
  ## sites that were skipping the seal now call it:
  ##
  ##   * ``mkAuxChannelProducerProfile`` (this module), and
  ##   * the synthetic metadata-selection profiles in
  ##     ``repro_cli_support.selectedToolIdentitySelectors`` — which is
  ##     why this proc is exported.
  ##
  ## Adding an adapter means adding a call here. There is no compiler
  ## check for that, so it is stated where the field is declared as well
  ## (see ``PathOnlyToolProfile.profileFingerprint``).
  let sealed = sealExecutable(profile.resolvedExecutablePath)
  profile.resolvedExecutableDigest = sealed.digest
  profile.executableEvidence = sealed.evidence
  profile.profileFingerprint = profileFingerprintFor(profile)

type
  ExecutableCheck* = enum
    ecCurrent    ## stat evidence matched and is not racy: nothing read
    ecRefreshed  ## re-hashed, same digest: the evidence was refreshed
    ecChanged    ## missing, changed under the read, or a different digest

proc verifyResolvedExecutable*(profile: var PathOnlyToolProfile):
    ExecutableCheck =
  ## The per-hit check of a cached profile's executable (ReproOS M7 sibling
  ## (7); see ``executable_evidence``). One stat; a re-hash only on an
  ## evidence mismatch or racy evidence; a different digest is
  ## ``ecChanged`` -- the caller must treat the whole identity as a miss.
  let path = profile.resolvedExecutablePath
  if path.len == 0:
    return ecCurrent
  let current = statExecutable(path)
  if not current.ok:
    return ecChanged
  let recorded = profile.executableEvidence
  if sameFileState(recorded, current.evidence) and not recorded.racy:
    return ecCurrent
  let sealed = sealExecutable(path)
  if not sealed.evidence.recorded:
    # The file changed while it was being read (or vanished): whatever the
    # digest says, it is not evidence of the recorded bytes.
    return ecChanged
  if sealed.digest != profile.resolvedExecutableDigest:
    return ecChanged
  profile.executableEvidence = sealed.evidence
  ecRefreshed

proc verifyIdentityExecutables*(identity: var PathOnlyBuildIdentity):
    tuple[current: bool; refreshed: bool] =
  ## Every profile's executable, then every action identity's mirror of it:
  ## ``current`` is false as soon as one is ``ecChanged``, or an action
  ## identity names an executable / digest no verified profile carries.
  ## ``refreshed`` is true when some evidence was refreshed and the identity
  ## should be written back.
  var verified = initTable[string, string]()
  for profile in identity.profiles.mitems:
    case verifyResolvedExecutable(profile)
    of ecChanged:
      return (current: false, refreshed: false)
    of ecRefreshed:
      result.refreshed = true
    of ecCurrent:
      discard
    if profile.resolvedExecutablePath.len > 0:
      verified[profile.resolvedExecutablePath] =
        profile.resolvedExecutableDigest
  for action in identity.actionIdentities:
    if action.resolvedExecutablePath.len == 0:
      continue
    if not verified.hasKey(action.resolvedExecutablePath) or
        verified[action.resolvedExecutablePath] !=
          action.resolvedExecutableDigest:
      return (current: false, refreshed: false)
  result.current = true

proc findExecutableOnPath(executableName: string;
                          pathSearchList: openArray[string]): string =
  if executableName.len == 0:
    return ""
  when defined(windows):
    # Windows: executables have extensions (.exe, .cmd, .bat, .com) and
    # there is no POSIX execute-permission bit. Probe each PATH entry for the
    # standard executable suffixes from PATHEXT, falling back to common defaults
    # when PATHEXT is unset. Try extensioned candidates first so we never
    # accidentally pick up a POSIX shell-script shim with no extension (those
    # cannot be CreateProcess'd as Win32 apps). Only fall back to the bare name
    # if the caller already supplied an extension in the name itself.
    var suffixes: seq[string] = @[]
    let pathExt = getEnv("PATHEXT")
    if pathExt.len > 0:
      for ext in pathExt.split(';'):
        let lowered = ext.strip().toLowerAscii()
        if lowered.len > 0:
          suffixes.add(lowered)
    else:
      suffixes.add(".exe")
      suffixes.add(".cmd")
      suffixes.add(".bat")
      suffixes.add(".com")
    let nameHasExt = executableName.splitFile.ext.len > 0
    if nameHasExt:
      suffixes.insert("", 0)
    for dir in pathSearchList:
      if dir.len == 0:
        continue
      for suffix in suffixes:
        let candidate = dir / (executableName & suffix)
        if fileExists(extendedPath(candidate)):
          return absolutePath(candidate)
    return ""
  else:
    for dir in pathSearchList:
      if dir.len == 0:
        continue
      let candidate = dir / executableName
      if fileExists(extendedPath(candidate)) and {fpUserExec, fpGroupExec, fpOthersExec}.anyIt(
            it in getFilePermissions(extendedPath(candidate))):
        return absolutePath(candidate)
    ""

proc readSidecarToolProfile(sidecarPath: string): Table[string, string] =
  if not fileExists(extendedPath(sidecarPath)):
    return
  for line in readFile(extendedPath(sidecarPath)).splitLines:
    let stripped = line.strip()
    if stripped.len == 0 or stripped.startsWith("#") or
        stripped == "reprobuild-tool-profile-v1":
      continue
    let marker = stripped.find('=')
    if marker <= 0:
      continue
    result[stripped[0 ..< marker]] = stripped[marker + 1 .. ^1]

proc sidecarToolProfile(path: string): Table[string, string] =
  readSidecarToolProfile(path & ".repro-tool-profile")

type
  SidecarDirectory = object
    names: HashSet[string]
    probeCandidates: bool

  SidecarPathLookup = ref object
    directories: Table[string, SidecarDirectory]

proc asciiPathComponent(value: string): bool =
  for ch in value:
    if ord(ch) > 127 or ch in {'/', '\\', ':'}:
      return false
  true

proc mayHaveSidecar(lookup: SidecarPathLookup; dir, name: string): bool =
  if lookup.isNil or not asciiPathComponent(name):
    return true
  if not lookup.directories.hasKey(dir):
    var directory = SidecarDirectory(names: initHashSet[string]())
    try:
      for _, path in walkDir(extendedPath(dir), relative = true, checkDir = true):
        # Non-ASCII case/normalization rules depend on the mounted filesystem.
        # An uncertain directory retains the original per-candidate lookup.
        if not asciiPathComponent(path):
          directory.probeCandidates = true
        elif path.toLowerAscii.endsWith(".repro-tool-profile"):
          directory.names.incl(path.toLowerAscii)
    except OSError as error:
      when defined(windows):
        directory.probeCandidates = error.errorCode notin [2'i32, 3'i32]
      else:
        directory.probeCandidates = error.errorCode notin [2'i32, 20'i32]
    lookup.directories[dir] = directory
  lookup.directories[dir].probeCandidates or
    name.toLowerAscii in lookup.directories[dir].names

proc findToolProfileSidecarOnPath(executableName: string;
                                  pathSearchList: openArray[string];
                                  lookup: SidecarPathLookup = nil): string =
  ## Look for a freestanding ``<dir>/<executableName>.repro-tool-profile``
  ## on PATH. Generators that already know the tool's absolute location
  ## (e.g. the CMake Reprobuild generator, which gets the compiler path
  ## from CMAKE_<LANG>_COMPILER) write just the profile sidecar into a
  ## bin/ marker dir and rely on this lookup so the resolver does not
  ## also require a wrapper executable to be present on PATH. The sidecar
  ## carries the real ``resolvedExecutablePath``; nothing in the engine's
  ## launch path consults the bin/ marker dir at run time.
  if executableName.len == 0:
    return ""
  for dir in pathSearchList:
    if dir.len == 0:
      continue
    let name = executableName & ".repro-tool-profile"
    if not mayHaveSidecar(lookup, dir, name):
      continue
    let candidate = dir / name
    if fileExists(extendedPath(candidate)):
      return absolutePath(candidate)
  ""

proc applySidecarProfile(profile: var PathOnlyToolProfile;
                         sidecar: Table[string, string]) =
  if sidecar.len == 0:
    return
  if sidecar.hasKey("installMethod"):
    profile.installMethod = sidecar["installMethod"]
  if sidecar.hasKey("packageId"):
    profile.packageId = sidecar["packageId"]
  if sidecar.hasKey("nixSelector"):
    profile.nixSelector = sidecar["nixSelector"]
  if sidecar.hasKey("declaredExecutablePath"):
    profile.declaredExecutablePath = sidecar["declaredExecutablePath"]
  if sidecar.hasKey("selectedStorePath"):
    profile.selectedStorePath = sidecar["selectedStorePath"]
  if sidecar.hasKey("lockIdentity"):
    profile.lockIdentity = sidecar["lockIdentity"]
  if sidecar.hasKey("realizationBoundary"):
    profile.realizationBoundary = sidecar["realizationBoundary"]
  if sidecar.hasKey("pathSearchList"):
    profile.pathSearchList = splitPathList(sidecar["pathSearchList"])
  if sidecar.hasKey("resolvedExecutablePath"):
    profile.resolvedExecutablePath = sidecar["resolvedExecutablePath"]
  if sidecar.hasKey("adapterStrength"):
    case sidecar["adapterStrength"]
    of "strong":
      profile.adapterStrength = asStrong
    of "weak":
      profile.adapterStrength = asWeak
    else:
      discard
  if sidecar.hasKey("cachePortability"):
    case sidecar["cachePortability"]
    of "portable":
      profile.cachePortability = cpPortable
    of "local-only":
      profile.cachePortability = cpLocalOnly
    else:
      discard

proc libraryOutputPath(path: string): bool =
  ## Whether a declared ``executablePath`` names a header or a library
  ## (``include/zstd.h``, ``lib/libxcvt.so``) rather than a program.
  let normalized = path.replace('\\', '/')
  for root in ["include/", "lib/", "lib64/"]:
    if normalized.startsWith(root): return true

proc selectsLibraryOutputs*(useDef: InterfaceToolUse): bool =
  ## Whether ``useDef`` selects a package for its headers and libraries
  ## instead of for a program: it declares ``nixPackage`` / ``tarball`` arms
  ## and every one of them anchors on a header or library path (the
  ## ``zstd-dev`` / ``libxcvt`` convention, Package-Model.md §"Environment-
  ## provided library prefixes"). A program of the same name on ``$PATH`` is
  ## not that package: ``zstd`` the CLI carries no ``zstd.h``.
  var anchors = 0
  for arm in useDef.nixProvisioning:
    inc anchors
    if not libraryOutputPath(arm.executablePath): return false
  for arm in useDef.tarballProvisioning:
    inc anchors
    if not libraryOutputPath(arm.executablePath): return false
  anchors > 0

proc enforcePathToolVersionRange(profile: PathOnlyToolProfile;
                                 useDef: InterfaceToolUse)
  ## Defined beside `enforceUsesVersionRange`.

proc enforceUsablePathCCompiler(profile: PathOnlyToolProfile;
                                useDef: InterfaceToolUse;
                                probeCacheDir = "")
  ## Defined beside `enforcePathToolVersionRange`.

proc addPathToolNixDarwinSdkLibraryChannels*(
    profile: var PathOnlyToolProfile)
  ## Defined beside `addNixDarwinSdkLibraryChannels`.

type
  UnwrappedNixCompilerOnPath* = object of OSError
    ## A C or C++ compiler driver path mode found on ``$PATH`` (or that a
    ## profile sidecar names) inside a Nix store entry that is not a
    ## cc-wrapper (``unwrappedNixCompilerStoreEntry``). Distinct, like
    ## ``UsesVersionOutOfRange``, so callers can tell "this tool is on PATH
    ## and refused" from "this tool is absent".

proc pathModeRemedy*(useDef: InterfaceToolUse): string
  ## Defined beside `hasHostTarballProvisioning`.

proc unwrappedNixCompilerRefusal*(useDef: InterfaceToolUse;
                                  resolved: string;
                                  storeDir = nixStoreDir()): string =
  ## The refusal, or "", for a compiler driver ``useDef`` resolved to
  ## ``resolved`` in path mode.
  ##
  ## Path mode takes the first match on ``$PATH``. A dev shell that lists
  ## ``libclang`` (or ``clang-unwrapped``) whole propagates the unwrapped
  ## clang, whose directory can come before the wrapper's. Taken, it fails
  ## far away: rustc finds its linker as ``cc`` by bare name from the
  ## declared compiler's directory, and the unwrapped ``bin/`` has none
  ## (cargo: "linker `cc` not found"); a compile finds no libc headers. The
  ## unwrapped driver injects no libc or SDK paths, so it is nobody's C
  ## compiler, and it is refused here, naming where it was found, the way
  ## ``REPRO_BOOTSTRAP_CC`` refuses one. Like an out-of-range version, the
  ## refusal is final: later matches on ``$PATH`` are not tried, so which
  ## executable a build uses still depends only on the ``$PATH`` order.
  ##
  ## Only the compiler driver names are checked
  ## (``NixCCompilerDriverNames``): ``clang-format`` or ``clang-tidy`` from
  ## the same entry run fine unwrapped.
  if useDef.executableName notin NixCCompilerDriverNames:
    return ""
  let entry = unwrappedNixCompilerStoreEntry(resolved, storeDir)
  if entry.len == 0:
    return ""
  "tool-resolution failed: " & useDef.executableName & " requested by uses \"" &
    useDef.rawConstraint & "\" resolved on PATH to " & resolved &
    ", an unwrapped Nix compiler (store entry " & entry & " is not a " &
    "cc-wrapper: it has no nix-support/" & NixWrapperOrigCcManifest &
    "). An unwrapped compiler injects no libc, crt or SDK paths, and its " &
    "bin/ directory has no `cc`, which rustc runs as its linker, so it " &
    "cannot be the C compiler. Put a wrapped compiler (a `clang-wrapper-*` " &
    "or `gcc-wrapper-*` store path, e.g. nixpkgs' `clang` or `stdenv.cc`) " &
    "ahead of it on PATH; a dev shell usually propagates the unwrapped one " &
    "from listing `libclang` or `clang-unwrapped` whole, where only its " &
    "`lib` output is wanted. " & pathModeRemedy(useDef)

proc enforceWrappedNixCompiler(useDef: InterfaceToolUse; resolved: string) =
  ## Raise ``UnwrappedNixCompilerOnPath`` for ``unwrappedNixCompilerRefusal``.
  let refusal = unwrappedNixCompilerRefusal(useDef, resolved)
  if refusal.len > 0:
    raise newException(UnwrappedNixCompilerOnPath, refusal)

type PathModeRealizationName = object
  kind: string          ## `nix`, `tarball`, `scoop`
  executablePath: string
  names: seq[string]    ## the names the realization puts on PATH
  location: SourceLocation

proc pathModeProgramName(executablePath: string): string =
  ## The name a realization's ``executablePath`` is invoked by from PATH:
  ## its file name, without a Windows executable extension.
  result = executablePath.replace('\\', '/').extractFilename
  for ext in [".exe", ".cmd", ".bat"]:
    if result.toLowerAscii.endsWith(ext):
      return result[0 ..< result.len - ext.len]

proc hostRealizationNames(useDef: InterfaceToolUse):
    seq[PathModeRealizationName] =
  ## The realizations of ``useDef`` that apply to this host, each with the
  ## names it would put on PATH: Nix records on POSIX hosts, the tarball
  ## record the selector picks for this host (and its alias), Scoop records
  ## on Windows. A record with no ``executablePath`` names nothing.
  when not defined(windows):
    for record in useDef.nixProvisioning:
      if record.executablePath.len > 0:
        result.add(PathModeRealizationName(kind: "nix",
          executablePath: record.executablePath,
          names: @[pathModeProgramName(record.executablePath)],
          location: record.location))
  let choice = selectTarballRecord(useDef.tarballProvisioning,
    hostRealizationTarget())
  if choice.index >= 0 and choice.index < useDef.tarballProvisioning.len:
    let record = useDef.tarballProvisioning[choice.index]
    if record.executablePath.len > 0:
      var names = @[pathModeProgramName(record.executablePath)]
      if record.executableAlias.len > 0:
        names.add(pathModeProgramName(record.executableAlias))
      result.add(PathModeRealizationName(kind: "tarball",
        executablePath: record.executablePath, names: names,
        location: record.location))
  when defined(windows):
    for record in useDef.scoopProvisioning:
      if record.executablePath.len > 0:
        result.add(PathModeRealizationName(kind: "scoop",
          executablePath: record.executablePath,
          names: @[pathModeProgramName(record.executablePath)],
          location: record.location))

proc describeRealization(r: PathModeRealizationName): string =
  "its " & r.kind & " realization (" & r.location.file & ":" &
    $r.location.line & ", executablePath \"" & r.executablePath & "\")"

proc pathModeExecutableName*(useDef: InterfaceToolUse): string =
  ## The program name path mode looks up on PATH for ``useDef``.
  ##
  ## External-Package-Catalog-Adapters.md, "PATH-Only Bootstrap Mode": path
  ## mode keeps the same typed executable surface as the other modes and
  ## changes only where the executable comes from. A ``uses:`` selector is a
  ## PACKAGE name, and the executable a package provides is named by its
  ## realizations' ``executablePath``. Probing PATH for the selector made a
  ## package whose binary is not named after it (``uses:
  ## "elevenlabs_ffmpeg"``, realized as ``bin/ffmpeg``) resolve in nix mode
  ## and fail in path mode.
  ##
  ## Refusals are ``OSError``s, as path mode's other tool-resolution
  ## failures are.
  ##
  ## * An explicit ``executable <selector>: name: "<binary>"`` (folded into
  ##   ``executableName`` by the interface lift) is the name, and every
  ##   realization for this host must provide it; one that names another
  ##   binary is refused, naming both, since the two declarations cannot
  ##   both describe the package.
  ## * Otherwise the selector stays the name when every realization for
  ##   this host provides it (including a tarball's ``executableAlias``), and
  ##   when the package declares no realization with an ``executablePath``.
  ## * Otherwise the realizations' program name is the name; realizations
  ##   naming different programs are refused, because nothing says which one
  ##   the ``uses:`` means.
  let realizations = hostRealizationNames(useDef)
  let explicit = useDef.executableName.len > 0 and
    useDef.executableName != useDef.packageSelector
  if explicit:
    for r in realizations:
      if useDef.executableName notin r.names:
        raise newException(OSError, "tool-resolution failed: " &
          useDef.packageSelector & " declares its executable as \"" &
          useDef.executableName & "\" (executable " &
          useDef.packageSelector & ": name:), but " & describeRealization(r) &
          " provides \"" & r.names[0] & "\"; path mode cannot tell which " &
          "binary uses \"" & useDef.rawConstraint & "\" means. Make the " &
          "two declarations name the same program")
    return useDef.executableName
  let selector =
    if useDef.executableName.len > 0: useDef.executableName
    else: useDef.packageSelector
  if realizations.len == 0:
    return selector
  var allProvideSelector = true
  for r in realizations:
    if selector notin r.names:
      allProvideSelector = false
  if allProvideSelector:
    return selector
  var programs: seq[string] = @[]
  for r in realizations:
    if r.names[0] notin programs:
      programs.add(r.names[0])
  if programs.len == 1:
    return programs[0]
  var described: seq[string] = @[]
  for r in realizations:
    described.add(describeRealization(r))
  raise newException(OSError, "tool-resolution failed: the realizations " &
    "of " & useDef.packageSelector & " for this host name different " &
    "programs (" & programs.join(", ") & "): " & described.join("; ") &
    ". Declare `executable " & useDef.packageSelector & ": name: " &
    "\"<binary>\"` to say which one uses \"" & useDef.rawConstraint &
    "\" means")

proc resolvePathOnlyTool(useDef: InterfaceToolUse; pathValue: string;
                         lookup: SidecarPathLookup;
                         hostPath = true;
                         probeCacheDir = ""): PathOnlyToolProfile =
  ## ``hostPath``: ``pathValue`` is the host's ``$PATH``, so what it yields
  ## is checked before it is taken. An executable whose version probe
  ## reports a version outside the recipe's declared ``uses:`` range is
  ## refused with ``UsesVersionOutOfRange`` (``enforcePathToolVersionRange``),
  ## and a C or C++ compiler driver that cannot compile a trivial C file the
  ## way the C conventions invoke it is refused with
  ## ``UnusableCCompilerOnPath`` (``enforceUsablePathCCompiler``). Every host
  ## ``$PATH`` lookup does both; only ``toolProfileFor``'s cross-repo
  ## producer arm passes ``false``, because that search list is a sibling
  ## recipe's realized bin dirs, not the host's ``$PATH``, and a sibling's
  ## realization is not checked on any other route either.
  ##
  ## ``probeCacheDir``: where a compiler driver's passing probe is recorded,
  ## so a later process does not compile the probe again
  ## (``probeCCompiler``). Empty: the verdict is remembered in-process only.
  let searchList = splitPathList(pathValue)
  # The program a realization names, not the `uses:` selector
  # (`pathModeExecutableName`).
  var useDef = useDef
  useDef.executableName = pathModeExecutableName(useDef)

  # Sidecar-first lookup: when a generator already knows the tool's
  # absolute path and drops a `<name>.repro-tool-profile` on PATH, honour
  # that profile directly. The sidecar's `resolvedExecutablePath` IS the
  # tool; no wrapper executable file needs to exist next to it.
  let sidecarPath =
    findToolProfileSidecarOnPath(useDef.executableName, searchList, lookup)
  if sidecarPath.len > 0:
    let sidecar = readSidecarToolProfile(sidecarPath)
    let resolvedFromSidecar = sidecar.getOrDefault("resolvedExecutablePath")
    if resolvedFromSidecar.len > 0 and
        fileExists(extendedPath(resolvedFromSidecar)):
      enforceWrappedNixCompiler(useDef, resolvedFromSidecar)
      result = PathOnlyToolProfile(
        installMethod: "path",
        packageSelector: useDef.packageSelector,
        packageId: useDef.packageSelector,
        declaredExecutablePath: useDef.executableName,
        executableName: useDef.executableName,
        pathSearchList: searchList,
        resolvedExecutablePath: resolvedFromSidecar,
        adapterStrength: asWeak,
        cachePortability: cpLocalOnly)
      result.applySidecarProfile(sidecar)
      result.probes = collectConfiguredProbes(result.resolvedExecutablePath,
        useDef.packageSelector, useDef.executableName)
      if hostPath:
        enforcePathToolVersionRange(result, useDef)
        enforceUsablePathCCompiler(result, useDef, probeCacheDir)
      addPathToolNixDarwinSdkLibraryChannels(result)
      refreshProfileIdentity(result)
      return

  let resolved = findExecutableOnPath(useDef.executableName, searchList)
  if resolved.len == 0:
    raise newException(OSError,
      "tool-resolution failed: " & useDef.executableName &
      " requested by uses \"" & useDef.rawConstraint &
      "\" was not found in PATH while --tool-provisioning=path is active")
  # Before any probe runs: an unwrapped compiler is refused for what it is,
  # not for whatever its version probe or a later compile reports.
  enforceWrappedNixCompiler(useDef, resolved)

  result = PathOnlyToolProfile(
    installMethod: "path",
    packageSelector: useDef.packageSelector,
    packageId: useDef.packageSelector,
    declaredExecutablePath: useDef.executableName,
    executableName: useDef.executableName,
    pathSearchList: searchList,
    resolvedExecutablePath: resolved,
    adapterStrength: asWeak,
    cachePortability: cpLocalOnly)
  result.applySidecarProfile(sidecarToolProfile(resolved))

  result.probes = collectConfiguredProbes(resolved,
    useDef.packageSelector, useDef.executableName)
  if hostPath:
    enforcePathToolVersionRange(result, useDef)
    enforceUsablePathCCompiler(result, useDef, probeCacheDir)
  addPathToolNixDarwinSdkLibraryChannels(result)

  refreshProfileIdentity(result)

proc resolvePathOnlyTool*(useDef: InterfaceToolUse;
                          pathValue = getEnv("PATH")): PathOnlyToolProfile =
  resolvePathOnlyTool(useDef, pathValue, nil)

proc environmentPrefixSignature(useDef: InterfaceToolUse): string
  ## Defined beside `resolveEnvironmentPrefixTool`.

proc pathOnlyResolutionSignature(useDef: InterfaceToolUse; pathValue: string;
                                 lookup: SidecarPathLookup): string =
  ## WHERE path-mode resolution lands for ``useDef`` under ``pathValue`` —
  ## and nothing else. No executable is opened and no probe is spawned;
  ## a selected profile sidecar is read to obtain its executable path.
  ##
  ## This mirrors ``resolvePathOnlyTool``'s lookup exactly (sidecar-first,
  ## then ``findExecutableOnPath``, same order, same predicates) and stops
  ## at the answer. It exists so a caller that would otherwise fold the
  ## verbatim host ``$PATH`` into a cache key can fold the RESOLUTION
  ## instead: two ``$PATH`` values that select the same executable for
  ## every declared use produce byte-identical signatures, and a ``$PATH``
  ## that selects a DIFFERENT executable for any of them — a prepended
  ## shadow, a removed directory — produces a different one.
  ##
  ## Deliberately NOT a content identity. The question it answers is
  ## "would the resolver look somewhere else now?", which is the question
  ## a re-resolution decision asks. A content change at an unchanged path
  ## is a different question and is answered downstream by
  ## ``resolvedExecutableDigest`` on the profile itself (see
  ## ``refreshProfileIdentity``), which is computed only once resolution
  ## has actually run.
  ##
  ## Keep this in lockstep with ``resolvePathOnlyTool``: if that resolver
  ## grows a new way to pick an executable out of ``$PATH``, this must
  ## grow the same branch or the key stops covering it.
  ##
  ## A library realized through an ``environmentPrefix`` arm has no
  ## executable to look up: its answer IS the prefix and the bytes of the
  ## files that make it the library (Package-Model.md §"Environment-provided
  ## library prefixes"). Without that here, the tool-identity cache would
  ## serve the first resolution's hashes after the library was replaced.
  if useDef.environmentPrefixProvisioning.len > 0:
    return "environmentPrefix\x1f" & environmentPrefixSignature(useDef)
  if selectsLibraryOutputs(useDef):
    # ``toolProfileFor`` never looks a library selection up on ``$PATH``, so
    # no ``$PATH`` value changes where it lands.
    return "library\x1f" & useDef.packageSelector
  let searchList = splitPathList(pathValue)
  let sidecarPath =
    findToolProfileSidecarOnPath(useDef.executableName, searchList, lookup)
  if sidecarPath.len > 0:
    let sidecar = readSidecarToolProfile(sidecarPath)
    let resolvedFromSidecar = sidecar.getOrDefault("resolvedExecutablePath")
    if resolvedFromSidecar.len > 0 and
        fileExists(extendedPath(resolvedFromSidecar)):
      return "sidecar\x1f" & sidecarPath & "\x1f" & resolvedFromSidecar
  "executable\x1f" & findExecutableOnPath(useDef.executableName, searchList)

proc pathOnlyResolutionSignature*(useDef: InterfaceToolUse;
                                  pathValue = getEnv("PATH")): string =
  pathOnlyResolutionSignature(useDef, pathValue, nil)

proc pathOnlyResolutionSignatures*(uses: openArray[InterfaceToolUse];
                                   pathValue = getEnv("PATH")): seq[string] =
  ## Share directory discovery only within this resolution operation. A later
  ## operation must see added or removed profiles, including in daemon mode.
  let lookup = SidecarPathLookup()
  for useDef in uses:
    result.add(pathOnlyResolutionSignature(useDef, pathValue, lookup))

const RemovedContributorSelectorEnv* = "REPRO_PROVISIONING_CONTRIBUTOR"
  ## The environment-variable pseudo-lock M7 deliverable 3 removed. It is not
  ## read as a selection any more; a non-empty value REFUSES provisioning
  ## selection (``refuseRemovedContributorSelector``) rather than being
  ## ignored, so a caller that still relies on it learns that it no longer
  ## selects anything instead of silently getting another contributor.

proc refuseRemovedContributorSelector(packageSelector: string) =
  ## Refuse loudly while the removed selector is still set. Ignoring it
  ## would be silent: whoever set it expects contributor X, and would get
  ## the lock's or the unique eligible contributor instead with no signal.
  ## Honouring it would let the environment override the committed lock.
  let value = getEnv(RemovedContributorSelectorEnv)
  if value.len > 0:
    raise newException(ValueError,
      "tool-resolution failed: " & RemovedContributorSelectorEnv &
      " is set (\"" & value & "\") while resolving package \"" &
      packageSelector & "\", but selecting a provisioning contributor " &
      "through the environment was removed (ReproOS M7 deliverable 3). A " &
      "contribution is selected only by the committed lock (the repro.lock " &
      "`provisioning` records) or an explicit curator policy, and the " &
      "environment never overrides either. Unset " &
      RemovedContributorSelectorEnv & "; to pin a contributor, lock the " &
      "selection.")

proc contributorPin(useDef: InterfaceToolUse;
                    honorRequestedContributor = true): Option[string] =
  ## The contributor pin the ``uses:`` planners hand to
  ## ``realization_selection``: the resolver's ``provisioningPin`` -- the
  ## committed lock or an explicit curator policy, already checked against
  ## the composed catalogs and the consumer's artifact -- re-checked here,
  ## else ``none``, under which a unique eligible contributor selects and
  ## more than one refuses (Provisioning-Contributions.md, Resolution).
  ## Import order never decides, and neither does the environment: the
  ## removed ``REPRO_PROVISIONING_CONTRIBUTOR`` refuses while it is set.
  ##
  ## ``honorRequestedContributor = false`` is reprobuild's own bootstrap
  ## selection (the archive extractor a tarball edge depends on), which no
  ## user selection is about: the removed environment selector is not
  ## consulted for it at all, neither to select nor to refuse.
  if honorRequestedContributor:
    refuseRemovedContributorSelector(useDef.packageSelector)
  let pin = useDef.provisioningPin
  if not pin.isPinned:
    return none(string)
  let defects = pinDefects(pin)
  if defects.len > 0:
    raise newException(ValueError,
      "tool-resolution failed: malformed provisioning pin on package \"" &
      useDef.packageSelector & "\": " & defects.join("; "))
  if pin.packageName != useDef.packageSelector:
    raise newException(ValueError,
      "tool-resolution failed: the provisioning pin on package \"" &
      useDef.packageSelector & "\" was made for package \"" &
      pin.packageName & "\"")
  some(pin.contributor)

proc contributorLockIdentity(contributor: string; pin: ProvisioningPin;
                             realizationIdentity: string): string =
  ## The plan's lock identity. A PINNED selection additionally binds the
  ## contribution fingerprint the resolver verified, so the realized prefix
  ## (``unifiedPrefixPath``), the tool profile fingerprint and the typed-tool
  ## action fingerprint all move when only the contribution changes -- the
  ## realization and build edges that selected it are invalidated -- while
  ## the lock's ``lockIdentityOf`` (typechecking) does not
  ## (Provisioning-Contributions.md, Locks And Snapshots; M7 deliverable 4).
  ## Unpinned, it is ``realization_selection.contributorLockIdentity``, the
  ## identity a home profile records for the same record.
  if pin.isPinned:
    "contributor:" & contributor & "\ncontribution:" &
      pin.contributionFingerprint & "\n" & realizationIdentity
  else:
    contributorLockIdentity(contributor, realizationIdentity)

proc lockedRealizationOf(useDef: InterfaceToolUse): string =
  ## The realization lock identity a COMMITTED-LOCK pin names, or "" when
  ## the use is unpinned or the pin selects a contributor only (curator
  ## policy / unique eligible).
  if useDef.provisioningPin.isPinned:
    useDef.provisioningPin.realizationLockIdentity
  else:
    ""

proc refuseLockedRealizationMissing(useDef: InterfaceToolUse;
                                    family, scope: string) {.noreturn.} =
  raise newException(ValueError,
    "tool-resolution failed: the provisioning selection for package \"" &
    useDef.packageSelector & "\" pins realization \"" &
    useDef.provisioningPin.realizationLockIdentity & "\" of " &
    describePin(useDef.provisioningPin) & ", but the pinned contributor " &
    "declares no " & family & " realization with that lock identity" &
    scope & ". The locked realization is not replaced by another of the " &
    "contributor's realizations: provision the package in the family the " &
    "lock pins, or refresh the lock.")

proc lockedCandidates[T](useDef: InterfaceToolUse; records: seq[T]):
    tuple[records: seq[T]; positions: seq[int]] =
  ## ``records`` narrowed to the realization a committed-lock pin names: the
  ## pinned contributor's entries whose DECLARED ``lockIdentity`` is the one
  ## the lock records (``applyProvisioningPins`` checked that the record
  ## declares it exactly once). Every record when the use is unpinned or
  ## pinned by contributor only. ``positions`` maps back into ``records``.
  let wanted = lockedRealizationOf(useDef)
  for i, record in records:
    if wanted.len == 0 or
        (record.contributor == useDef.provisioningPin.contributor and
         record.lockIdentity == wanted):
      result.records.add(record)
      result.positions.add(i)

proc targetScope(target: RealizationTarget): string =
  ## " for host cpu=... os=..." -- the scope a tarball diagnostic names.
  if target.isHost:
    " for host cpu=" & $target.platform.family & " os=" & $target.os
  else:
    " for target " & describeTarget(target)

proc selectionFailure(useDef: InterfaceToolUse; kind: RealizationKind;
                      choice, unpinned: KindChoice; pin: Option[string];
                      target: RealizationTarget): ref ValueError =
  ## The ``uses:`` wording of a per-kind selection failure. The decision is
  ## ``realization_selection``'s; only the sentence is the recipe path's.
  ## ``unpinned`` is the same selection made without the contributor pin:
  ## it names the contributors a pin is not relaxed to.
  case choice.status
  of kcAmbiguous:
    newException(ValueError,
      "tool-resolution failed: ambiguous " & $kind &
      " provisioning for package \"" & useDef.packageSelector &
      "\"; eligible contributors: " &
      # Sorted: the declaration order is import order, which never decides
      # and so must not be observable in the refusal either.
      choice.contributors.sorted(cmp).mapIt(contributorLabel(it)).join(", ") &
      "; import order is never a selection rule -- select one through the " &
      "committed lock (repro.lock `provisioning`) or an explicit curator " &
      "policy")
  of kcContributorNotOffered, kcNoneForTarget:
    if pin.isSome and
        unpinned.status notin {kcNoRecords, kcNoneForTarget, kcInvalidRecord}:
      # Other contributors ARE eligible: a pin is never relaxed to one.
      let scope = if kind == rkTarball: targetScope(target) else: ""
      newException(ValueError,
        "tool-resolution failed: the provisioning selection for package \"" &
        useDef.packageSelector & "\" pins " &
        describePin(useDef.provisioningPin) & ", but no " & $kind &
        " realization from it is eligible" & scope &
        "; eligible contributors: " &
        (if unpinned.contributors.len == 0: "<none>"
         else: unpinned.contributors.sorted(cmp).mapIt(
           contributorLabel(it)).join(", ")) &
        ". The pin is not relaxed to another contributor: provision the " &
        "package in a family the pinned contribution declares, or refresh " &
        "the lock.")
    else:
      newException(ValueError,
        "tool-resolution failed: package \"" & useDef.packageSelector &
        "\" has no " & $kind & " realization for " & describeTarget(target) &
        " requested by uses \"" & useDef.rawConstraint & "\": " &
        choice.detail)
  else:
    newException(ValueError,
      "tool-resolution failed: package \"" & useDef.packageSelector &
      "\" has no " & $kind & " realization for " & describeTarget(target) &
      " requested by uses \"" & useDef.rawConstraint & "\": " & choice.detail)

proc usesGateTarget*(useDef: InterfaceToolUse;
                     target: RealizationTarget): Option[RealizationTarget] =
  ## The platform the declared-platforms gate tests for ``useDef``: a cross
  ## build's target-side dependency (``buildDeps:`` / ``runtimeDeps:`` under
  ## ``--target``) follows the target (Package-Model.md §"GAP: a package
  ## cannot declare the platforms it exists on"), whatever host target an
  ## arm is selected for; everything else is tested against ``target``.
  ## ``none`` -- the gate does not run -- for a cross triple whose platform
  ## is not recognised (``platformOfTriple``).
  ##
  ## The triple is ``effectiveInstallMirrorTarget``, not the raw
  ## ``--target``: ``toolBuildIdentity`` resolves a ``nativeBuildDeps:`` tool
  ## -- and its recipe's from-source dependency closure, whose entries are
  ## target-kind uses OF THAT RECIPE -- under ``withInstallMirrorTarget("")``
  ## because that tool is built for the build host. Gating those against
  ## ``--target`` would refuse a host tool's dependency for a platform it is
  ## never built for, which ``repro build``'s from-source pass (gating the
  ## native side against the host) has already accepted.
  let crossTriple = effectiveInstallMirrorTarget()
  if useDef.depKind in [DepKindTarget, DepKindRuntime] and
      crossTriple.len > 0:
    return platformOfTriple(crossTriple)
  some(target)

proc refuseUnavailableForUse*(useDef: InterfaceToolUse;
                              target: RealizationTarget) =
  ## Selection step 1 for a recipe's ``uses:``: ``refuseUnavailablePlatform``
  ## against ``usesGateTarget``.
  let gated = usesGateTarget(useDef, target)
  if gated.isSome:
    refuseUnavailablePlatform(useDef, gated.get)

proc isAvailableForUse*(useDef: InterfaceToolUse;
                        target: RealizationTarget): bool =
  ## The non-raising form, for callers that degrade per tool.
  let gated = usesGateTarget(useDef, target)
  gated.isNone or useDef.availabilityOf().isAvailableOn(
    gated.get.platform.family, gated.get.os)

proc selectNixProvisioning*(useDef: InterfaceToolUse;
                            target = hostRealizationTarget()):
    InterfaceNixProvisioning =
  ## The ``uses:`` nix selection — ``realization_selection.selectNixRecord``
  ## (Provisioning-Contributions.md §"Profile Package References"), so a
  ## recipe and a home profile select the same record — under the
  ## resolver's provisioning pin (``contributorPin``): a pinned contributor
  ## is never relaxed to another, and a committed-lock pin provisions
  ## exactly the realization it names or refuses. An entry whose selector is
  ## empty is still an ELIGIBLE entry with incomplete metadata;
  ## ``nixAcquisitionPlan`` owns the completeness diagnostic. The ``uses:``
  ## version range filters the entries that declare a ``version``, as it
  ## filters ``tarball`` entries; one that declares none is held to the
  ## range after realization instead.
  # Selection step 1: a package declared for other platforms is refused by
  # reason before any record of this kind is looked at.
  refuseUnavailableForUse(useDef, target)
  let pin = contributorPin(useDef)
  let locked = lockedCandidates(useDef, useDef.nixProvisioning)
  let versionRange = requestedUsesVersionRange(useDef)
  if locked.records.len == 0:
    refuseLockedRealizationMissing(useDef, "nix", "")
  let choice = selectNixRecord(locked.records, target, "", pin,
    versionRange = versionRange)
  if choice.status != kcSelected:
    raise selectionFailure(useDef, rkNix, choice,
      selectNixRecord(useDef.nixProvisioning, target, "", none(string),
        versionRange = versionRange),
      pin, target)
  useDef.nixProvisioning[locked.positions[choice.index]]

proc noProvisioningAtAllHint(useDef: InterfaceToolUse): string =
  ## Appended to a "does not declare provisioning" error when the tool use
  ## carries NO realization of any kind. The usual cause is a package whose
  ## definition was never imported when the recipe was compiled -- most often
  ## one that lives in the `reprobuild-packages` catalog, compiled with no
  ## catalog reachable -- so the error says how to provide one instead of
  ## leaving the reader to guess why a well-known package has no metadata.
  if useDef.nixProvisioning.len > 0 or useDef.tarballProvisioning.len > 0 or
      useDef.scoopProvisioning.len > 0:
    return ""
  "; `" & useDef.packageSelector & "` carries no realization of any kind," &
    " so nothing that declares one was imported when the recipe was" &
    " compiled. If the reprobuild-packages catalog defines it" &
    " (packages/interfaces/" & useDef.packageSelector & "/repro.nim), the" &
    " recipe was compiled without a reachable catalog.\n" &
    reprobuildPackagesRemedy()

proc nixAcquisitionPlan*(useDef: InterfaceToolUse;
                         target = hostRealizationTarget()):
    NixAcquisitionPlan =
  # Before "declares no records of this kind": a package unavailable on the
  # target is refused by that reason, whatever its records.
  refuseUnavailableForUse(useDef, target)
  if useDef.nixProvisioning.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: package \"" & useDef.packageSelector &
      "\" requested by uses \"" & useDef.rawConstraint &
      "\" does not declare provisioning: nixPackage metadata" &
      noProvisioningAtAllHint(useDef))
  let selected = selectNixProvisioning(useDef, target)
  if selected.selector.len == 0 or selected.executablePath.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: incomplete nixPackage metadata for package \"" &
      useDef.packageSelector & "\"")
  let packageId =
    if selected.packageId.len > 0:
      selected.packageId
    else:
      selected.selector
  let resolvedSelector = effectiveNixSelector(selected)
  let lockIdentity = nixRealizationLockIdentity(selected)
  NixAcquisitionPlan(
    packageSelector: useDef.packageSelector,
    packageId: packageId,
    nixSelector: resolvedSelector,
    declaredExecutablePath: selected.executablePath,
    nixExpressionFile: selected.expressionFile,
    nixpkgsRef: selected.nixpkgsRef,
    nixpkgsRev: selected.nixpkgsRev,
    nixpkgsNarHash: selected.nixpkgsNarHash,
    lockIdentity: contributorLockIdentity(selected.contributor,
      useDef.provisioningPin, lockIdentity))

proc safeStoreSegment*(value, fallback: string): string =
  for ch in value:
    if ch in {'a' .. 'z'} or ch in {'A' .. 'Z'} or ch in {'0' .. '9'} or
        ch in {'-', '_', '.'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = fallback

proc versionFromPackageSelector(packageSelector: string): string =
  ## Best-effort extraction of a version component out of a package
  ## selector like `foo@1.0.0` or `foo-1.0.0`. The tarball metadata
  ## does not always carry a separate version field, so the realized
  ## prefix's `<version>` segment falls back to a synthesized name.
  for sep in ['@', '#']:
    let idx = packageSelector.rfind(sep)
    if idx > 0 and idx + 1 < packageSelector.len:
      return packageSelector[idx + 1 .. ^1]
  ""

# ---------------------------------------------------------------------------
# M56 — Unified store registration.
#
# Every adapter (Nix / tarball / Scoop) calls `registerInUnifiedStore` after
# it has materialized its realized prefix at the canonical
# `<store-root>/prefixes/<package>/<version>-<hash>/` location. The helper
# opens the M56 SQLite-backed store index, computes the realization hash
# the store records, seals a typed `.repro-receipt` binary envelope at the
# prefix root, and inserts the row idempotently.
#
# The function deliberately accepts the on-disk prefix path the adapter
# has already prepared (it does NOT move bytes around). Adapters are
# expected to choose the prefix path with `unifiedPrefixPath` so a
# subsequent `repro store gc` finds the directory through the standard
# layout. That path is the store's own answer for the id
# (`resolvePrefixAbsolutePath`): the 40-hex name, or an older build's 16-hex
# name where its prefix of this id still lies, so an adapter reuses that
# prefix instead of materializing a second copy beside it.
# ---------------------------------------------------------------------------

proc unifiedStoreRoot*(explicit: string): string =
  ## Resolves the unified store root. Empty `explicit` falls through
  ## to the M56 `defaultUserStoreRoot()` (per-user OS XDG path).
  if explicit.len > 0: explicit
  else: defaultUserStoreRoot()

proc unifiedPrefixPath*(storeRoot, packageName, version, adapter,
                       lockIdentity, declaredExecutablePath: string;
                       provenanceUrl = ""; provenanceChecksum = "";
                       extra: openArray[string] = []):
    tuple[absolutePath: string; relativePath: string;
          prefixId: PrefixIdBytes] =
  ## Returns the canonical M56 prefix path the adapter must materialize
  ## into. The path is `<store-root>/prefixes/<safe-package>/<version>-
  ## <realization-hash-prefix>/`: the store's path for the id on THIS
  ## store (`resolvePrefixRelativePath`) -- the 40-hex name, or the 16-hex
  ## name an older build realized this very id under, which the store
  ## index records and units may bind. `relativePath` is store-rooted with
  ## forward slashes — the same form persisted in the `prefixes`
  ## index column.
  let prefixId = computeRealizationHash(packageName, version, adapter,
    lockIdentity, declaredExecutablePath, provenanceUrl,
    provenanceChecksum, extra)
  let rel = resolvePrefixRelativePath(storeRoot, packageName, version,
                                      prefixId)
  (absolutePath: storeRoot / rel.replace('/', DirSep),
   relativePath: rel,
   prefixId: prefixId)

proc registerInUnifiedStore*(storeRoot, packageName, version, adapter,
                            lockIdentity, declaredExecutablePath,
                            provenanceUrl, provenanceChecksum,
                            materializationMechanism: string;
                            extra: openArray[string];
                            absoluteRealizedPath: string;
                            exportedExecutables: openArray[string] = [];
                            writerMode = "direct";
                            declaredExecutableAlias = "";
                            declaredLauncher = "";
                            declaredPrunePaths: openArray[string] = []):
    tuple[prefixId: PrefixIdBytes; inserted: bool] =
  ## Records the materialized prefix in the unified store and seals the
  ## binary `.repro-receipt` envelope at its root.
  ##
  ## `absoluteRealizedPath` must be one of the id's two names under
  ## `storeRoot` (its 40-hex or legacy 16-hex path; `unifiedPrefixPath`
  ## gives the one to use), and the receipt and the row record THAT path.
  ## The row is inserted with `INSERT OR IGNORE`, so a row an older build
  ## left at the other name would silently disagree with the tree just
  ## materialized: it is moved to this path when no prefix of this id is at
  ## the path it records any more, and the registration is refused when
  ## one is (two directories of one id).
  let prefixId = computeRealizationHash(packageName, version, adapter,
    lockIdentity, declaredExecutablePath, provenanceUrl,
    provenanceChecksum, extra)
  let rel = relativePath(absoluteRealizedPath, storeRoot).replace('\\', '/')
  if not isPrefixPathOf(rel, packageName, version, prefixId):
    raise newException(StoreError, "registerInUnifiedStore: " &
      absoluteRealizedPath & " is not a store path of the prefix " &
      prefixIdHex(prefixId) & " under " & storeRoot & " (expected " &
      prefixRelativePath(packageName, version, prefixId) & ")")
  var store = openStore(storeRoot)
  defer: store.close()
  # A row at this id's OTHER name: only an older build's 16-hex path can be
  # there (``isPrefixPathOf``). Refused before anything is written while a
  # prefix of this id still lies at it (two directories of one id); moved
  # with the tree otherwise, below.
  let existing = store.lookupPrefix(prefixId)
  let repoint = existing.found and existing.row.realizedPath != rel
  if repoint and resolvePrefixRelativePath(storeRoot, packageName, version,
                                           prefixId) != rel:
    raise newException(StoreError, "registerInUnifiedStore: the store " &
      "index records the prefix " & prefixIdHex(prefixId) & " at " &
      existing.row.realizedPath & ", which still holds it; refusing to " &
      "register a second copy at " & rel)
  let receipt = RealizationReceipt(
    schemaVersion: 1'u16,
    adapter: adapter,
    packageName: packageName,
    version: version,
    realizationHash: prefixId,
    realizedPath: rel,
    declaredExecutablePath: declaredExecutablePath,
    exportedExecutables: @exportedExecutables,
    # The realize inputs that change the sealed bytes; see the field docs
    # on ``RealizationReceipt``. Defaulted empty so every adapter that
    # writes none of them keeps producing the receipt it produced before.
    declaredExecutableAlias: declaredExecutableAlias,
    declaredLauncher: declaredLauncher,
    declaredPrunePaths: @declaredPrunePaths,
    lockIdentity: lockIdentity,
    provenanceUrl: provenanceUrl,
    provenanceChecksum: provenanceChecksum,
    materializationMechanism: materializationMechanism,
    createdAtUnix: getTime().toUnix,
    writerProcessId: int64(getCurrentProcessId()),
    writerMode: writerMode)
  let receiptBytes = encodeReceipt(receipt)
  var receiptText = newString(receiptBytes.len)
  for i, b in receiptBytes:
    receiptText[i] = char(b)
  createDir(extendedPath(absoluteRealizedPath))
  writeFile(extendedPath(absoluteRealizedPath / ".repro-receipt"), receiptText)
  # The adapter renamed the prefix into place itself; make its data and
  # names durable before the row naming it commits (Local-Content-
  # Addressed-Store §"Write Protocol" steps 4a and 5a).
  syncPlacedPrefixDurably(absoluteRealizedPath)

  let row = PrefixRow(
    prefixId: prefixId,
    packageName: packageName,
    version: version,
    realizedPath: rel,
    adapter: adapter,
    receiptDigest: receiptDigest(receipt),
    createdAtUnix: receipt.createdAtUnix)
  let inserted = store.insertPrefixOrIgnore(row)
  # A tarball row already there describes an earlier receipt of this prefix
  # (an interrupted realization, a repaired prefix): the receipt just sealed
  # is the record, so the row follows it (and its content record is cleared,
  # since the tree was realized again).
  if not inserted and (repoint or adapter == "tarball"):
    store.repointPrefixRow(prefixId, rel, receiptDigest(receipt),
                           receipt.createdAtUnix)
  (prefixId: prefixId, inserted: inserted)

type
  RuntimePrefixMissing* = object of OSError
    ## The prefix a relocated prefix's programs were rewritten onto (its
    ## ``elfRuntimePackage``) is gone. The relocated prefix cannot start
    ## its programs, and must not be handed out.

  RuntimeReferenceOutcome* = enum
    rroRecorded    ## the store index now records the reference
    rroUnindexed   ## one of the two prefixes has no index row to record it on
    rroUnwritable  ## the store index cannot be written by this process

proc recordRuntimePrefixReference*(storeRoot, prefix,
                                   runtimePrefix: string):
    RuntimeReferenceOutcome =
  ## Record in the store index that ``prefix``, whose ELF files were
  ## relocated onto the loader and C library of ``runtimePrefix``, references
  ## it, so store GC and the budget collector keep ``runtimePrefix`` for as
  ## long as ``prefix`` is indexed (``recordPrefixReference``). Called on
  ## every resolution of such a prefix, a reused or substituted one
  ## included, so a prefix realized before references were recorded gains
  ## the record the next time it is resolved.
  ##
  ## Raises ``RuntimePrefixMissing`` when ``runtimePrefix`` is not on disk,
  ## or when the collector removes its row while the record is being made:
  ## the relocated programs name a loader that does not exist.
  ##
  ## Returns ``rroUnindexed`` when either prefix has no index row (a
  ## substituted prefix is laid down without one). Nothing can be recorded
  ## then; such a prefix is invisible to the collector, which only collects
  ## what the index names, and the caller reports it. Returns
  ## ``rroUnwritable`` when the index cannot be written (a read-only mount,
  ## another user's store): this process cannot collect from it either, and
  ## resolving a prefix from such a store must keep working.
  if not dirExists(extendedPath(runtimePrefix)):
    raise newException(RuntimePrefixMissing,
      "tool-resolution failed: " & prefix & " was relocated onto the " &
      "loader and C library of " & runtimePrefix & ", which is gone")
  var store = openStore(storeRoot)
  defer: store.close()
  let referrer = store.prefixOwningPath(prefix)
  let referenced = store.prefixOwningPath(runtimePrefix)
  if not referrer.found or not referenced.found:
    return rroUnindexed
  try:
    discard store.recordPrefixReference(referrer.row.prefixId,
      referenced.row.prefixId)
  except SqliteError:
    return rroUnwritable
  except EPrefixNotIndexed as err:
    raise newException(RuntimePrefixMissing,
      "tool-resolution failed: " & prefix & " or its runtime prefix " &
      runtimePrefix & " was collected while it was being resolved: " &
      err.msg)
  rroRecorded

proc writeProfile(outp: var seq[byte]; profile: PathOnlyToolProfile)
proc readProfile(bytes: openArray[byte]; pos: var int;
                 version: uint16): PathOnlyToolProfile

proc materializationKeyFileComponent(value: string): string =
  safeStoreSegment(value[0 .. min(value.high, 31)], "nix-materialization") &
    "-" & value

proc uncacheableNixExpressionKey*(): string =
  ## What a cache key binds for a Nix ``expressionFile``: a fresh random
  ## nonce on EVERY call, so a key that binds it never equals any other key
  ## -- including itself computed again -- and every lookup under it misses.
  ##
  ## Owner decision, 2026-10-14 (reprobuild landing of the ReproOS campaign;
  ## Edge-Derived-Identities.md §7 rider): the Nix expression-closure
  ## scanner, which PREDICTED what the evaluator reads, was dropped before
  ## its replacement (the ``nix-eval`` / ``nix-realise`` edges, campaign
  ## M19) existed. Binding the expression by anything less than what the
  ## evaluator read would reopen the false accept the scanner closed (an
  ## edited imported ``.nix`` file, a bumped pin it reads, served stale).
  ##
  ## With those edges, a use that needs a fresh evaluation (an
  ## ``expressionFile``, or a selector that is not content-locked:
  ## ``requiresFreshNixEvaluation``) gets this nonce as its Nix
  ## materialization key BEFORE anything is realised; its tool-identity key
  ## is then a deterministic pre-key that is never looked up by itself.
  ## Afterwards the record is keyed by what the realisation wrote
  ## (``nixRealisedMaterializationKey``; the tool-identity key v8 completes
  ## its pre-key with the receipts). Both fall back to this nonce when the
  ## receipts cannot bind the realisation, so nothing is served then
  ## either. ``t_nix_expression_closure_keys`` pins that no predicted key
  ## serves such a use.
  var bytes: array[16, byte]
  if not urandom(bytes):
    raise newException(OSError,
      "cannot draw the nonce that keeps a Nix expressionFile uncacheable")
  result = "uncacheable:nix-expression-file:"
  for b in bytes:
    result.add(toHex(int(b), 2).toLowerAscii)

type
  NixMaterializationKey* = tuple[cacheable: bool; key: string]
    ## ``cacheable`` is false when the plan carries a Nix ``expressionFile``
    ## (see ``uncacheableNixExpressionKey``): the key is then a fresh nonce
    ## and the materialization cache is neither read nor written.

proc nixMaterializationCacheKey*(useDef: InterfaceToolUse;
                                 plan: NixAcquisitionPlan;
                                 workspaceRoot: string):
    NixMaterializationKey =
  ## A selector that is not content-locked is like an expressionFile: what it
  ## evaluates (its registry, its flake and that flake's inputs) is absent
  ## from this predicted key, so it uses a fresh nonce, and the record is
  ## keyed by what it realised (``requiresFreshNixEvaluation``, campaign M19
  ## deliverable 5a). Only a pinned nixpkgs selector keeps its predicted key
  ## and reuse (``isContentLockedNixSelector``). ``workspaceRoot`` is the
  ## directory the selector is resolved against (the helper request's
  ## ``workspaceRoot``).
  ## v3 (2026-10-14). A plan with an ``expressionFile`` is uncacheable
  ## (``uncacheableNixExpressionKey``). A selector-only plan binds exactly
  ## the fields v1 bound before the expression-closure scanner existed --
  ## with the expression file and its digest both empty, as v1 wrote them
  ## for such a plan -- under a NEW tag, so no entry written under the
  ## scanner's v2 (or under v1) is ever looked up again. Exported so the
  ## key test drives the real key.
  ##
  ## v4 (campaign M19, Edge-Derived-Identities.md §5.2 and §7.1). A plan
  ## that needs a fresh evaluation still gets a nonce HERE, before anything
  ## is realised: ``resolveNixTool`` then realises it and keys the record
  ## by what it realised (``nixRealisedMaterializationKey``). A
  ## selector-only plan binds the v3 fields under the v4 tag, so no record
  ## written by an engine that did not check receipts is read.
  ##
  ## What a selector-only key does NOT bind (Edge-Derived-Identities.md
  ## §2.5; campaign M7 open items (iv) and (vii), closed only by M19's
  ## ``nix-realise`` output identity): the content of a flake outside
  ## nixpkgs or of its lock, the flake registry an unpinned ``nixpkgs#``
  ## selector resolves through, ``system`` beyond the host OS / CPU,
  ## ``nix.conf``, the Nix version, and the derivation or output hash. It is
  ## complete only as far as the selector itself is content-locked: a
  ## ``nixpkgs#`` selector with a pinned ``nixpkgsRev`` and
  ## ``nixpkgsNarHash`` (``effectiveNixSelector``).
  if requiresFreshNixEvaluation(plan.nixSelector, plan.nixExpressionFile,
      workspaceRoot):
    return (cacheable: false, key: uncacheableNixExpressionKey())
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.nix.materialization.v4")
  payload.writeString(hostOS)
  payload.writeString(hostCPU)
  payload.writeString(useDef.packageSelector)
  payload.writeString(useDef.executableName)
  payload.writeString(plan.packageSelector)
  payload.writeString(plan.packageId)
  payload.writeString(plan.nixSelector)
  payload.writeString(plan.declaredExecutablePath)
  payload.writeString("")  # the expression file: none (v1's field)
  payload.writeString("")  # its digest: none (v1's field)
  payload.writeString(plan.nixpkgsRef)
  payload.writeString(plan.nixpkgsRev)
  payload.writeString(plan.nixpkgsNarHash)
  payload.writeString(plan.lockIdentity)
  let probes = configuredProbes(useDef.packageSelector, useDef.executableName)
  payload.writeU32Le(uint32(probes.len))
  for probe in probes:
    payload.writeByte(byte(ord(probe.kind)))
    payload.writeString(probe.name)
    payload.writeStringSeq(probe.args)
  (cacheable: true,
   key: blake3.toHex(blake3.digest(toByteString(payload))))

proc canonicalNixReceipt(receiptText: string):
    tuple[bound: bool; text: string] =
  ## The receipt as its format writes it (``repro_core/nix_receipt``), so
  ## spelling (blank lines, spacing) does not move a key, and whether it
  ## binds every output it names by its NAR hash.
  let entries = parseNixReceipt(receiptText)
  (bound: nixReceiptBindsEveryOutput(entries),
   text: formatNixReceipt(entries))

proc nixRealisedMaterializationKey*(useDef: InterfaceToolUse;
                                    plan: NixAcquisitionPlan;
                                    receiptText: string):
    NixMaterializationKey =
  ## The materialization key of a plan that needs a fresh evaluation (an
  ## ``expressionFile``, or a local flake selector), once it has been
  ## realised: v4, keyed by the realised output, never by the expression or
  ## a prediction of what it reads (Edge-Derived-Identities.md §5.2: "the
  ## provisioning identity a consumer binds is the ``nix-realise`` output:
  ## store path plus NAR hash").
  ##
  ## ``receiptText`` is the receipt the provisioning edge just wrote. The
  ## evaluation that produced it ran in this build, so it reflects every
  ## file the expression read now; the realisation it names is addressed by
  ## the derivation. Two realisations with the same receipt are the same
  ## bytes at the same paths, and the profile built from one serves the
  ## other: the probes are not run again.
  ##
  ## A receipt that names an output without its NAR hash binds the path
  ## only, which is input-addressed (§10 decision 13 C6): the key is then a
  ## nonce, and nothing is kept under it.
  let receipt = canonicalNixReceipt(receiptText)
  if not receipt.bound:
    return (cacheable: false, key: uncacheableNixExpressionKey())
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.nix.materialization.v4.realised")
  payload.writeString(hostOS)
  payload.writeString(hostCPU)
  payload.writeString(useDef.packageSelector)
  payload.writeString(useDef.executableName)
  payload.writeString(plan.packageSelector)
  payload.writeString(plan.packageId)
  payload.writeString(plan.nixSelector)
  payload.writeString(plan.declaredExecutablePath)
  # The expression by path: which file was evaluated is a fact of the
  # request. What it read is in the receipt, through the derivation.
  payload.writeString(plan.nixExpressionFile)
  payload.writeString(plan.nixpkgsRef)
  payload.writeString(plan.nixpkgsRev)
  payload.writeString(plan.nixpkgsNarHash)
  payload.writeString(plan.lockIdentity)
  let probes = configuredProbes(useDef.packageSelector, useDef.executableName)
  payload.writeU32Le(uint32(probes.len))
  for probe in probes:
    payload.writeByte(byte(ord(probe.kind)))
    payload.writeString(probe.name)
    payload.writeStringSeq(probe.args)
  payload.writeString(receipt.text)
  (cacheable: true,
   key: blake3.toHex(blake3.digest(toByteString(payload))))

proc nixMaterializationCachePath(storeRoot, key: string): string =
  storeRoot / "nix-materialization-cache" /
    (materializationKeyFileComponent(key) & ".rbnm")

proc nixMaterializationProfileMatches(profile: PathOnlyToolProfile;
                                      useDef: InterfaceToolUse;
                                      plan: NixAcquisitionPlan): bool =
  if profile.installMethod != "nix":
    return false
  if profile.packageSelector != useDef.packageSelector:
    return false
  if profile.packageId != plan.packageId:
    return false
  if profile.nixSelector != plan.nixSelector:
    return false
  if profile.declaredExecutablePath != plan.declaredExecutablePath:
    return false
  if profile.nixExpressionFile != plan.nixExpressionFile:
    return false
  if profile.lockIdentity != plan.lockIdentity:
    return false
  if profile.executableName != useDef.executableName:
    return false
  if profile.selectedStorePath.len == 0 or
      not dirExists(extendedPath(profile.selectedStorePath)):
    return false
  if profile.realizationBoundary.len == 0 or
      not dirExists(extendedPath(profile.realizationBoundary)):
    return false
  # The declared file is judged by the rule the resolution that wrote the
  # record used: a header or a library needs no execute permission.
  if profile.resolvedExecutablePath.len == 0 or
      profile.resolvedExecutablePath != executableInStorePath(
        profile.selectedStorePath, profile.declaredExecutablePath):
    return false
  if profile.realizedStorePaths.len == 0:
    return false
  for storePath in profile.realizedStorePaths:
    if storePath.len == 0 or not dirExists(extendedPath(storePath)):
      return false
  # The list ``resolveNixTool`` writes, for a library too, which has no
  # ``bin``: its contents are compared, not looked up on disk.
  if profile.pathSearchList != @[profile.selectedStorePath / "bin"]:
    return false
  if profile.profileFingerprint != profileFingerprintFor(profile):
    return false
  true

proc encodeNixMaterializationProfile(profile: PathOnlyToolProfile): seq[byte] =
  var payload: seq[byte] = @[]
  payload.writeProfile(profile)
  result.add(NixMaterializationMagic)
  result.writeU16Le(NixMaterializationVersion)
  result.writeU16Le(ArtifactVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodeNixMaterializationProfile(bytes: openArray[byte]):
    PathOnlyToolProfile =
  if bytes.len < 12:
    raiseEnvelopeError(eeMalformed, "truncated nix materialization receipt")
  for i in 0 ..< NixMaterializationMagic.len:
    if bytes[i] != NixMaterializationMagic[i]:
      raiseEnvelopeError(eeUnknownMagic,
        "unknown nix materialization receipt magic")
  var pos = 4
  let receiptVersion = readU16Le(bytes, pos)
  if receiptVersion != NixMaterializationVersion:
    raiseEnvelopeError(eeUnsupportedVersion,
      "unsupported nix materialization receipt version")
  let profileVersion = readU16Le(bytes, pos)
  if profileVersion < 1'u16 or profileVersion > ArtifactVersion:
    raiseEnvelopeError(eeUnsupportedVersion,
      "unsupported nix materialization profile version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raiseEnvelopeError(eeMalformed,
      "nix materialization receipt payload length mismatch")
  result = readProfile(bytes, pos, profileVersion)
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed,
      "trailing nix materialization receipt bytes")

proc expandNixPropagatedStorePaths*(paths: var seq[string])
proc nixStorePathsCarryWrapperLibc*(storePaths: openArray[string];
                                    selectedStorePath: string): bool

proc readCachedNixMaterialization(storeRoot: string; useDef: InterfaceToolUse;
                                  plan: NixAcquisitionPlan;
                                  key: NixMaterializationKey):
    tuple[hit: bool; profile: PathOnlyToolProfile] =
  ## ``key`` is computed ONCE, before resolution, and the same value is
  ## passed to ``writeCachedNixMaterialization``: an input edited while the
  ## realization runs is then cached under the OLDER key, which the next
  ## build (computing the newer one) misses -- never the reverse.
  if storeRoot.len == 0 or not key.cacheable:
    return
  let path = nixMaterializationCachePath(storeRoot, key.key)
  if not fileExists(extendedPath(path)):
    return
  try:
    var profile = decodeNixMaterializationProfile(
      fromByteString(readFile(extendedPath(path))))
    if not profile.nixMaterializationProfileMatches(useDef, plan):
      return
    # An entry written while a wrapper's libc was still followed as if it
    # were propagated would put that libc back on the shared link channels.
    # Resolve it afresh instead; the next write replaces the entry.
    if nixStorePathsCarryWrapperLibc(profile.realizedStorePaths,
        profile.selectedStorePath):
      return
    # A record names the prefix its resolution registered in the tool store.
    # In a store copied from elsewhere that prefix is still the other store's.
    let ownPrefixes = storeRoot / "prefixes" & DirSep
    if not profile.realizedStorePaths.anyIt(it.startsWith(ownPrefixes)):
      return
    # Sealed again over the executable's bytes as they are now, and otherwise
    # served as it was written. Its search lists are complete, and a second
    # ``expandNixProfilePropagatedPaths`` would add the tool store's prefix to
    # them: another fingerprint than the first resolution's, and with it
    # another key for every action of the unchanged tool. So nothing here
    # repairs an old record: a change to the lists ``resolveNixTool`` builds
    # must also raise ``NixMaterializationVersion``, or records written before
    # it are served with the old lists.
    refreshProfileIdentity(profile)
    return (hit: true, profile: profile)
  except CatchableError:
    return

proc writeCachedNixMaterialization(storeRoot: string; useDef: InterfaceToolUse;
                                   plan: NixAcquisitionPlan;
                                   profile: PathOnlyToolProfile;
                                   key: NixMaterializationKey) =
  if storeRoot.len == 0 or not key.cacheable:
    return
  # A probe that timed out or did not start says something about the host at
  # that moment, not about the tool. Recorded, it would be served for good.
  if profile.probes.anyIt(it.timedOut or it.exitCode == -1):
    return
  let path = nixMaterializationCachePath(storeRoot, key.key)
  # Sealed here: ``resolveNixTool`` seals its result only after this call, and
  # ``nixMaterializationProfileMatches`` refuses a record with no fingerprint.
  var sealed = profile
  refreshProfileIdentity(sealed)
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path),
    toByteString(encodeNixMaterializationProfile(sealed)))

proc nixRealizationRootDir*(storeRoot: string; useDef: InterfaceToolUse;
                            plan: NixAcquisitionPlan): string =
  ## Where the GC roots of a Nix tool's CURRENT realization live:
  ## ``<storeRoot>/nix-gc-roots/<package>.<executable>-<slot digest>``.
  ##
  ## The directory is keyed by the tool REQUEST — host, package name and
  ## executable — and deliberately NOT by what realizes it (selector, lock
  ## identity, nixpkgs pin, version), which is what the materialization
  ## cache key adds. ``rootStorePaths`` keeps a directory's roots EXACTLY the
  ## set it was last given, so when a nixpkgs bump (or a version bump)
  ## re-realizes the tool, the new paths are rooted and the superseded
  ## realization's roots are dropped from the same directory, new first. A
  ## directory per materialization key would instead keep every realization
  ## the project ever used alive for good: nothing retires a key, and the
  ## store would grow with every bump on exactly the hosts that collect
  ## because they are short of disk.
  ##
  ## The cost of that choice: two uses of the same package and executable
  ## realized from different pins in one project share a directory, and
  ## each resolution re-roots its own realization at the other's expense.
  ## Neither is served stale for it: a recorded path that is collected is
  ## re-realized on its next use (``nixMaterializationProfileMatches``).
  var payload: seq[byte] = @[]
  payload.writeString("reprobuild.nix.gc-root-slot.v1")
  payload.writeString(hostOS)
  payload.writeString(hostCPU)
  let selector = useDef.packageSelector
  let at = selector.rfind('@')
  let packageName = if at > 0: selector[0 ..< at] else: selector
  payload.writeString(packageName)
  payload.writeString(useDef.executableName)
  let slot = blake3.toHex(blake3.digest(toByteString(payload)))
  storeRoot / "nix-gc-roots" /
    (safeStoreSegment(packageName & "." & useDef.executableName,
      "nix-tool") & "-" & slot[0 ..< 16])

proc rootNixRealization(storeRoot: string; useDef: InterfaceToolUse;
                        plan: NixAcquisitionPlan;
                        storePaths: openArray[string]) =
  ## Give the store paths of one realization a GC root of their own, under
  ## ``nixRealizationRootDir`` (``repro_core/nix_store_roots``).
  ##
  ## With no ``storeRoot`` there is nothing to protect: no record, no
  ## ``nix-store-path.txt`` and no materialization cache entry is written,
  ## so the realization lives only as long as the returned profile, inside
  ## this process, and any build output it produces is rooted by the build
  ## engine's own ledger.
  ##
  ## A failure is a WARNING, not a provisioning failure. The realization is
  ## valid right now, and its later loss is caught rather than served:
  ## ``nixMaterializationProfileMatches`` and the tool-identity readers check
  ## that a recorded path exists before reusing it, and the next resolution
  ## retries the root.
  if storeRoot.len == 0:
    return
  let storeDir = nixStoreDir()
  var paths: seq[string] = @[]
  for path in storePaths:
    if path.startsWith(storeDir & "/"):
      # Only a top-level store object can be a GC root; a path inside one
      # (`…/lib`) is rooted through the object that contains it.
      let slash = path.find('/', storeDir.len + 1)
      paths.add(if slash < 0: path else: path[0 ..< slash])
  if paths.len == 0:
    return
  try:
    discard rootStorePaths(nixRealizationRootDir(storeRoot, useDef, plan),
      paths, label = "nix://" & plan.nixSelector, storeDir = storeDir)
  except CatchableError as err:
    stderr.writeLine("repro tools: warning: the Nix store paths of " &
      plan.nixSelector & " are not protected from garbage collection: " &
      err.msg)

proc addUniquePath*(dst: var seq[string]; value: string)
  ## Forward declaration — defined alongside the from-source populator
  ## further down. Resolved here so ``resolveNixTool`` can reuse the
  ## same dedup/exists-probe helper for nix-store aux-path population.

proc expandNixPropagatedStorePaths*(paths: var seq[string]) =
  ## Include split-output runtime and development dependencies declared
  ## by Nix outputs. Their lib/include/pkg-config directories must feed
  ## the same action environment as the selected output.
  ##
  ## A compiler wrapper's ``nix-support/orig-libc`` is deliberately NOT
  ## followed. It is not a propagated input: it names the libc that this
  ## wrapper itself passes to its compiler and linker (``-B`` through
  ## ``libc-crt1-cflags``, ``-L`` through its binutils wrapper's
  ## ``libc-ldflags``). Every directory of a realized store path reaches
  ## channels that EVERY compiler of the action reads (``LIBRARY_PATH``,
  ## ``CPATH``), so following it handed that libc to a different compiler
  ## on the action's ``PATH`` as well: a host ``gcc`` then linked against
  ## the Nix glibc while keeping its own dynamic loader, and the result
  ## failed at run time with ``GLIBC_2.xx not found``. Install
  ## normalization, the one consumer that needs the wrapper's libc, reads
  ## it through ``nixCompilerWrapperLibcDirs`` instead.
  var index = 0
  while index < paths.len:
    let supportDir = paths[index] / "nix-support"
    for manifestName in ["propagated-build-inputs",
                         "propagated-native-build-inputs"]:
      let manifest = supportDir / manifestName
      if not fileExists(extendedPath(manifest)):
        continue
      for candidate in readFile(extendedPath(manifest)).splitWhitespace:
        if not dirExists(extendedPath(candidate)) or candidate in paths:
          continue
        paths.add(candidate)
    inc index

proc nixStorePathsCarryWrapperLibc*(storePaths: openArray[string];
                                    selectedStorePath: string): bool =
  ## True when ``storePaths`` holds a libc that only a wrapper's
  ## ``orig-libc`` can have brought in: a recorded libc that is neither the
  ## selected output nor reachable through the propagated inputs of the
  ## other paths. Builds before the libc stopped being followed by
  ## ``expandNixPropagatedStorePaths`` cached such realizations; a cache
  ## reader treats one as a miss and resolves afresh, so the libc does not
  ## return to the shared link channels from a warm cache.
  let libcs = nixCompilerWrapperLibcs(storePaths)
  if libcs.len == 0:
    return false
  var present: seq[string] = @[]
  for libc in libcs:
    if libc in storePaths and libc != selectedStorePath:
      present.add(libc)
  if present.len == 0:
    return false
  var reachable: seq[string] = @[]
  for path in storePaths:
    if path notin present:
      reachable.add(path)
  expandNixPropagatedStorePaths(reachable)
  for libc in present:
    if libc notin reachable:
      return true
  false

const NixDarwinSdkSetupScript* = "darwin-sdk-setup.bash"
  ## The ``nix-support`` script in which a nixpkgs cc-wrapper for Darwin
  ## names the Apple SDK it compiles and links against when the caller sets
  ## no ``DEVELOPER_DIR``. Only Darwin wrappers carry it.

proc nixDarwinWrapperDefaultSdk*(storePath: string): string =
  ## The Apple SDK a nixpkgs Darwin cc-wrapper falls back to, or "" when
  ## ``storePath`` is not such a wrapper or names no SDK that exists.
  ##
  ## The wrapper's setup script ends in
  ##
  ##   export DEVELOPER_DIR=${DEVELOPER_DIR_<role suffix>:-/nix/store/…-apple-sdk-<ver>}
  ##
  ## nixpkgs comments it "Allow wrapped compilers to do something useful when
  ## no `DEVELOPER_DIR` is set, which can happen when the compiler is run
  ## outside of a stdenv". A Reprobuild action is that case: the engine
  ## composes its environment instead of inheriting one, so the wrapper uses
  ## this default. Only the default after ``:-`` is read. The variable part
  ## is the caller's override, and the action does not see the caller's
  ## environment either.
  let script = storePath / "nix-support" / NixDarwinSdkSetupScript
  if not fileExists(extendedPath(script)):
    return ""
  let text =
    try: readFile(extendedPath(script))
    except IOError, OSError: return ""
  for rawLine in text.splitLines:
    var line = rawLine.strip
    if line.startsWith("export "):
      line = line["export ".len .. ^1].strip
    if not line.startsWith("DEVELOPER_DIR=${"):
      continue
    let defaultStart = line.find(":-")
    let defaultEnd = line.rfind('}')
    if defaultStart < 0 or defaultEnd <= defaultStart + 2:
      continue
    let candidate = line[defaultStart + 2 ..< defaultEnd].strip
    if candidate.isAbsolute and dirExists(extendedPath(candidate)):
      return candidate
  ""

proc nixDarwinWrapperSdkLibraries*(paths: openArray[string]): seq[string] =
  ## The host libraries that the Apple SDK of each Darwin cc-wrapper in
  ## ``paths`` propagates: the closure of the SDK's
  ## ``nix-support/propagated-build-inputs``, in discovery order, without the
  ## SDK itself.
  ##
  ## WHY. nixpkgs removes ``libiconv`` (and libresolv, libsbuf, libutil) from
  ## its Apple SDK and propagates them as packages of their own. Its Darwin
  ## stdenv puts the SDK into every build's inputs (``stdenv.extraBuildInputs``
  ## is ``[ apple-sdk ]``), so a nixpkgs build gets ``-L`` for them from the
  ## setup hooks. A Reprobuild action runs no setup hooks. Without this
  ## closure, the SDK a Nix clang links against lacks libraries that Apple's
  ## SDK has. Rust's standard library links ``-liconv`` on every Apple target,
  ## so every cargo build script failed with
  ## ``ld: library not found for -liconv``.
  ##
  ## WHY ONLY ``propagated-build-inputs``. Those are the SDK's host libraries.
  ## Its ``propagated-native-build-inputs`` hold build-machine tools for
  ## stdenv (``xcrun`` from xcbuild), which are not part of what the compiler
  ## links. The caller hands these paths to the compile and link channels only
  ## (``addNixDarwinSdkLibraryChannels``). They never join the realized store
  ## paths, whose ``bin/`` directories reach the action's ``PATH``. Measured
  ## 2026-11-11 on aarch64-darwin: with the SDK's closure among the realized
  ## paths, xcbuild's ``xcrun`` reached ``PATH`` and failed to load
  ## (``dyld: Symbol not found: …libutil6FSUtil13NormalizePath…``), because
  ## the SDK's ``libutil`` shadowed xcbuild's own.
  var queue: seq[string]
  for path in paths:
    let sdk = nixDarwinWrapperDefaultSdk(path)
    if sdk.len > 0 and sdk notin queue:
      queue.add(sdk)
  let sdkCount = queue.len
  var index = 0
  while index < queue.len:
    let manifest = queue[index] / "nix-support" / "propagated-build-inputs"
    if fileExists(extendedPath(manifest)):
      for candidate in readFile(extendedPath(manifest)).splitWhitespace:
        if dirExists(extendedPath(candidate)) and candidate notin queue:
          queue.add(candidate)
    inc index
  result = queue[sdkCount .. ^1]

proc addNixDarwinSdkLibraryChannels*(profile: var PathOnlyToolProfile;
                                     wrappers: openArray[string]) =
  ## Hand the host libraries of the Apple SDK of each Darwin cc-wrapper in
  ## ``wrappers`` (``nixDarwinWrapperSdkLibraries``) to the compiler's
  ## consumers on the header and library search paths: the two channels
  ## through which Apple's own SDK provides them. Nothing else of the profile
  ## changes: no store path, prefix or ``bin/`` directory is added. No-op when
  ## none of ``wrappers`` is a Darwin cc-wrapper, and so on every Linux host.
  for library in nixDarwinWrapperSdkLibraries(wrappers):
    addUniquePath(profile.cpathList, library / "include")
    addUniquePath(profile.libraryPathList, library / "lib")

proc addNixDarwinSdkLibraryChannels*(profile: var PathOnlyToolProfile) =
  ## The Nix-realized form: the wrappers are the profile's realized store
  ## paths.
  let wrappers = profile.realizedStorePaths
  addNixDarwinSdkLibraryChannels(profile, wrappers)

proc pathToolInstallationPrefixes*(resolvedExecutablePath: string):
    seq[string] =
  ## The installation prefixes a ``$PATH``-resolved executable belongs to,
  ## where a compiler wrapper keeps its ``nix-support`` metadata: the parent
  ## of the ``bin/`` directory that holds it, first as found on ``$PATH`` and
  ## then with symbolic links resolved. A Nix dev shell puts the wrapper's own
  ## ``<store path>/bin`` on ``$PATH``; a profile or ``buildEnv`` puts a
  ## directory of links into it there instead. Empty for an executable that
  ## is not directly inside a ``bin/`` directory.
  proc prefixOf(path: string): string =
    let binDir = parentDir(path)
    if binDir.len == 0 or extractFilename(binDir) != "bin":
      return ""
    parentDir(binDir)
  if resolvedExecutablePath.len == 0:
    return
  let found = prefixOf(resolvedExecutablePath)
  if found.len > 0:
    result.add(found)
  when defined(posix):
    let real =
      try: expandFilename(resolvedExecutablePath)
      except OSError: ""
    if real.len > 0:
      let resolved = prefixOf(real)
      if resolved.len > 0 and resolved notin result:
        result.add(resolved)

proc addPathToolNixDarwinSdkLibraryChannels*(
    profile: var PathOnlyToolProfile) =
  ## Path mode's counterpart of the Nix rule in
  ## ``addNixDarwinSdkLibraryChannels``: when the executable path mode found
  ## on ``$PATH`` is a nixpkgs Darwin cc-wrapper (a Nix dev shell's compiler),
  ## its SDK's host libraries reach the header and library search paths, as
  ## they do for the same wrapper realized by Nix.
  ##
  ## The tool itself still comes from ``$PATH`` and from nothing else. What
  ## this follows is metadata of the executable already resolved, read for
  ## the same reason as in Nix mode: the wrapper's own setup hooks would add
  ## these libraries in a Nix shell, and an action runs no setup hooks. A dev
  ## shell's environment does not reach the action either, so without this a
  ## Rust build script, which links ``-liconv`` on every Apple target, fails
  ## with ``ld: library 'iconv' not found``. The directories enter the
  ## profile fingerprint like every other channel (``profileFingerprintFor``).
  ## An Xcode ``/usr/bin/cc``, a host compiler and every Linux compiler carry
  ## no ``darwin-sdk-setup.bash``, so their profiles are unchanged.
  let prefixes = pathToolInstallationPrefixes(profile.resolvedExecutablePath)
  addNixDarwinSdkLibraryChannels(profile, prefixes)

proc pathProfileLacksNixDarwinSdkChannels*(
    profile: PathOnlyToolProfile): bool =
  ## Whether a path-mode profile, typically read back from a tool-identity
  ## cache written before path mode followed the rule, is missing a header or
  ## library directory ``addPathToolNixDarwinSdkLibraryChannels`` would add
  ## now. Such a profile is resolved afresh rather than served.
  if profile.installMethod != "path":
    return false
  var expected = profile
  addPathToolNixDarwinSdkLibraryChannels(expected)
  expected.cpathList != profile.cpathList or
    expected.libraryPathList != profile.libraryPathList

proc expandNixProfilePropagatedPaths*(profile: var PathOnlyToolProfile) =
  ## Complete a Nix profile whose lists lack its propagated outputs. Split
  ## development outputs commonly propagate the runtime output that
  ## owns their shared libraries; omitting it leaves LD_LIBRARY_PATH
  ## and embedded RPATHs pointed at an empty ``-dev/lib`` directory.
  ## A Darwin compiler wrapper also gets its SDK's host libraries
  ## (``addNixDarwinSdkLibraryChannels``).
  expandNixPropagatedStorePaths(profile.realizedStorePaths)
  for storePath in profile.realizedStorePaths:
    addUniquePath(profile.cmakePrefixList, storePath)
    addUniquePath(profile.pkgConfigSearchList,
      storePath / "lib" / "pkgconfig")
    addUniquePath(profile.pkgConfigSearchList,
      storePath / "lib64" / "pkgconfig")
    addUniquePath(profile.pkgConfigSearchList,
      storePath / "share" / "pkgconfig")
    addUniquePath(profile.cpathList, storePath / "include")
    addUniquePath(profile.libraryPathList, storePath / "lib")
    addUniquePath(profile.libraryPathList, storePath / "lib64")
  addNixDarwinSdkLibraryChannels(profile)
  refreshProfileIdentity(profile)

proc readNixReceipt*(receipt: string): seq[NixReceiptEntry] =
  ## The outputs a ``"nix"`` provisioning edge's receipt names, each with
  ## the NAR hash it states, the executable-bearing output first (the
  ## engine's ``"nix"`` executor writes it; ``repro_core/nix_receipt`` is the
  ## format). Empty when the receipt is missing or unreadable.
  try:
    result = parseNixReceipt(readFile(extendedPath(receipt)))
  except IOError, OSError:
    result = @[]

proc readNixReceiptPaths*(receipt: string): seq[string] =
  ## The store paths a ``"nix"`` provisioning edge's receipt names, in its
  ## order. Empty when the receipt is missing or unreadable.
  for entry in readNixReceipt(receipt):
    result.add(entry.storePath)

proc nixReceiptPortability*(receipt: string): CachePortability =
  ## The cache portability of a Nix tool profile backed by ``receipt``:
  ## ``cpPortable`` only when the receipt names its outputs and binds every
  ## one by its NAR hash, ``cpLocalOnly`` otherwise (a store path is
  ## input-addressed; Edge-Derived-Identities.md §10 decision 13 C6). A
  ## missing receipt binds nothing.
  if nixReceiptBindsEveryOutput(readNixReceipt(receipt)): cpPortable
  else: cpLocalOnly

proc nixToolProvisionReceipt(useDef: InterfaceToolUse;
                             storeRoot: string): string
  ## Forward declaration -- defined with the Nix tool provisioning edge,
  ## after the provisioning-subgraph helpers it is built from.

proc realizeNixToolPaths(useDef: InterfaceToolUse;
                         storeRoot, workspaceRoot: string;
                         allOutputs: bool):
    tuple[paths: seq[string]; receipt: string; receiptText: string]
  ## Forward declaration -- see the definition, after ``resolveTarballTool``.

proc versionFromProbeOutput*(output: string): string =
  ## The version a tool's ``--version`` output reports: the first
  ## ``<digits>.<digits>[.<digits>]`` token (``rustc 1.91.1 (…)`` -> ``1.91.1``,
  ## ``This is perl 5, version 40 … (v5.40.0)`` -> ``5.40.0``, ``v20.11.1``
  ## -> ``20.11.1``), padded to three components so ``parseSemver`` reads
  ## it. "" when the output carries no such token.
  var i = 0
  while i < output.len:
    if output[i] in Digits and (i == 0 or output[i - 1] notin Digits):
      var j = i
      var parts = 0
      var token = ""
      while j < output.len:
        if output[j] in Digits:
          token.add(output[j])
        elif output[j] == '.' and j + 1 < output.len and
            output[j + 1] in Digits and parts < 2:
          token.add('.')
          inc parts
        else:
          break
        inc j
      if parts >= 1:
        if parts == 1: token.add(".0")
        return token
      i = j
    inc i
  ""

proc realizedVersionOf*(profile: PathOnlyToolProfile): string =
  ## The version the realized executable itself reported to its version
  ## probe, or "" when no probe of that kind answered.
  for probe in profile.probes:
    if probe.spec.kind == tpkVersion and probe.exitCode == 0:
      let v = versionFromProbeOutput(probe.output)
      if v.len > 0: return v
  ""

const NixOutputNames = ["out", "bin", "dev", "lib", "man", "doc", "info",
  "devdoc", "static", "debug", "data", "py", "python", "tools", "modules",
  "bindings", "examples", "headers", "include", "share", "terminfo"]
  ## Output names nixpkgs appends as ``-<output>`` to a non-``out`` output's
  ## store entry. None starts with a digit.

const NixVersionWords = ["unstable", "pre", "rc", "alpha", "beta", "git",
  "snapshot"]
  ## Words nixpkgs writes INSIDE a dashed version (``0-unstable-2024-01-15``,
  ## ``2.0-rc-1``); any other word after the version (``perl-5.38.2-env``) is
  ## a name suffix, not part of the version.

proc isVersionSegment(segment: string): bool =
  ## A dash-separated segment that reads as (the start of) a version: all
  ## digits, or digits holding a dot (``1.0.4``, ``9.6p1``). ``100dpi``
  ## does not.
  segment.len > 0 and segment[0] in Digits and
    (segment.allCharsInSet(Digits) or
     ('.' in segment and segment.allCharsInSet(Digits + Letters + {'.'})))

proc nixStorePathNameVersion*(path: string): tuple[pname, version: string] =
  ## The ``(pname, version)`` a nixpkgs store path's name carries, or
  ## ``("", "")`` for a path that is not a store entry.
  ##
  ## nixpkgs names a derivation ``<pname>-<version>`` and an output other
  ## than ``out`` adds ``-<output>``; an unstable version is itself dashed
  ## (``0-unstable-2024-01-15``)
  ## (https://nixos.org/manual/nixpkgs/stable/#sec-package-naming). A pname
  ## may hold a dash-digit (``font-adobe-100dpi``) and several dashes
  ## (``zlib-ng-compat``), and a wrapper can append a word after the version
  ## (``perl-5.38.2-env``). So, after dropping a trailing ``-<output>``: the
  ## version opens at the first ``-`` whose segment reads as a version (all
  ## digits, or digits holding a dot), and runs on through following
  ## segments that are numeric or one of ``NixVersionWords``; it stops before
  ## any other word. When no segment reads as a version the last dash-digit
  ## opens it, and the rest of the name is the version.
  const StorePrefix = "/nix/store/"
  let at = path.find(StorePrefix)
  if at < 0:
    return
  var entry = path[at + StorePrefix.len .. ^1]
  let slash = entry.find('/')
  if slash >= 0:
    entry = entry[0 ..< slash]
  let dash = entry.find('-')
  if dash < 0:
    return
  var name = entry[dash + 1 .. ^1]
  let lastDash = name.rfind('-')
  if lastDash > 0 and name[lastDash + 1 .. ^1] in NixOutputNames:
    name = name[0 ..< lastDash]
  let parts = name.split('-')
  for i in 1 ..< parts.len:
    if isVersionSegment(parts[i]):
      var stop = i + 1
      while stop < parts.len and (parts[stop].len > 0 and
          (parts[stop][0] in Digits or parts[stop] in NixVersionWords)):
        inc stop
      return (parts[0 ..< i].join("-"), parts[i ..< stop].join("-"))
  for i in countdown(name.len - 2, 0):
    if name[i] == '-' and name[i + 1] in Digits:
      return (name[0 ..< i], name[i + 1 .. ^1])
  (name, "")

proc nixStorePathVersion*(path: string): string =
  ## The version a nixpkgs store path's name carries, or "". See
  ## ``nixStorePathNameVersion``.
  nixStorePathNameVersion(path).version

proc versionRangeRefusal(useDef: InterfaceToolUse;
                         realizedVersion, realization, remedy: string): string

proc usesVersionRangeRefusal*(useDef: InterfaceToolUse;
                              realizedVersion, realization: string): string =
  ## The refusal, or "", for a realization that reports `realizedVersion`
  ## against the range the recipe's `uses:` declares. A declared range is
  ## honoured by every realization route or the route is refused by name:
  ## the tarball and scoop arms carry a declared version and are filtered
  ## before acquisition (`selectTarballRecord`), while a ``nixPackage`` arm
  ## carries none -- its version is whatever the pinned nixpkgs builds --
  ## so it is checked AFTER realization, against what the tool reports.
  ## A range the report cannot be read against is refused too: "the
  ## version could not be verified" is not "the version is in range"
  ## (reprobuild-pm issue 2026-10-30-path-mode-realizes-a-nix-rustc-outside-
  ## the-declared-version-range).
  versionRangeRefusal(useDef, realizedVersion, realization,
    "The pinned nixpkgs does not carry a version in range: pin a " &
    "realization that does (a tarball arm, or `" & useDef.executableName &
    "` on PATH), or widen the range")

proc versionRangeRefusal(useDef: InterfaceToolUse;
                         realizedVersion, realization, remedy: string):
    string =
  ## ``usesVersionRangeRefusal`` with the out-of-range remedy supplied by the
  ## route: what the operator can do differs between a nix arm (pin another
  ## realization) and an executable on PATH (put another one ahead of it).
  let range = requestedUsesVersionRange(useDef)
  if range.len == 0:
    return ""
  let parsed = parsedVersionRange(range)
  if realizedVersion.len == 0:
    return "tool-resolution failed: `" & useDef.packageSelector &
      "` requested by uses \"" & useDef.rawConstraint & "\" was realized " &
      "by " & realization & ", whose version probe and store path " &
      "report no version to hold against the declared range '" & range & "'; a realization " &
      "that cannot be verified is not one that satisfies it"
  if matchesVersionRange(realizedVersion, parsed):
    return ""
  "tool-resolution failed: `" & useDef.packageSelector &
    "` requested by uses \"" & useDef.rawConstraint & "\" was realized by " &
    realization & ", which reports version " & realizedVersion &
    ", outside the declared range '" & range & "'. " & remedy

proc storePathNamesRequestedPackage(pname: string; useDef: InterfaceToolUse;
                                    profile: PathOnlyToolProfile): bool =
  ## Whether a store path's pname is the package the use requested: the
  ## use's selector, or the nix attribute it was realized through (the part
  ## of ``nixSelector`` after ``#``, without a trailing ``^<outputs>``
  ## output selector, last dotted component). ``^`` is Nix's installable
  ## output-selection syntax (``#zstd^*``, ``#openssl^dev,out``; see
  ## https://nix.dev/manual/nix/latest/command-ref/new-cli/nix#installables),
  ## not part of the attribute: ``#zstd^*`` realized as ``zstd-1.5.7-dev``
  ## names ``zstd``.
  if pname.len == 0: return false
  let p = pname.toLowerAscii()
  if p == useDef.packageSelector.toLowerAscii(): return true
  var attr = profile.nixSelector
  let hash = attr.rfind('#')
  if hash >= 0: attr = attr[hash + 1 .. ^1]
  # Strip the output selector before the dot split, so the split sees only
  # the attribute path.
  let caret = attr.find('^')
  if caret >= 0: attr = attr[0 ..< caret]
  let dot = attr.rfind('.')
  if dot >= 0: attr = attr[dot + 1 .. ^1]
  attr.len > 0 and p == attr.toLowerAscii()

type
  UsesVersionOutOfRange* = object of OSError
    ## A ``nixPackage`` realization, or an executable path mode found on
    ## ``$PATH``, whose reported version the recipe's ``uses:`` range
    ## refuses (``usesVersionRangeRefusal``, ``pathToolVersionRangeRefusal``).
    ## A subtype of ``OSError`` so every existing handler still catches it,
    ## and distinct so ``tpmNix`` and ``tpmPathOnly`` can tell "this
    ## realization is the wrong version" from one that failed.

proc enforceUsesVersionRange*(profile: PathOnlyToolProfile;
                              useDef: InterfaceToolUse) =
  ## Raise ``OSError`` for a profile whose realized version is outside the
  ## recipe's declared range (see ``usesVersionRangeRefusal``).
  # The probe first: it is what the realized program says about itself. A
  # realization nothing can ask (a library) is held to the version its
  # nixpkgs store path names instead.
  var version = realizedVersionOf(profile)
  if version.len == 0:
    let named = nixStorePathNameVersion(
      if profile.selectedStorePath.len > 0: profile.selectedStorePath
      else: profile.resolvedExecutablePath)
    # A store path's version is in ITS package's numbering. When the path
    # names another package -- nixpkgs' `zlib` attribute realized by
    # `zlib-ng-compat` -- that version says nothing about the requested
    # package's range, so it is not used: the refusal below then reports the
    # realization as unverifiable rather than holding zlib's range against
    # zlib-ng's 2.x.
    if storePathNamesRequestedPackage(named.pname, useDef, profile):
      version = named.version
  let refusal = usesVersionRangeRefusal(useDef, version,
    "nix://" & profile.nixSelector & " (" & profile.resolvedExecutablePath & ")")
  if refusal.len > 0:
    raise newException(UsesVersionOutOfRange, refusal)

proc pathToolVersionRangeRefusal*(profile: PathOnlyToolProfile;
                                  useDef: InterfaceToolUse): string =
  ## The refusal, or "", for an executable path mode found on ``$PATH``
  ## (reprobuild-pm issue 2026-10-27-path-provisioned-gcc-is-not-probed-so-
  ## fpc-gcc-2-95-fails-c-builds-cryptically). Path mode took the first
  ## match unchecked, so a host whose ``$PATH`` lists Free Pascal's bundled
  ## gcc 2.95 ahead of a current one built every ``uses "gcc >=12"`` recipe
  ## with gcc 2.95 and failed inside the compile.
  ##
  ## Unlike the nix arm, a probe that reports NO version is accepted: path
  ## mode has always taken such a tool weakly, and refusing it would change
  ## every recipe whose tool has no answering version probe (decision of
  ## 2026-11-11 on that issue). Only a version that is reported and outside
  ## the range is refused.
  ##
  ## The refusal is final: path mode is strictly PATH-only (operator
  ## decision of 2026-11-17 on reprobuild-pm issue
  ## 2026-11-12-per-mode-fallback-semantics-disagree, option (b)), so the
  ## remedy names the other modes rather than any arm path mode would try.
  let version = realizedVersionOf(profile)
  if version.len == 0:
    return ""
  versionRangeRefusal(useDef, version,
    "the executable on PATH at " & profile.resolvedExecutablePath,
    "Put an in-range `" & useDef.executableName & "` ahead of it on PATH, " &
    "or widen the range. " & pathModeRemedy(useDef))

proc enforcePathToolVersionRange(profile: PathOnlyToolProfile;
                                 useDef: InterfaceToolUse) =
  ## Raise ``UsesVersionOutOfRange`` for ``pathToolVersionRangeRefusal``.
  ## ``toolProfileFor``'s ``tpmPathOnly`` arm lets it propagate: a refused
  ## PATH tool fails the resolution, exactly as an absent one does.
  let refusal = pathToolVersionRangeRefusal(profile, useDef)
  if refusal.len > 0:
    raise newException(UsesVersionOutOfRange, refusal)

type
  UnusableCCompilerOnPath* = object of OSError
    ## A C or C++ compiler driver path mode found on the host's ``$PATH``
    ## that fails ``probeCCompiler`` (``pathCCompilerUnusableRefusal``).
    ## Like ``UsesVersionOutOfRange`` and ``UnwrappedNixCompilerOnPath``, a
    ## subtype of ``OSError`` so every existing handler still catches it, and
    ## distinct so callers can tell "this compiler is on PATH and refused"
    ## from "this tool is absent".

const PathCCompilerProbeArgs* = ["-MD", "-MF", "probe.d"]
  ## The flags ``pathCCompilerUnusableRefusal`` adds to the probe compile:
  ## the depfile flags every C convention's compile passes
  ## (``conventions/c_cpp_direct.nim``: ``-MD -MF <obj>.d``). gcc 2.95 reads
  ## ``-MD`` as its old no-argument form and the ``-MF`` operand as a second
  ## input, so with ``-o`` it fails ("cannot specify -o with -c or -S and
  ## multiple compilations"), as the recipe's own compile would. The depfile
  ## is relative: the probe runs in its own scratch directory, and a fixed
  ## operand keeps the probe's memo key stable.

proc pathCCompilerUnusableRefusal*(profile: PathOnlyToolProfile;
                                   useDef: InterfaceToolUse;
                                   probeCacheDir = ""): string =
  ## The refusal, or "", for a C or C++ compiler driver
  ## (``NixCCompilerDriverNames``) path mode found on the host's ``$PATH``.
  ##
  ## Path mode takes the first match. On a host whose ``$PATH`` lists Free
  ## Pascal's bundled gcc 2.95 ahead of every usable gcc, a recipe that
  ## declared a bare ``uses: "gcc"`` -- no range for
  ## ``pathToolVersionRangeRefusal`` to hold it to -- got gcc 2.95, and the
  ## build failed inside the first compile action with gcc's own
  ## "cannot specify -o with -c or -S and multiple compilations" (or, on the
  ## Windows CI runner, ``nimbase.h: Invalid argument``), naming neither the
  ## compiler nor its version.
  ##
  ## The resolved driver is now probed the way Reprobuild's own recipe
  ## compile probes its compiler (``probeCCompiler``: the standard headers,
  ## the host pointer width), plus the conventions' depfile flags
  ## (``PathCCompilerProbeArgs``). A driver that fails is refused, naming the
  ## path, the version it reports and its own failure. Like the other
  ## path-mode refusals it is final: the next ``gcc`` on ``$PATH`` is not
  ## tried, so which compiler a build uses still depends only on the
  ## ``$PATH`` order, never on probe results. The verdict is memoised per
  ## process on the compiler's path, size and mtime, so the probe runs once
  ## per compiler binary, not once per action; a passing verdict is also
  ## recorded in ``probeCacheDir`` when one is given. A failing one never is.
  if profile.executableName notin NixCCompilerDriverNames:
    return ""
  let probe = probeCCompiler(profile.resolvedExecutablePath, probeCacheDir,
    extraArgs = @PathCCompilerProbeArgs)
  if probe.usable:
    return ""
  let version = realizedVersionOf(profile)
  var detail = probe.detail
  const maxDetail = 2000
  if detail.len > maxDetail:
    detail = detail[0 ..< maxDetail] & " [...]"
  "tool-resolution failed: " & profile.executableName &
    " requested by uses \"" & useDef.rawConstraint & "\" resolved on PATH to " &
    profile.resolvedExecutablePath & ", which reports " &
    (if version.len > 0: "version " & version
     else: "no version") &
    " and cannot compile a trivial C file that includes <stddef.h> with " &
    "the depfile flags the C conventions pass (" &
    PathCCompilerProbeArgs.join(" ") & "), so it is not used as the C " &
    "compiler.\n  failure: " & detail.replace("\n", "\n    ") &
    "\n  remedy: Put a usable `" & profile.executableName & "` ahead of it " &
    "on PATH. " & pathModeRemedy(useDef)

proc enforceUsablePathCCompiler(profile: PathOnlyToolProfile;
                                useDef: InterfaceToolUse;
                                probeCacheDir = "") =
  ## Raise ``UnusableCCompilerOnPath`` for ``pathCCompilerUnusableRefusal``.
  let refusal = pathCCompilerUnusableRefusal(profile, useDef, probeCacheDir)
  if refusal.len > 0:
    raise newException(UnusableCCompilerOnPath, refusal)

proc refuseUnusablePathCompilerDrivers*(useDefs: openArray[InterfaceToolUse];
                                        pathValue = getEnv("PATH");
                                        probeCacheDir = "") =
  ## Hold every C or C++ compiler driver among ``useDefs``
  ## (``NixCCompilerDriverNames``) to path mode's host-``$PATH`` checks
  ## without resolving a tool identity: a driver that resolves to an
  ## unwrapped Nix compiler (``UnwrappedNixCompilerOnPath``), reports a
  ## version outside its declared range (``UsesVersionOutOfRange``) or
  ## cannot compile the conventions' command line
  ## (``UnusableCCompilerOnPath``) is refused with the same message
  ## ``toolProfileFor`` would give.
  ##
  ## For the routes that run a convention's actions against the caller's
  ## ``$PATH`` with no resolved tools: path mode's standard-provider build
  ## dispatches before tool identities are resolved, so its compile actions
  ## ran ``gcc`` by bare name and a gcc 2.95 first on ``$PATH`` failed
  ## inside the first compile, naming no compiler. A driver absent from
  ## ``$PATH`` is not refused here: those routes have always left the
  ## action to report a missing program, and a recipe may declare a driver
  ## its conventions never run. Uses realized through an environment
  ## prefix, or selected for their libraries, are not looked up on
  ## ``$PATH`` by path mode at all, so they are skipped too.
  for useDef in useDefs:
    if useDef.environmentPrefixProvisioning.len > 0 or
        selectsLibraryOutputs(useDef):
      continue
    if pathModeExecutableName(useDef) notin NixCCompilerDriverNames:
      continue
    try:
      discard resolvePathOnlyTool(useDef, pathValue, nil,
        probeCacheDir = probeCacheDir)
    except UsesVersionOutOfRange, UnwrappedNixCompilerOnPath,
        UnusableCCompilerOnPath:
      raise
    except OSError:
      # Absent from $PATH: the action reports it, as before.
      discard

proc nixReceiptTextNamesProfile(receiptText: string;
                                profile: PathOnlyToolProfile): bool =
  ## ``nixReceiptNamesProfile`` over receipt text already read, so a check
  ## and what it guards (a key, a binding) see the same bytes even when
  ## another resolution sharing the store rewrites the file between them.
  var named: seq[string]
  for entry in parseNixReceipt(receiptText):
    named.add(entry.storePath)
  if named.len == 0 or profile.selectedStorePath notin named:
    return false
  for path in named:
    if path notin profile.realizedStorePaths:
      return false
  true

proc nixReceiptNamesProfile(receipt: string;
                            profile: PathOnlyToolProfile): bool =
  ## Whether ``receipt`` currently names the realization ``profile``
  ## describes: the profile's selected store path is one of the receipt's
  ## paths, and every path the receipt names is one the profile realized.
  ## The receipt's path is shared by every pin of the same tool request, so a
  ## materialization record of one pin can sit beside a receipt another pin
  ## wrote; serving that record with that receipt would hand consumers an
  ## input that names a different realization than the tool they run.
  let named = readNixReceiptPaths(receipt)
  if named.len == 0 or profile.selectedStorePath notin named:
    return false
  for path in named:
    if path notin profile.realizedStorePaths:
      return false
  true

when defined(windows):
  proc resolveNixTool*(useDef: InterfaceToolUse;
                       storeRoot = "";
                       writerMode = "direct";
                       requesterDir = ""): PathOnlyToolProfile =
    raise newException(OSError, "resolveNixTool is not supported on Windows")
else:
  proc resolveNixTool*(useDef: InterfaceToolUse;
                       storeRoot = "";
                       writerMode = "direct";
                       requesterDir = ""): PathOnlyToolProfile =
    ## Realize a ``nixPackage`` THROUGH ITS PROVISIONING EDGE and return its
    ## profile (Dependency-Provisioning-In-Build-Graph.md sections 2 and 3):
    ## a ``bakForeignProvision`` edge whose provisioner is ``"nix"``, executed
    ## by the engine's own ``"nix"`` executor through ``reprobuild-nix-daemon``
    ## and cached by the action cache under the tool store. The edge's receipt
    ## becomes ``provisioningReceipt``, which every consumer of the tool
    ## declares as an input. See ``nixToolProvisioningEdges`` for its shape.
    ##
    ## WITH NO ``storeRoot`` THERE IS NO RECEIPT. A receipt is a declared input
    ## of the tool's consumers, so it has to live at a path that outlives this
    ## resolution and is the same on the next one; the provisioning state that
    ## holds it (receipts, action cache) lives under the tool store it
    ## describes (``provisioningStateRoot``). A store-less resolution has no
    ## such place, and by this resolver's contract writes nothing that
    ## outlives the returned profile (no record, no GC root -- see
    ## ``rootNixRealization``), so it runs the same edge once, against a
    ## scratch receipt it then discards, and returns a profile with no
    ## receipt. Every build the CLI drives passes a store
    ## (``<out>/tool-store``, the producer's ``runtime-tool-store``, the store
    ## daemon's and home-apply's store root).
    let plan = nixAcquisitionPlan(useDef)
    # The flake a ``.#…`` selector names, and what the helper reports the
    # evaluation read (``flake.nix`` / ``flake.lock``), are relative to the
    # requester's working directory -- a project's own ``repro`` invocation.
    # A caller that is not the requester (the store daemon, serving a
    # client's request) names that directory in ``requesterDir``; its own
    # working directory is the requester's only for an in-process resolve.
    let workspaceRoot =
      if requesterDir.len > 0: requesterDir else: getCurrentDir()
    var materializationKey = nixMaterializationCacheKey(useDef, plan,
      workspaceRoot)
    # A plan that needs a fresh evaluation (an ``expressionFile``, a local
    # flake) has nothing to key until it is realised: its evaluation runs on
    # every build, and its realisation is the identity (Edge-Derived-
    # Identities.md §5.2). So it is realised FIRST, and its record keyed by
    # the receipt (``nixRealisedMaterializationKey``): an unchanged
    # realisation is then served without probing the tool again. With no
    # store there is no receipt and no record.
    var realisedFirst = false
    var first: tuple[paths: seq[string]; receipt: string; receiptText: string]
    if not materializationKey.cacheable and storeRoot.len > 0:
      first = realizeNixToolPaths(useDef, storeRoot, workspaceRoot,
        allOutputs = false)
      realisedFirst = true
      materializationKey = nixRealisedMaterializationKey(useDef, plan,
        first.receiptText)
    let cached = readCachedNixMaterialization(storeRoot, useDef, plan,
      materializationKey)
    if cached.hit:
      let receipt = nixToolProvisionReceipt(useDef, storeRoot)
      # Served only when the receipt binds every output by its NAR hash and
      # the stored profile says so too. A record from before NAR hashes in
      # receipts (or one whose receipt lost them) is resolved again: the
      # edge writes this store's hashes, and the profile is built from them
      # and sealed with the portability they give it. Realised first, the
      # check is over the receipt text this realisation read, the text the
      # key was computed from.
      let receiptText =
        if realisedFirst: first.receiptText
        else:
          try: readFile(extendedPath(receipt))
          except IOError, OSError: ""
      if nixReceiptTextNamesProfile(receiptText, cached.profile) and
          nixReceiptBindsEveryOutput(parseNixReceipt(receiptText)) and
          cached.profile.cachePortability == cpPortable:
        # The record is reusable only because its paths still exist (see
        # ``nixMaterializationProfileMatches``); re-assert their root so they
        # keep existing. Warm, this is one directory listing, one receipt
        # read and no process.
        rootNixRealization(storeRoot, useDef, plan,
          cached.profile.realizedStorePaths)
        result = cached.profile
        # Not part of the profile fingerprint (see the field).
        result.provisioningReceipt = receipt
        # A cached realization is held to the range too: the range is the
        # recipe's, the cache remembers only what nixpkgs built.
        enforceUsesVersionRange(result, useDef)
        return
      # The receipt is missing or names another realization (another pin of
      # the same tool request wrote it last): run the edge, which restores
      # or re-realizes this pin's receipt.

    # ONE RESOLVER AND ONE CLIENT, THE ENGINE'S. The edge is executed by the
    # engine's ``"nix"`` provisioner, which reaches ``reprobuild-nix-daemon``
    # through ``requestNixDaemon``. Before the edge existed this resolver
    # made that request itself, and before that it carried a private
    # candidate chain for the helper that had drifted from
    # ``resolveNixDaemonExecutable``: it preferred the checked-in ``tools/``
    # script, whose ``#!/usr/bin/env python3`` resolves ``python3`` through
    # the build's PATH, so under a PATH whose ``python3`` is not Python the
    # recipe's C compiler could not be provisioned ("Failed to connect or
    # spawn reprobuild-nix-daemon"). The engine's resolver tries the staged
    # helper first and refuses a script whose interpreter is missing.
    #
    # Realised above already when the plan needed a fresh evaluation; the
    # profile below is built from THAT realisation, the one its record is
    # keyed by. A local flake whose executable is in a non-default output
    # realises every output next, and the receipt then names them; its
    # record, keyed by the default outputs' receipt, is not served on the
    # next build (``nixReceiptNamesProfile``), and it is resolved again.
    if not realisedFirst:
      first = realizeNixToolPaths(useDef, storeRoot, workspaceRoot,
        allOutputs = false)
    var realized = first.paths
    var receipt = first.receipt
    var receiptText = first.receiptText

    var selectedStorePath = ""
    var resolved = ""
    for storePath in realized:
      if dirExists(extendedPath(storePath)):
        let candidate = executableInStorePath(storePath,
          plan.declaredExecutablePath)
        if candidate.len > 0:
          selectedStorePath = storePath
          resolved = candidate
          break
      elif selectedStorePath.len == 0:
        selectedStorePath = storePath
        resolved = storePath / plan.declaredExecutablePath
    if resolved.len == 0:
      # The selector's default outputs do not carry the executable (it lives
      # in a non-default output). Realize EVERY output, through the same edge
      # -- the same receipt path, a different selector and fingerprint -- so
      # the receipt names the realization the profile is built from. An
      # expression file is built whole by the helper (``nix-build``), and a
      # selector that already names its outputs (``^``) asks for them, so
      # neither has more to realize.
      if plan.nixExpressionFile.len > 0 or '^' in plan.nixSelector:
        raise newException(OSError,
          "tool-resolution failed: nix package realized outputs without " &
          plan.declaredExecutablePath & ": " & realized.join(", "))
      let all = realizeNixToolPaths(useDef, storeRoot, workspaceRoot,
        allOutputs = true)
      realized = all.paths
      receipt = all.receipt
      receiptText = all.receiptText
      selectedStorePath = ""
      resolved = ""
      for storePath in realized:
        if dirExists(extendedPath(storePath)):
          let candidate = executableInStorePath(storePath,
            plan.declaredExecutablePath)
          if candidate.len > 0:
            selectedStorePath = storePath
            resolved = candidate
            break
      if resolved.len == 0:
        raise newException(OSError,
          "tool-resolution failed: nix package realized outputs without " &
          plan.declaredExecutablePath & ": " & realized.join(", "))

    expandNixPropagatedStorePaths(realized)

    result = PathOnlyToolProfile(
      installMethod: "nix",
      packageSelector: useDef.packageSelector,
      packageId: plan.packageId,
      nixSelector: plan.nixSelector,
      declaredExecutablePath: plan.declaredExecutablePath,
      nixExpressionFile: plan.nixExpressionFile,
      realizedStorePaths: realized,
      selectedStorePath: selectedStorePath,
      lockIdentity: plan.lockIdentity,
      realizationBoundary: selectedStorePath,
      executableName: useDef.executableName,
      pathSearchList: @[selectedStorePath / "bin"],
      resolvedExecutablePath: resolved,
      adapterStrength: asStrong,
      # Portable only when the receipt binds every output it names by its
      # NAR hash (External-Package-Catalog-Adapters.md §"M21 Nix Profile
      # Slice"; Edge-Derived-Identities.md §10 decision 13 C6). Read from
      # the text this realisation read, as its paths were.
      cachePortability:
        if nixReceiptBindsEveryOutput(parseNixReceipt(receiptText)):
          cpPortable
        else: cpLocalOnly)

    for storePath in realized:
      addUniquePath(result.cmakePrefixList, storePath)
      addUniquePath(result.pkgConfigSearchList,
        storePath / "lib" / "pkgconfig")
      addUniquePath(result.pkgConfigSearchList,
        storePath / "lib64" / "pkgconfig")
      addUniquePath(result.pkgConfigSearchList,
        storePath / "share" / "pkgconfig")
      addUniquePath(result.cpathList, storePath / "include")
      addUniquePath(result.libraryPathList, storePath / "lib")
      addUniquePath(result.libraryPathList, storePath / "lib64")
    addNixDarwinSdkLibraryChannels(result)

    # Only collect probes if the output directory exists
    if dirExists(extendedPath(selectedStorePath)):
      result.probes = collectConfiguredProbes(resolved,
        useDef.packageSelector, useDef.executableName)
      # What nixpkgs built is held to the range the recipe declared.
      enforceUsesVersionRange(result, useDef)

    if storeRoot.len > 0 and dirExists(extendedPath(selectedStorePath)):
      let nixPackageName = safeStoreSegment("nix." & plan.packageId,
        "nix-package")
      let nixVersion =
        if versionFromPackageSelector(plan.packageSelector).len > 0:
          versionFromPackageSelector(plan.packageSelector)
        else:
          let segment = selectedStorePath.extractFilename
          let dash = segment.find('-')
          if dash >= 0 and dash + 1 < segment.len:
            segment[dash + 1 .. ^1]
          else:
            segment
      let unified = unifiedPrefixPath(storeRoot, nixPackageName,
        nixVersion, "nix", plan.lockIdentity,
        plan.declaredExecutablePath, "nix://" & plan.nixSelector,
        selectedStorePath, realized)
      # Root BEFORE recording: the helper's ``nix build --no-link`` left no
      # root of its own, and the record written next outlives
      # the process by design. Without its own root the recorded path stays
      # alive only while some dev-shell profile generation happens to name
      # the same path (reprobuild-pm issue 2026-10-02, addendum 2026-10-03).
      rootNixRealization(storeRoot, useDef, plan, realized)
      createDir(extendedPath(unified.absolutePath))
      writeFile(extendedPath(unified.absolutePath / "nix-store-path.txt"),
        selectedStorePath & "\n")
      discard registerInUnifiedStore(storeRoot, nixPackageName,
        nixVersion, "nix", plan.lockIdentity,
        plan.declaredExecutablePath, "nix://" & plan.nixSelector,
        selectedStorePath, "nix-store-pointer", realized,
        unified.absolutePath, [plan.declaredExecutablePath],
        writerMode = writerMode)
      result.realizedStorePaths.add(unified.absolutePath)
      # Not part of the profile fingerprint (see the field). Recorded with
      # the materialization, which is served only while the receipt still
      # names it (``nixReceiptNamesProfile``).
      result.provisioningReceipt = receipt
      writeCachedNixMaterialization(storeRoot, useDef, plan, result,
        materializationKey)
    # ``receipt`` is "" for a store-less resolution (see above).
    result.provisioningReceipt = receipt

    refreshProfileIdentity(result)

proc normalizedSha256(value: string): string =
  result = value.strip().toLowerAscii()
  if result.startsWith("sha256:"):
    result = result["sha256:".len .. ^1]
  if result.len != 64 or result.anyIt(not (it in {'0' .. '9', 'a' .. 'f'})):
    raise newException(ValueError, "invalid sha256 digest: " & value)

proc fileSha256Hex*(path: string): string =
  ## Shared streaming in-process archive verifier.
  fileShaHex(path, "sha256")

proc hostCpuToken(): string =
  ## Host CPU as the lowercase string DSL ``tarball cpu = "..."``
  ## entries match against. Mirrors the M63 ``PlatformCpu`` taxonomy
  ## (``x86_64`` and ``aarch64``) — anything else falls back to the
  ## raw `hostCPU` name.
  case hostCPU
  of "amd64", "x86_64": "x86_64"
  of "arm64", "aarch64": "aarch64"
  else: hostCPU

proc hostOsToken(): string =
  ## Host OS as the lowercase string DSL ``tarball os = "..."`` entries
  ## match against. Mirrors the M63 ``PlatformOs`` taxonomy
  ## (``windows`` / ``linux`` / ``macos``). The DSL accepts both
  ## ``macos`` and ``darwin`` for the Apple OS; we report ``macos``.
  when defined(windows): "windows"
  elif defined(macosx): "macos"
  elif defined(linux): "linux"
  else: hostOS.toLowerAscii()

proc hasTargetTarballProvisioning(useDef: InterfaceToolUse;
                                  target: RealizationTarget): bool =
  ## Whether some tarball record's (cpu, os) coordinate applies to
  ## ``target`` — whatever contributor or floor it carries. Coordinate
  ## applicability is ``realization_selection``'s rule (the arm tiers of
  ## ``packages_schema.selectArm``), so the fall-backs below and the
  ## selection that follows them cannot disagree about "is there an archive
  ## for this host".
  selectTarballRecord(useDef.tarballProvisioning, target).status notin
    {kcNoRecords, kcNoneForTarget}

proc hasHostTarballProvisioning(useDef: InterfaceToolUse): bool =
  hasTargetTarballProvisioning(useDef, hostRealizationTarget())

proc pathModeRemedy*(useDef: InterfaceToolUse): string =
  ## The remedy every path-mode refusal of ``useDef`` ends with.
  ##
  ## Path mode is strictly PATH-only: an absent or refused tool fails the
  ## build, naming the remedy (operator decision of 2026-11-17 on
  ## reprobuild-pm issue 2026-11-12-per-mode-fallback-semantics-disagree,
  ## option (b)). It never realizes a tool from an archive, Nix or a sibling
  ## source recipe, so the remedies are a mode that provisions the tool, or
  ## a per-tool provisioning override. The modes this package actually
  ## declares an arm for on this host are named, so the operator is not sent
  ## to a mode that would refuse as well; with neither, the sentence says so.
  ## The override is worded conditionally so the text stays true whether or
  ## not the workspace declares overrides yet.
  var modes: seq[string] = @[]
  if (defined(linux) or defined(macosx)) and useDef.nixProvisioning.len > 0:
    modes.add("--tool-provisioning=nix")
  if hasHostTarballProvisioning(useDef):
    modes.add("--tool-provisioning=tarball")
  let provisioned =
    if modes.len > 0:
      "Realize it with " & modes.join(" or ") &
        " (its package declares that realization for this host)"
    else:
      "Its package declares no nix or tarball realization for this host, " &
        "so --tool-provisioning=nix|tarball needs one added first"
  "--tool-provisioning=path takes tools from PATH only and does not fall " &
    "back to an archive, Nix or a source recipe. " & provisioned &
    ", or give `" & useDef.packageSelector & "` a per-tool provisioning " &
    "override where the workspace declares one."

const LinuxHostToolchainPackages* = ["gcc", "make", "binutils", "ar", "strip"]
  ## The Linux C toolchain packages (Dependency-Provisioning-In-Build-Graph.md
  ## §4.3, "Not the Linux C toolchain"). Tarball mode does not fall through
  ## to their source recipes on a Linux host: those recipes need each other.
  ## ``gcc``, ``ar`` and ``strip`` have a Linux x86_64 archive
  ## (``linux_toolchain_pin`` in the standard library), so on such a host
  ## tarball mode realizes them and never reaches the fall-through; ``make``
  ## and ``binutils`` have none.

proc linuxHostToolchainFallThroughSkipsArchive*(useDef: InterfaceToolUse;
                                                hostOs = hostOS): bool =
  ## Whether a fall-back that would take ``useDef``'s host archive must not,
  ## because the archive is the Linux C toolchain one: nix mode's fall-back
  ## when the recipe's range refuses the pinned Nix version. (Path mode,
  ## which also consulted this, no longer falls back at all.)
  ##
  ## That archive carries its own glibc and is relocated onto it
  ## (``linux_toolchain_pin``), so it links executables against the loader
  ## and C library in the store, not the host's. Tarball mode
  ## takes it because the user asked for archives; a nix-mode build asked
  ## for a Nix toolchain, and silently getting one with a different C
  ## library would change what its executables link against. Nix mode keeps
  ## what it did before the archive was catalogued: the refusal.
  hostOs == "linux" and useDef.packageSelector in LinuxHostToolchainPackages

proc nixModeTakesTarballArm*(useDef: InterfaceToolUse;
    target = hostRealizationTarget()): bool =
  ## Whether ``tpmNix`` realizes ``useDef`` from its tarball arm because the
  ## catalog declares no ``nixPackage`` arm for it at all, and does declare
  ## an archive for ``target``. Without this a tool the catalog pins only as
  ## an archive (``zig``) is unrealizable under ``--tool-provisioning=nix``,
  ## while tarball mode and the stdlib fall-through
  ## (``tryResolveStdlibProvisioning``) already take the archive.
  useDef.nixProvisioning.len == 0 and
    hasTargetTarballProvisioning(useDef, target)

proc nixRangeRefusalFallsBackToTarball*(useDef: InterfaceToolUse;
    target = hostRealizationTarget()): bool =
  ## Whether ``tpmNix`` may realize ``useDef`` from its tarball arm after
  ## the ``nixPackage`` arm was refused for its version: the recipe declared
  ## a range, and an archive for ``target`` declares a version inside it.
  ## The pinned nixpkgs carries one version of each package; a recipe that
  ## needs a newer one is served by an archive the catalog pins with its
  ## digest, which is what the refusal tells the author to add. Without a
  ## range, or without an archive in range, the refusal stands.
  let range = requestedUsesVersionRange(useDef)
  range.len > 0 and
    not linuxHostToolchainFallThroughSkipsArchive(useDef, $target.os) and
    selectTarballRecord(useDef.tarballProvisioning, target,
      "", none(string), versionRange = range).status == kcSelected

proc nixSelectionRangeRefusal*(useDef: InterfaceToolUse;
    target = hostRealizationTarget()): string =
  ## The refusal, or "", when the recipe's range admits none of the
  ## ``nixPackage`` entries that declare a release. That is the same answer
  ## a realized out-of-range version gives (``UsesVersionOutOfRange``), made
  ## before anything is built, so ``tpmNix`` treats it the same way: an
  ## in-range archive is taken (``nixRangeRefusalFallsBackToTarball``), and
  ## otherwise the refusal stands.
  let range = requestedUsesVersionRange(useDef)
  if range.len == 0 or useDef.nixProvisioning.len == 0:
    return ""
  let locked = lockedCandidates(useDef, useDef.nixProvisioning)
  let choice = selectNixRecord(locked.records, target, "",
    contributorPin(useDef), versionRange = range)
  if choice.status == kcVersionNotOffered:
    "tool-resolution failed: package \"" & useDef.packageSelector &
      "\" requested by uses \"" & useDef.rawConstraint & "\": " &
      choice.detail
  else: ""

proc selectTarballProvisioning*(useDef: InterfaceToolUse;
                                honorRequestedContributor = true;
                                target = hostRealizationTarget()):
    InterfaceTarballProvisioning =
  ## The ``uses:`` tarball selection — ``realization_selection.
  ## selectTarballRecord``, the selection a home profile makes too
  ## (Provisioning-Contributions.md §"Profile Package References"): the most
  ## specific (cpu, os) coordinate wins, then the highest satisfied
  ## microarchitecture floor, then declaration order — so an early entry
  ## still beats a later catch-all of the same specificity, as before.
  ##
  ## WHICH contributor's entries are eligible is decided among the entries
  ## that apply to the target, by the resolver's pin (``contributorPin``),
  ## else a unique eligible contributor, else an ambiguity refusal -- and a
  ## committed-lock pin names the realization, in which case that entry and
  ## no other is taken, or the selection refuses. The ``uses:`` version
  ## range filters as it does unpinned (``requestedUsesVersionRange``).
  # Selection step 1: a package declared for other platforms is refused by
  # reason before any record of this kind is looked at.
  refuseUnavailableForUse(useDef, target)
  let pin = contributorPin(useDef, honorRequestedContributor)
  let locked = lockedCandidates(useDef, useDef.tarballProvisioning)
  let wanted = lockedRealizationOf(useDef)
  let versionRange = requestedUsesVersionRange(useDef)
  if locked.records.len == 0:
    refuseLockedRealizationMissing(useDef, "tarball",
      " eligible" & targetScope(target))
  let choice = selectTarballRecord(locked.records, target, "", pin,
    versionRange = versionRange)
  case choice.status
  of kcSelected:
    useDef.tarballProvisioning[locked.positions[choice.index]]
  of kcNoneForTarget, kcContributorNotOffered:
    if wanted.len > 0:
      # The locked realization exists but is declared for another target:
      # it is refused, never replaced by the contributor's entry for this one.
      refuseLockedRealizationMissing(useDef, "tarball",
        " eligible" & targetScope(target))
    let unpinned = selectTarballRecord(useDef.tarballProvisioning, target,
      "", none(string), versionRange = versionRange)
    if pin.isNone or
        unpinned.status in {kcNoRecords, kcNoneForTarget, kcInvalidRecord}:
      raise newException(ValueError,
        "tool-resolution failed: no tarball provisioning entry for package \"" &
        useDef.packageSelector & "\" matches host cpu=" &
        $target.platform.family & " os=" & $target.os & " (" &
        $useDef.tarballProvisioning.len &
        " entries; see the package's `provisioning:` block)")
    raise selectionFailure(useDef, rkTarball, choice, unpinned, pin, target)
  else:
    raise selectionFailure(useDef, rkTarball, choice,
      selectTarballRecord(useDef.tarballProvisioning, target, "",
        none(string), versionRange = versionRange), pin, target)

proc tarballAcquisitionPlan*(useDef: InterfaceToolUse;
                             honorRequestedContributor = true;
                             target = hostRealizationTarget()):
    TarballAcquisitionPlan =
  # Before "declares no records of this kind": a package unavailable on the
  # target is refused by that reason, whatever its records.
  refuseUnavailableForUse(useDef, target)
  if useDef.tarballProvisioning.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: package \"" & useDef.packageSelector &
      "\" requested by uses \"" & useDef.rawConstraint &
      "\" does not declare provisioning: tarball metadata" &
      noProvisioningAtAllHint(useDef))
  let selected = selectTarballProvisioning(useDef, honorRequestedContributor,
    target)
  # Decode every installation field before an edge can download anything.
  let installation = archiveInstallerFeatures(selected).len > 0
  let decoded = if installation:
      archiveRealizationOf(useDef.packageSelector, selected)
    else: ArchiveRealization()
  let algorithm = if installation: decoded.digestAlgorithm else: "sha256"
  let digest = if installation: decoded.digestValue
    else: normalizedSha256(selected.sha256)
  let sha256 = if algorithm == "sha256": digest else: ""
  if selected.url.len == 0 or selected.executablePath.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: incomplete tarball metadata for package \"" &
      useDef.packageSelector & "\"")
  if selected.executablePath.unsafeRelativePath:
    raise newException(ValueError,
      "tool-resolution failed: unsafe tarball executablePath for package \"" &
      useDef.packageSelector & "\": " & selected.executablePath)
  TarballAcquisitionPlan(
    record: selected,
    digestAlgorithm: algorithm,
    digestValue: digest,
    packageSelector: useDef.packageSelector,
    packageId: if selected.packageId.len >
    0: selected.packageId else: selected.url,
    url: selected.url,
    mirrors: selected.mirrors,
    sha256: sha256,
    archiveType: if selected.archiveType.len >
    0: selected.archiveType else: "tar.gz",
    declaredExecutablePath: selected.executablePath,
    declaredExecutableAlias: selected.executableAlias,
    declaredPrunePaths: selected.prunePaths,
    declaredNonRedistributable: selected.nonRedistributable,
    declaredLauncher: selected.launcher,
    declaredClosureManifest: selected.closureManifest,
    closureManifestRoot:
      if selected.location.file.len > 0: parentDir(selected.location.file)
      else: "",
    stripComponents: selected.stripComponents,
    lockIdentity: contributorLockIdentity(selected.contributor,
      useDef.provisioningPin, tarballRealizationLockIdentity(selected)),
    postExtract: postExtractStepDeclFor(useDef, selected))

proc systemToolEnv(): StringTableRef =
  ## A copy of the current environment with the dynamic-linker override
  ## variables removed, for spawning a SYSTEM tool resolved off PATH.
  ##
  ## A nix-built `repro` runs with `LD_LIBRARY_PATH` pointing at nix-store lib
  ## dirs so it can dlopen its own clingo / zstd / openssl by leaf name (the
  ## build strips rpath — the `.rodata`-bake guard). Those vars are inherited by
  ## every child process, so a SYSTEM binary like the runner's `/usr/bin/curl`
  ## is forced to load the nix `libssl`/`libcrypto` instead of its own — which
  ## fails when the nix build needs a newer glibc than the (e.g. Debian) runner
  ## has: `/usr/bin/curl: libc.so.6: version 'GLIBC_2.38' not found (required by
  ## …/openssl-3.6.1/lib/libssl.so.3)`. A system tool must use its own system
  ## libraries; scrub the overrides so it does. `repro`'s own env is untouched.
  ##
  ## The list is `repro_core/process_env.LoaderControlEnvNames`: every
  ## variable through which a caller can make the loader put something into,
  ## or say something about, a child it did not build. Tracing is not
  ## harmless here: `downloadUrlToFile` captures the child's stderr into its
  ## error, so an inherited `LD_DEBUG` would bury the one line that matters
  ## under the loader's trace, and `LD_DEBUG_OUTPUT` would have a host tool
  ## write files wherever the caller pointed it. PATH is deliberately KEPT:
  ## this is the class-2 PATH-only tier and PATH is how it finds tools at all.
  result = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    result[k] = v
  dropLoaderControls(result)

# ---------------------------------------------------------------------------
# The tools a tarball provisioning edge may take from the host.
#
# Dependency-Provisioning-In-Build-Graph.md section 4: a provisioning edge
# never finds its own tools on the ambient PATH. Everything it needs is either
# a provisioned package reached through a DEPENDENCY EDGE (7-Zip, zstd -- see
# `ExtractorTools` and `tarballProvisioningEdges`), in-process code (SHA-256),
# or one of the IRREDUCIBLE tools below, which the operating system itself
# provides and which are therefore where provisioning has to start. Section
# 4.1 of the spec lists them; these procs are that list.
#
# On Windows every one of them is named by ABSOLUTE PATH under the system
# directory, so a same-named program earlier on PATH (Git for Windows' GNU tar,
# a Scoop curl, a stray 7z) is never what runs.
# ---------------------------------------------------------------------------

proc windowsSystemTool*(relative: string): string =
  ## `%SystemRoot%\System32\<relative>`. Windows only; "" elsewhere.
  when defined(windows):
    getEnv("SystemRoot", getEnv("WINDIR", r"C:\Windows")) / "System32" /
      relative
  else:
    ""

proc requireWindowsSystemTool(relative, purpose: string): string =
  result = windowsSystemTool(relative)
  if not fileExists(extendedPath(result)):
    raise newException(OSError,
      "tool-resolution failed: " & purpose & " needs the operating system's " &
      result & ", which is not present. It is one of the tools tarball " &
      "provisioning takes from Windows itself " &
      "(Dependency-Provisioning-In-Build-Graph.md section 4.1).")

type
  ExtractorTools* = object
    ## The extractors a tarball provisioning edge received from its
    ## DEPENDENCY EDGES -- realized packages, never PATH lookups. Empty means
    ## the edge declared no such dependency, and an archive that needs it is
    ## refused by name rather than satisfied from the host.
    sevenZip*: string
    zstd*: string
    patchelf*: string
      ## The ELF editor an archive that declares an ELF relocation is
      ## rewritten with (``ElfRelocationToolRole``).
    elfRuntimePrefix*: string
      ## The realized prefix of the archive's ``elfRuntimePackage``, whose
      ## loader and C library its programs are relocated onto
      ## (``elfRuntimeRole``). Empty when the archive names none.
    installation*: ArchiveStageTools

const
  ExtractorRoleSevenZip* = "7z"
  ExtractorRoleZstd* = "zstd"
  ElfRelocationToolRole* = "patchelf"
    ## The realization helper that rewrites ``PT_INTERP`` and ``DT_RPATH``
    ## of an archive that declares an ELF relocation: the stdlib ``patchelf``
    ## package, realized by its own provisioning edge like an extractor.
  ElfRuntimeRolePrefix* = "elf-runtime:"
    ## Prefix of the dependency role that realizes an archive's
    ## ``elfRuntimePackage``: ``elf-runtime:<package>``. The edge realizes
    ## that package's host ``tarball`` arm into the same tool store, and the
    ## relocation reads the loader and library directories from its prefix.

proc elfRuntimeRole*(packageName: string): string =
  ## The dependency role of an archive whose programs are relocated onto
  ## ``packageName``'s loader and C library.
  ElfRuntimeRolePrefix & packageName

proc isElfRuntimeRole(role: string): bool =
  role.startsWith(ElfRuntimeRolePrefix) and
    role.len > ElfRuntimeRolePrefix.len

proc extractorRolesFor*(archiveType: string): seq[string] =
  ## Which provisioned extractors realizing an archive of `archiveType`
  ## needs, beyond the irreducible host tools. This is the dependency list of
  ## a tarball provisioning edge, and the only place it is decided.
  case archiveType.toLowerAscii()
  of "7z", "7z.exe", "7z-sfx": @[ExtractorRoleSevenZip]
  of "tar.zst", "tzst", "pkg.tar.zst", "conda": @[ExtractorRoleZstd]
  else: @[]

proc missingExtractor(role, archivePath: string): ref OSError =
  newException(OSError,
    "tool-resolution failed: extracting " & archivePath & " needs " &
    (if role == ExtractorRoleSevenZip: "7-Zip" else: "zstd") &
    ", and this realization was given none. An extractor is a provisioned " &
    "package reached through a dependency edge of the provisioning edge " &
    "(Dependency-Provisioning-In-Build-Graph.md section 4), never a program " &
    "found on PATH; realize the archive through `resolveTarballTool`, which " &
    "builds that edge.")

proc provisioningCurl(): string =
  ## The downloader. Windows: `System32\curl.exe` (shipped since Windows 10
  ## 1803). Elsewhere: the host's curl -- on macOS `/usr/bin/curl`, on Linux
  ## the base system's; see section 4.1 for why Linux cannot do better.
  when defined(windows):
    requireWindowsSystemTool("curl.exe", "downloading a tool archive")
  else:
    for candidate in ["/usr/bin/curl", "/bin/curl"]:
      if fileExists(candidate):
        return candidate
    findExe("curl")

proc downloadUrlToFile(url, destination: string) =
  createDir(extendedPath(parentDir(destination)))
  if url.startsWith("file://"):
    let source = url["file://".len .. ^1]
    if not fileExists(extendedPath(source)):
      raise newException(IOError, "file URL does not exist: " & url)
    copyFile(extendedPath(source), extendedPath(destination))
  elif url.startsWith("http://") or url.startsWith("https://"):
    let curl = provisioningCurl()
    if curl.len == 0:
      raise newException(IOError,
        "curl is required to download archive URL: " & url)
    # stderr is captured, not handed to `poParentStreams`: with the parent's
    # streams curl's own diagnostic -- or the loader's, when the child dies
    # before `main` -- went to the terminal and never reached the exception,
    # so `verifiedDownload` reported only "all tarball archive URLs failed"
    # and pointed at the URL. `-o` sends the body to `destination`, so the
    # merged stream carries nothing but diagnostics; it is read to EOF before
    # `waitForExit` so a chatty child cannot block on a full pipe.
    # `-q`, which counts only as the first option: a proxy or a certificate
    # authority comes from the environment, not from a curl configuration file
    # (https://curl.se/docs/manpage.html#-q).
    let process = startProcess(curl,
      args = ["-q", "-L", "--fail", "--silent", "--show-error", "-o",
        destination, url],
      env = systemToolEnv(),
      options = {poUsePath, poStdErrToStdOut})
    var diagnostic = ""
    try:
      diagnostic = drainStream(process.outputStream()).strip()
    except CatchableError:
      discard
    let exitCode = waitForExit(process)
    close(process)
    if exitCode != 0:
      const DiagnosticLimit = 4096
      if diagnostic.len > DiagnosticLimit:
        diagnostic = "..." & diagnostic[^DiagnosticLimit .. ^1]
      raise newException(IOError,
        "curl failed (exit " & $exitCode & ") while downloading archive URL: " &
        url & (if diagnostic.len > 0: ": " & diagnostic else: ""))
  else:
    if not fileExists(extendedPath(url)):
      raise newException(IOError, "unsupported archive URL or missing file: " & url)
    copyFile(extendedPath(url), extendedPath(destination))

proc archiveDigestAlgorithm(plan: TarballAcquisitionPlan): string =
  if plan.digestAlgorithm.len > 0: plan.digestAlgorithm else: "sha256"

proc archiveDigestValue(plan: TarballAcquisitionPlan): string =
  if plan.digestValue.len > 0: plan.digestValue else: plan.sha256

proc declaresElfRelocation*(record: InterfaceTarballProvisioning): bool =
  ## Whether realizing ``record`` rewrites the ELF files it ships
  ## (``elfInterpreter`` / ``elfRunpath`` / ``gccLinkSpecs`` /
  ## ``gccSpecDefaults``) to name the loader and C library realized with it.
  ## A ``gccSpecDefaults`` without ``gccLinkSpecs`` counts, so realization
  ## refuses it (``writeGccLinkSpecs``) instead of dropping it.
  ## Dependency-Provisioning-In-Build-Graph.md §4.2, "Relocating a
  ## dynamically linked archive".
  let detail = record.detail
  detail.elfInterpreter.len > 0 or detail.elfRunpath.len > 0 or
    detail.gccLinkSpecs.len > 0 or detail.gccSpecDefaults.len > 0 or
    detail.elfRuntimePackage.len > 0

proc installationIdentity(plan: TarballAcquisitionPlan): string =
  ## Every semantic install field and helper receipt is an input to both
  ## local and shared-cache prefix identity. Plain archives retain their key.
  if archiveInstallerFeatures(plan.record).len > 0 or
      plan.record.detail.extraExecutables.len > 0 or
      plan.record.detail.executableExtraAliases.len > 0 or
      declaresElfRelocation(plan.record):
    $jsonutils.toJson(plan.record.detail) & "\0tools:" & plan.installationToolsIdentity
  else: ""

proc verifiedDownload(plan: TarballAcquisitionPlan; storeRoot: string):
    tuple[path: string; selectedUrl: string] =
  let algorithm = archiveDigestAlgorithm(plan)
  let expected = archiveDigestValue(plan)
  if algorithm == "sha1":
    stderr.writeLine("WSha1HashAccepted: " & plan.packageSelector &
      " is pinned by the upstream's weak SHA-1 digest")
  let downloads = storeRoot / "downloads"
  let tmpRoot = storeRoot / "tmp"
  createDir(extendedPath(downloads))
  createDir(extendedPath(tmpRoot))
  # Windows command dispatch and installer tools rely on native extensions.
  # Keep executable/MSI suffixes when a formerly home-only record reaches
  # this common downloader; ordinary archive cache paths stay unchanged.
  let suffix =
    case plan.archiveType.toLowerAscii()
    of "installer-nsis", "7z-sfx", "7z.exe": ".exe"
    of "installer-msi": ".msi"
    else: ".archive"
  let finalPath = downloads / (expected & suffix)
  if fileExists(extendedPath(finalPath)):
    let actual = fileShaHex(finalPath, algorithm)
    if actual == expected:
      return (path: finalPath, selectedUrl: "cache")
    removeFile(extendedPath(finalPath))

  var diagnostics: seq[string] = @[]
  var mismatch: ref EBuiltinDigestMismatch
  for url in @[plan.url] & plan.mirrors:
    let tmpPath = tmpRoot / ("download." & $getCurrentProcessId() & "." &
      $getTime().toUnix & "." & $diagnostics.len)
    try:
      downloadUrlToFile(url, tmpPath)
      let actual = fileShaHex(tmpPath, algorithm)
      if actual != expected:
        diagnostics.add(url & ": " & algorithm & " mismatch expected " & expected &
          " got " & actual)
        # Preserve the verifier's structured failure for callers while
        # still allowing a later mirror to supply the declared bytes.
        mismatch = newException(EBuiltinDigestMismatch,
          diagnostics[^1])
        mismatch.packageId = plan.packageSelector
        mismatch.expectedAlgorithm = algorithm
        mismatch.expectedDigest = expected
        mismatch.observedDigest = actual
        mismatch.step = 7
        mismatch.stepName = "realize"
        removeFile(extendedPath(tmpPath))
        continue
      try:
        moveFile(extendedPath(tmpPath), extendedPath(finalPath))
      except OSError:
        if fileExists(extendedPath(finalPath)) and fileShaHex(finalPath, algorithm) == expected:
          if fileExists(extendedPath(tmpPath)):
            removeFile(extendedPath(tmpPath))
        else:
          raise
      return (path: finalPath, selectedUrl: url)
    except CatchableError as e:
      diagnostics.add(url & ": " & e.msg)
      if fileExists(extendedPath(tmpPath)):
        removeFile(extendedPath(tmpPath))
  let message = "tool-resolution failed: all tarball archive URLs failed for " &
    plan.packageSelector & "\n" & diagnostics.join("\n")
  if not mismatch.isNil:
    mismatch.msg = message
    raise mismatch
  raise newException(OSError, message)

proc requireHostTar(): string =
  ## N51: the two ``tar`` call sites below named their tool as the bare
  ## string ``"tar"`` and reported failures against ``findExe("tar")``. On
  ## Windows those are different programs — ``CreateProcessW`` searches the
  ## SYSTEM DIRECTORY before ``%PATH%``, so the bare string ran System32's
  ## bsdtar 3.8.8 while the diagnostic named ``%PATH%``'s GNU tar 1.35.
  ##
  ## ``resolveHostTar`` reproduces that order explicitly (system directory,
  ## then PATH) so the program that runs is the program that was resolved and
  ## the program the error names — WITHOUT flipping which tar production
  ## executes. See ``repro_core/host_tar`` for the measurement and for why
  ## the obvious ``findExe``-only fix was rejected.
  ##
  ## On Windows a provisioning edge takes tar from the SYSTEM DIRECTORY only
  ## (Dependency-Provisioning-In-Build-Graph.md section 4.1): System32's
  ## bsdtar is part of the OS, and the PATH fallback `resolveHostTar` keeps
  ## for other callers is the ambient lookup section 4 rules out. The
  ## explicit `REPRO_HOST_TAR` override still wins -- it names a program by
  ## absolute path, which is a decision, not a search.
  when defined(windows):
    if getEnv(HostTarOverrideEnv).len == 0:
      return requireWindowsSystemTool("tar.exe", "extracting a tar archive")
  let tar = resolveHostTar()
  if tar.exe.len == 0:
    raise newException(OSError,
      "tool-resolution failed: no 'tar' found (looked in " &
      hostTarSearchDescription() & ")")
  tar.exe

proc tarDecompressorFor*(archiveType: string): string =
  ## The external program GNU tar execs to read a compressed tar of
  ## `archiveType`, or "" for a type it reads itself (plain `tar`) or does not
  ## hand to tar's own decompression flags at all.
  case archiveType.toLowerAscii()
  of "tar.gz", "tgz": "gzip"
  of "tar.xz", "txz": "xz"
  of "tar.bz2", "tbz", "tbz2": "bzip2"
  else: ""

var gnuTarProbeCache {.threadvar.}: Table[string, bool]

proc hostTarExecsDecompressors(tarExe: string): bool =
  ## Whether `tarExe` decompresses `-z` / `-J` / `-j` by exec'ing an external
  ## `gzip` / `xz` / `bzip2` from PATH. GNU tar always does; bsdtar
  ## (libarchive — macOS `/usr/bin/tar`, Windows System32 `tar.exe`)
  ## decompresses in-process and needs none of them. Only a tar whose
  ## `--version` banner says GNU is treated as needing them, so a bsdtar host
  ## is never refused for a program it would not have run.
  if tarExe in gnuTarProbeCache:
    return gnuTarProbeCache[tarExe]
  let probe = uncontrolledExecCmdEx(shellCommand(@[tarExe, "--version"]))
  result = probe.exitCode == 0 and "GNU tar" in probe.output
  gnuTarProbeCache[tarExe] = result

proc requireTarDecompressor(tarExe, archivePath, archiveType: string) =
  ## Refuse, by name, a compressed tar archive whose decompressor `tarExe`
  ## would have to exec and cannot find — BEFORE tar runs.
  ##
  ## Without this the failure surfaced as "tar listing failed" with the
  ## missing program visible only in tar's child transcript
  ## (`tar (child): xz: Cannot exec`), twice, because the bsdtar retry in
  ## `runTarTwice` repeats the same exec. The lookup is on the PATH tar
  ## inherits from this process, which is the PATH GNU tar's `execlp` uses.
  let prog = tarDecompressorFor(archiveType)
  if prog.len == 0 or not hostTarExecsDecompressors(tarExe):
    return
  if uncontrolledFindExe(prog).len > 0:
    return
  raise newException(OSError,
    "tool-resolution failed: no '" & prog & "' decompressor on PATH for the " &
    archiveType & " archive " & archivePath & ": " & tarExe &
    " is GNU tar, which decompresses " & archiveType & " by running '" & prog &
    "' from PATH. Remedy: install " & prog & " (or put it on PATH), or set " &
    HostTarOverrideEnv & " to a tar that decompresses in-process (bsdtar).")

type TarRunner = proc(command: string): tuple[output: string, exitCode: int]
  ## How a ``runTarTwice`` attempt actually reaches the process table. The two
  ## call sites below differ deliberately: the tarball arm runs the ``tar``
  ## this repository's own execution profiles resolve, while the conda arm
  ## runs one found on the ambient PATH by ``uncontrolledFindExe`` and must
  ## say so through ``uncontrolledExecCmdEx``. Threading the runner keeps that
  ## distinction visible instead of flattening both onto one API.

proc runTarTwice(tarExe: string; gnuOnlyFlags, tailArgs: openArray[string];
                 runner: TarRunner):
    tuple[output: string, exitCode: int, attempts: string] =
  ## N48 — W16's remedy, applied to this module's two ``tar`` call sites.
  ##
  ## Run ``tar`` twice at most: once with the GNU-only flags prepended, then
  ## — ONLY if that failed — without them, for bsdtar. Returns the SECOND
  ## attempt's result when there is one, plus a transcript of both so a
  ## failure names what was tried rather than only that it did not work.
  ## This mirrors ``runTarExtract`` in
  ## ``libs/repro_home_apply/src/repro_home_apply/builtin_adapter.nim``; see
  ## the W16 block comment there for the measurements.
  ##
  ## ``--force-local`` is the only remedy for GNU tar reading a ``-f`` operand
  ## whose first ``:`` precedes any ``/`` as a remote ``host:path`` — every
  ## absolute Windows path, in other words. It is a GNU extension: bsdtar
  ## answers "Option --force-local is not supported" and exits 1. So it can
  ## never be mandatory, and an attempt that is ALLOWED TO FAIL is how both
  ## tars reach their own shape from one call site.
  ##
  ## No shell: the argv is assembled and quoted per element, and no element
  ## carries an operator. ``scripts/check_shell_command_strings.sh`` is the
  ## gate on that.
  var gnuArgv = @[tarExe]
  for f in gnuOnlyFlags: gnuArgv.add(f)
  for a in tailArgs: gnuArgv.add(a)
  let gnuRes = runner(shellCommand(gnuArgv))
  if gnuRes.exitCode == 0:
    return (gnuRes.output, 0, "")
  var plainArgv = @[tarExe]
  for a in tailArgs: plainArgv.add(a)
  let plainRes = runner(shellCommand(plainArgv))
  let transcript =
    "\n  attempt 1 (GNU: " & gnuOnlyFlags.join(" ") & ") exit=" &
    $gnuRes.exitCode & ": " & gnuRes.output.strip() &
    "\n  attempt 2 (no GNU-only flags) exit=" & $plainRes.exitCode & ": " &
    plainRes.output.strip()
  (plainRes.output, plainRes.exitCode, transcript)

proc validateTarEntries(archivePath, archiveType: string) =
  ## Sanity-check that the archive's entry names do not escape the
  ## extraction directory via absolute paths or `..` traversal. Only
  ## tar-family archives carry a cheap-to-list table; for zip / 7z /
  ## raw payloads the extraction tools themselves refuse unsafe
  ## entries (Expand-Archive, 7z, unzip all reject parent-relative
  ## paths in their default modes), so we skip the pre-listing pass.
  ##
  ## N48: this listing runs BEFORE the extraction below it and hands ``tar``
  ## the same absolute Windows ``archivePath`` — so being first, it is where
  ## the archive operand's defect BITES first. Fixing the extraction alone
  ## left this raising "Cannot connect to M: resolve failed" and the
  ## extraction was never reached at all.
  ##
  ## The ``--force-local`` attempt is the load-bearing half here: an ``-f``
  ## operand is the one GNU tar reads as ``host:path``, and it is NOT the one
  ## GNU tar unquotes (measured — see ``repro_core/paths.tarOperand``).
  ## ``tarOperand`` rides along as defence in depth so every ``tar`` operand
  ## in this module goes through one rule.
  let lowerType = archiveType.toLowerAscii()
  let tailArgs =
    case lowerType
    of "tar.gz", "tgz":
      @["-tzf", tarOperand(archivePath)]
    of "tar.xz", "txz":
      @["-tJf", tarOperand(archivePath)]
    of "tar.bz2", "tbz", "tbz2":
      @["-tjf", tarOperand(archivePath)]
    of "tar":
      @["-tf", tarOperand(archivePath)]
    of "zip", "7z", "7z.exe", "7z-sfx", "raw", "conda", "tar.zst", "tzst",
        "pkg.tar.zst", "msi":
      # Formats this pre-flight listing does not inspect. For the archive
      # types host `tar` cannot read directly, listing would need the same
      # decompression the extraction arm performs, which is work done twice
      # to answer a question the extraction already answers.
      return
    else:
      raise newException(ValueError,
        "tool-resolution failed: unsupported tarball archiveType " & archiveType)
  let tarExe = requireHostTar()
  requireTarDecompressor(tarExe, archivePath, archiveType)
  # The listing below is read through ``execCmdExCloseOnce``, which merges
  # stderr into stdout, so every line tar prints is checked as an entry name.
  # GNU tar warns on stderr about pax keywords it does not know — notably the
  # ``LIBARCHIVE.xattr.*`` keywords macOS ``/usr/bin/tar`` writes for every
  # file's xattrs (``com.apple.provenance``) — and that line begins with tar's
  # own absolute path, so the check below refused every macOS-built archive
  # as "unsafe" (reprobuild-pm issue 2026-10-16-tar-listing-preflight-reads-
  # tar-warnings-as-archive-entries). Two GNU-only flags keep tar's own
  # messages out of the listing on the GNU attempt:
  #
  #   * ``--warning=none`` silences GNU tar's warning class
  #     (https://www.gnu.org/software/tar/manual/html_node/warnings.html).
  #     Warnings never change tar's exit status, and errors are not warnings,
  #     so a truncated, unreadable or undecompressable archive still exits
  #     non-zero and is still refused below (GNU tar 1.35: exit 2).
  #   * ``--absolute-names`` (``-P``): ``Removing leading `/' from member
  #     names`` is NOT in that warning class and survives ``--warning=none``.
  #     In list mode ``-P`` only stops that message: tar prints member names
  #     as stored either way (measured on GNU tar 1.35, an ``/etc/hosts`` and
  #     a ``../x`` entry list identically with and without it), so an unsafe
  #     entry still reaches the check below — and the refusal now names the
  #     entry instead of tar's diagnostic about it.
  #
  # Neither flag can hide an entry: they only REMOVE diagnostic lines, and
  # entry names are on stdout regardless, so the unsafe-entry check is not
  # weakened. Filtering lines by a ``tar:`` prefix instead would be, because
  # an entry may be named like that. Reading stdout apart from stderr is the
  # more general fix, but it needs both pipes drained concurrently (a quiet
  # stdout with a full stderr pipe deadlocks), which no exec helper here
  # provides. bsdtar refuses both flags, falls through to the plain attempt
  # and needs neither: libarchive reads ``LIBARCHIVE.xattr`` natively.
  let res = runTarTwice(tarExe,
    ["--force-local", "--warning=none", "--absolute-names"], tailArgs,
    proc(command: string): tuple[output: string, exitCode: int] =
      execCmdExCloseOnce(command))
  if res.exitCode != 0:
    raise newException(OSError,
      "tool-resolution failed: tar listing failed for " & archivePath &
      " using " & tarExe &
      (if res.attempts.len > 0: res.attempts else: "\n" & res.output))
  for entry in res.output.splitLines:
    let normalized = entry.replace('\\', '/')
    if normalized.len == 0:
      continue
    if normalized.startsWith("/") or normalized == ".." or
        normalized.startsWith("../") or normalized.contains("/../") or
        normalized.endsWith("/.."):
      raise newException(OSError,
        "tool-resolution failed: unsafe archive entry: " & entry)

proc resolveZipExtractor(): tuple[exe: string; kind: string] =
  ## Choose a zip extractor. PowerShell (.NET's zip reader) is the
  ## native Windows path and round-trips both `\\`- and `/`-separated
  ## archives. `unzip` is the POSIX baseline. Returns a (path, kind)
  ## pair; `kind` discriminates the command line shape because they
  ## are NOT interchangeable.
  ##
  ## Windows: the OS's own Windows PowerShell, by absolute path
  ## (section 4.1 of Dependency-Provisioning-In-Build-Graph.md).
  when defined(windows):
    return (exe: requireWindowsSystemTool(
      r"WindowsPowerShell\v1.0\powershell.exe", "extracting a zip archive"),
      kind: "powershell")
  let unzipExe = findExe("unzip")
  if unzipExe.len > 0:
    return (exe: unzipExe, kind: "unzip")
  when not defined(windows):
    let ps = findExe("powershell")
    if ps.len > 0:
      return (exe: ps, kind: "powershell")
  raise newException(OSError,
    "tool-resolution failed: no zip extractor available (looked for " &
    (when defined(windows): "powershell + unzip" else: "unzip + powershell") &
    ")")

proc powershellZipExtractScript*(archivePath, destination: string): string =
  ## The script the PowerShell zip extractor runs: the shared
  ## ``repro_core/powershell_zip`` loop without overwrite, because the
  ## destination is always a fresh staging directory.
  ##
  ## It reads the archive entry by entry with the .NET zip reader rather than
  ## through the ``Expand-Archive`` cmdlet. Windows PowerShell 5.1's
  ## ``Expand-Archive`` is a script cmdlet that writes a progress record for
  ## every entry. When the caller captures output, as ``execCmdEx`` does,
  ## those records are serialized onto the pipe. On a 4-vCPU CI VM that cost
  ## about 90 ms per entry. The 12,000-entry MinGW toolchain zip took about
  ## 40 minutes there, and the Go distribution zip took as long again;
  ## ``ZipFile.ExtractToDirectory`` took 199 seconds on the same archive, on
  ## the same machine, under the same load. The ``repro_core/powershell_zip``
  ## loop is no slower than that call: on the 5,249-file Nim 2.2.10 zip it
  ## took 3.6 s at the CI staging depth, against ``ExtractToDirectory``'s
  ## 6.3 s at a short destination, where that call could still succeed
  ## (Windows 11 x64, 2026-11-11). The reader
  ## also does not care about the file extension, so the copy of the archive
  ## to a temporary ``.zip`` that ``Expand-Archive`` required is gone too.
  ##
  ## The loop, rather than ``ZipFile.ExtractToDirectory``, is what lets every
  ## write go through the ``\\?\`` form: a host without the
  ## ``LongPathsEnabled`` policy (the Windows ARM64 CI runners) could not
  ## create the deepest member of the Nim 2.2.10 zip under a CI checkout. See
  ## ``repro_core/powershell_zip`` for the measurement.
  repro_core_powershell_zip.powershellZipExtractScript(archivePath,
    destination, overwrite = false)

proc zipExtractCommand*(extractor: tuple[exe: string; kind: string];
                        archivePath, destination: string): string =
  ## The command line that extracts a zip archive with `extractor`, as
  ## returned by `resolveZipExtractor`.
  case extractor.kind
  of "powershell":
    quoteShell(extractor.exe) &
      " -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command " &
      quoteShell(powershellZipExtractScript(archivePath, destination))
  of "unzip":
    quoteShell(extractor.exe) & " -q -o " & quoteShell(archivePath) &
      " -d " & quoteShell(destination)
  else:
    raise newException(ValueError,
      "unknown zip extractor kind: " & extractor.kind)

const
  # 7-Zip for the extractor dependency edge. MUST match the Windows x86_64
  # `tarball` of `package "7zip"` in `repro_dsl_stdlib/packages/pkg_7zip.nim`;
  # `t_sevenzip_bootstrap_matches_stdlib_catalog` checks that it does. The MSI,
  # not the `.exe` installer or a `.7z`, because `msiexec /a` unpacks it with
  # nothing but the OS: the extractor must not need an extractor.
  BootstrapSevenZipVersion = "26.01"
  BootstrapSevenZipWindowsMsiUrl =
    "https://github.com/ip7z/7zip/releases/download/26.01/7z2601-x64.msi"
  BootstrapSevenZipWindowsMsiSha256 =
    "a47ea8dcf8bc08e6de474cae77c828e031fa22cb528f6095defffebf11cd02f2"
  # zstd for the extractor dependency edge of `.tar.zst` and `.conda`
  # archives. MUST match the Windows entry of `package zstd` in
  # `repro_dsl_stdlib/packages/zstd.nim` (checked by
  # `t_sevenzip_bootstrap_matches_stdlib_catalog`). A zip, so the OS's own
  # PowerShell unpacks it: again, the extractor needs no extractor.
  BootstrapZstdVersion = "1.5.6"
  BootstrapZstdWindowsZipUrl =
    "https://github.com/facebook/zstd/releases/download/v1.5.6/zstd-v1.5.6-win64.zip"
  BootstrapZstdWindowsZipSha256 =
    "7b4eff6719990e38aca93a4844c2e86a1935090625c4611f7e89675e999c56cc"

proc bootstrapNixExtractor(attribute, executablePath: string):
    InterfaceNixProvisioning =
  ## The Nix arm of an extractor package on a POSIX host, pinned to the
  ## stdlib's canonical nixpkgs revision like every other bootstrap tool.
  let nixpkgsRef = "github:NixOS/nixpkgs/" & CanonicalNixpkgsRev
  InterfaceNixProvisioning(
    packageName: attribute,
    selector: "nixpkgs#" & attribute,
    executablePath: executablePath,
    nixpkgsRef: nixpkgsRef,
    nixpkgsRev: CanonicalNixpkgsRev,
    nixpkgsNarHash: CanonicalNixpkgsNarHash,
    packageId: "nixpkgs#" & attribute,
    lockIdentity: nixpkgsRef & "?narHash=" & CanonicalNixpkgsNarHash & "#" &
      attribute)

proc bootstrapSevenZipToolUse*(): InterfaceToolUse =
  ## The 7-Zip that extracts `.7z` and `.7z.exe` tool archives -- git for
  ## Windows and the bootstrap gcc among them. An ordinary provisioned
  ## package: `tarballProvisioningEdges` makes it a DEPENDENCY EDGE of every
  ## provisioning edge whose archive is a 7z (Dependency-Provisioning-In-
  ## Build-Graph.md section 4). On Windows it is the stdlib catalog's MSI; on
  ## POSIX, where no catalog tool ships as a 7z archive, it is Nix's `7zz`.
  result = InterfaceToolUse(
    rawConstraint: "7zip",
    packageSelector: "7zip@" & BootstrapSevenZipVersion,
    executableName: "7z")
  when defined(windows):
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "7zip",
        url: BootstrapSevenZipWindowsMsiUrl,
        sha256: BootstrapSevenZipWindowsMsiSha256,
        archiveType: "msi",
        executablePath: "Files/7-Zip/7z.exe",
        stripComponents: 0,
        packageId: "7zip@" & BootstrapSevenZipVersion,
        lockIdentity: "tarball:7zip@" & BootstrapSevenZipVersion &
          ":sha256:" & BootstrapSevenZipWindowsMsiSha256,
        cpu: "x86_64",
        os: "windows")]
  else:
    result.nixProvisioning = @[bootstrapNixExtractor("_7zz", "bin/7zz")]

proc bootstrapSevenZipStandaloneToolUse*(): InterfaceToolUse =
  ## The upstream standalone 7z decoder needs no Windows Installer service.
  ## It is the second pinned ALTERNATIVE of the 7-Zip extractor edge, taken
  ## when the MSI's administrative extraction fails (error 1601 on service
  ## accounts). Only 7z and 7z SFX payloads use it; ZIP/tar have other paths.
  const
    sha256 = "abcf64ae1cbafddb5395e4cdd3bdc7e3e0561d54a0c6380e3dd43bdbffe519a2"
    packageId = "7zr@" & BootstrapSevenZipVersion
  result = InterfaceToolUse(
    rawConstraint: "7zr",
    packageSelector: packageId,
    executableName: "7zr")
  when defined(windows):
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "7zr",
        url: "https://github.com/ip7z/7zip/releases/download/26.01/7zr.exe",
        sha256: sha256,
        archiveType: "raw",
        executablePath: "7zr.exe",
        stripComponents: 0,
        packageId: packageId,
        lockIdentity: "tarball:" & packageId & ":sha256:" & sha256,
        # The upstream x86 decoder runs under Windows' x64/ARM64 emulation.
        cpu: "any",
        os: "windows")]

proc bootstrapZstdToolUse*(): InterfaceToolUse =
  ## The zstd that decompresses `.tar.zst` (MSYS2) and `.conda` payloads, as
  ## a provisioned package and a dependency edge of the provisioning edge
  ## that needs it. Windows: the stdlib `zstd` package's upstream win64 zip.
  ## POSIX: the same package's Nix arm.
  result = InterfaceToolUse(
    rawConstraint: "zstd",
    packageSelector: "zstd@" & BootstrapZstdVersion,
    executableName: "zstd")
  when defined(windows):
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "zstd",
        url: BootstrapZstdWindowsZipUrl,
        sha256: BootstrapZstdWindowsZipSha256,
        archiveType: "zip",
        executablePath: "zstd.exe",
        stripComponents: 1,
        packageId: "zstd@" & BootstrapZstdVersion,
        lockIdentity: "tarball:zstd@" & BootstrapZstdVersion & ":sha256:" &
          BootstrapZstdWindowsZipSha256,
        cpu: "x86_64",
        os: "windows")]
  else:
    result.nixProvisioning = @[bootstrapNixExtractor("zstd", "bin/zstd")]

proc launcherToolRole(spec: LauncherEmitSpec): string =
  if spec.interpreter_package_id.len > 0: spec.interpreter_package_id
  elif spec.kind == lekPhar: "php"
  elif spec.kind == lekJar: "jdk"
  else: "bash"

proc installationToolRoles*(record: InterfaceTarballProvisioning): seq[string] =
  ## Tool requirements are declared before staging and realized by dependency
  ## edges. Store rows and the caller's PATH never select installer helpers.
  let detail = record.detail
  if detail.nested7z or detail.installMethod in
      ["installer-nsis", "installer-nsis-bundle"]:
    result.add(ExtractorRoleSevenZip)
  if detail.installMethod in ["installer-msi", "installer-nsis-bundle"] and
      not detail.msiAdminInstall:
    result.add("lessmsi")
  if detail.installMethod == "installer-nsis-bundle": result.add("wix3")
  if detail.installMethod == "installer-inno-setup": result.add("innounp")
  for encoded in detail.preInstall:
    case decodePreInstallAction(encoded).kind
    of piaExpand7z: result.add(ExtractorRoleSevenZip)
    of piaExpandDark, piaExpandMsi:
      if not detail.msiAdminInstall: result.add("lessmsi")
    of piaExpandInno: result.add("innounp")
    else: discard
  for encoded in detail.launcherEmit:
    result.add(launcherToolRole(decodeLauncherEmitSpec(encoded)))
  if declaresElfRelocation(record):
    result.add(ElfRelocationToolRole)
  if detail.elfRuntimePackage.len > 0:
    # Realized before this archive, like patchelf: the relocation names
    # files in its prefix, which must exist when the rewrite runs.
    result.add(elfRuntimeRole(detail.elfRuntimePackage))

proc extractorToolUses*(role: string): seq[InterfaceToolUse] =
  ## The provisioned package an extractor role is realized from, as a list
  ## of pinned ALTERNATIVES tried in order by one edge.
  case role
  of ExtractorRoleSevenZip:
    when defined(windows):
      @[bootstrapSevenZipToolUse(), bootstrapSevenZipStandaloneToolUse()]
    else:
      @[bootstrapSevenZipToolUse()]
  of ExtractorRoleZstd: @[bootstrapZstdToolUse()]
  else:
    # An ELF runtime role names the package after its prefix; every other
    # role is the package's own name.
    let package =
      if isElfRuntimeRole(role): role[ElfRuntimeRolePrefix.len .. ^1]
      else: role
    var helper = PackageDef(packageName: "archiveHelpers")
    helper.toolUses = @[PackageUseDef(rawConstraint: package,
      packageSelector: package, executableName: package)]
    let projected = toProjectInterface(helper, registeredPackages(),
      registeredProvisioningContributions())
    @[projected.toolUses[0]]

proc removeSingleTopLevelDir(destination: string) =
  ## When a zip / 7z archive ships its payload under a single top-
  ## level directory (the convention for nuwen.net's mingw, nim-
  ## lang.org's nim-X.Y.Z_x64.zip, capnproto's tools zip, etc.),
  ## flatten one level so the prefix root matches the layout the
  ## DSL's `executablePath` references. The `stripComponents = 1`
  ## tarball idiom maps onto this for non-tar archives.
  var children: seq[string] = @[]
  for kind, entry in walkDir(extendedPath(destination)):
    children.add(entry)
    if children.len > 1:
      break
  if children.len != 1:
    return
  let solo = children[0]
  if not dirExists(extendedPath(solo)):
    return
  for kind, entry in walkDir(extendedPath(solo)):
    let leaf = lastPathPart(entry)
    let target = destination / leaf
    moveFile(extendedPath(entry), extendedPath(target))
  removeDir(extendedPath(solo))

proc flattenStripComponents(destination: string; stripComponents: int) =
  ## Approximates tar's ``--strip-components=N`` for archive formats
  ## (zip, 7z) that have no native flag. v1 implements N=1, which
  ## covers every Windows tool archive in the M68 catalog (each ships
  ## its payload under a single top-level directory). N >= 2 raises
  ## so a caller's misuse is caught at realize time rather than
  ## silently producing the wrong prefix.
  if stripComponents <= 0:
    return
  if stripComponents == 1:
    removeSingleTopLevelDir(destination)
    return
  raise newException(ValueError,
    "tool-resolution failed: stripComponents=" & $stripComponents &
    " is not supported for non-tar archives; use stripComponents=1 or " &
    "rely on a tarball archiveType")

proc removeEmptyDirTree(dir: string) =
  ## Bottom-up: recurse into every child dir first, then if THIS dir
  ## has no remaining entries, remove it. Used by the rust-installer
  ## merge to clean up component dirs after their files have been
  ## moved to the merged prefix root. Tolerates stray files the
  ## upstream manifest didn't enumerate (the official installer logs
  ## but tolerates the same — see ``rust-installer/install.sh``).
  if not dirExists(extendedPath(dir)):
    return
  var childDirs: seq[string] = @[]
  for kind, entry in walkDir(extendedPath(dir)):
    if dirExists(extendedPath(entry)):
      childDirs.add(entry)
  for child in childDirs:
    removeEmptyDirTree(child)
  var hasEntries = false
  for kind, entry in walkDir(extendedPath(dir)):
    hasEntries = true
    break
  if not hasEntries:
    try:
      removeDir(extendedPath(dir))
    except OSError:
      discard

proc mergeRustInstallerComponents(destination: string) =
  ## Replays the upstream Rust standalone-distribution ``install.sh``
  ## merge step.
  ##
  ## The ``rust-<ver>-<triple>.tar.xz`` archive (and its sibling
  ## per-component archives) ships its payload as several sibling
  ## component directories under one root: ``cargo/``, ``rustc/``,
  ## ``rust-std-<triple>/``, ``clippy-preview/``,
  ## ``rustfmt-preview/``, ``rust-docs/``, ... Each component has its
  ## own ``bin/`` / ``lib/`` / ``share/`` subtree and a ``manifest.in``
  ## listing the files it owns. The official ``install.sh`` (a.k.a.
  ## ``rust-installer``) MERGES these components into a single flat
  ## prefix at install time so that ``<prefix>/bin/rustc.exe`` finds
  ## libstd at ``<prefix>/lib/rustlib/<triple>/lib/`` — exactly where
  ## rustc looks via ``<exe>/../lib/rustlib/...``. Without the merge
  ## ``cargo test --no-run`` fails with ``error[E0463]: can't find
  ## crate for `std`'' because the unmerged ``rustc/lib/rustlib/`` tree
  ## is empty (libstd lives under the sibling ``rust-std-<triple>/``).
  ##
  ## Detection is layout-driven (no schema flag needed): the merge
  ## runs IFF the extracted root carries the canonical
  ## ``rust-installer-version`` sentinel AND a ``components`` file
  ## (the manifest of component dirs upstream's installer reads). For
  ## any other archive shape the proc is a silent no-op.
  ##
  ## The merge itself walks each component's ``manifest.in``: ``dir:``
  ## entries create the destination dir, ``file:`` entries move the
  ## file from ``<root>/<component>/<rel>`` to ``<root>/<rel>``. Empty
  ## component dirs are removed afterwards. The component-internal
  ## ``manifest.in`` files are deleted as part of the merge (they
  ## belong to the component, not the merged prefix).
  let versionMarker = destination / "rust-installer-version"
  let componentsFile = destination / "components"
  if not fileExists(extendedPath(versionMarker)):
    return
  if not fileExists(extendedPath(componentsFile)):
    return

  let componentsRaw = readFile(extendedPath(componentsFile))
  for componentRaw in componentsRaw.splitLines:
    let component = componentRaw.strip()
    if component.len == 0:
      continue
    # Defence-in-depth: refuse path-traversal in the components file.
    let normalizedComponent = component.replace('\\', '/')
    if normalizedComponent.contains("/") or normalizedComponent == ".." or
        normalizedComponent == ".":
      raise newException(OSError,
        "tool-resolution failed: rust-installer components file lists " &
        "invalid component name: " & component)
    # Documentation components are DROPPED rather than merged.
    #
    # `rust-docs` and `rust-docs-json-preview` are 630 MB of the ~1.6 GB
    # distribution, and a tool prefix exists to compile code: nothing
    # resolves a doc page out of `<prefix>/share/doc` at build time. Carrying
    # them cost real things rather than mere disk — `rustc`, `cargo`,
    # `clippy` and `rustfmt` each merge their own copy of the same archive,
    # so one Rust toolchain spent ~2.5 GB of store on documentation, and the
    # resulting 1.69 GB prefix exceeded the binary cache's 1 GiB request-body
    # limit, which made the single most valuable package in the catalog the
    # one that could not be published or substituted.
    #
    # Dropped at the MERGE rather than at extraction because the archive is
    # shared: the same download serves every one of those four packages, and
    # the component layout is what says which files are documentation.
    if component == "rust-docs" or component.startsWith("rust-docs-"):
      removeDir(extendedPath(destination / component))
      continue
    let componentDir = destination / component
    if not dirExists(extendedPath(componentDir)):
      continue
    let manifestPath = componentDir / "manifest.in"
    if not fileExists(extendedPath(manifestPath)):
      continue
    let manifestRaw = readFile(extendedPath(manifestPath))
    for entryRaw in manifestRaw.splitLines:
      let entry = entryRaw.strip()
      if entry.len == 0:
        continue
      var kind, relRaw: string
      let colonIdx = entry.find(':')
      if colonIdx <= 0:
        continue
      kind = entry[0 ..< colonIdx]
      relRaw = entry[colonIdx + 1 .. ^1]
      let rel = relRaw.replace('\\', '/').strip()
      if rel.len == 0:
        continue
      # Reject path-traversal: same rules as validateTarEntries.
      if rel.startsWith("/") or rel == ".." or rel.startsWith("../") or
          rel.contains("/../") or rel.endsWith("/.."):
        raise newException(OSError,
          "tool-resolution failed: rust-installer manifest entry " &
          "escapes the prefix: " & entry & " (component " & component & ")")
      case kind
      of "dir":
        createDir(extendedPath(destination / rel))
      of "file":
        let source = componentDir / rel
        let target = destination / rel
        if not fileExists(extendedPath(source)):
          # Source missing — either already merged by an earlier
          # invocation, or the manifest disagrees with the archive
          # contents. Skip silently; the post-extract executable-
          # presence check downstream catches the catastrophic case
          # (the declared executablePath not landing in the prefix).
          continue
        if fileExists(extendedPath(target)):
          # Earlier component already produced this file. Rust's
          # components do not overlap on real entries — the only
          # collisions are top-level metadata files (LICENSE-*,
          # README.md, version, ...) which the installer dedupes by
          # keeping the first writer. Skip the duplicate to match
          # that behaviour.
          removeFile(extendedPath(source))
          continue
        createDir(extendedPath(parentDir(target)))
        moveFile(extendedPath(source), extendedPath(target))
      else:
        # ``link:`` / unknown kinds: Rust's installer treats these as
        # post-install hooks the extracted prefix doesn't need (the
        # rust-installer source's only other kind is ``dir`` and
        # ``file`` on the platforms we ship). Ignore.
        discard
    # Delete the component's own manifest + any now-empty subtree.
    try:
      removeFile(extendedPath(manifestPath))
    except OSError:
      discard
    # Remove empty leftover directories under the component dir.
    # walkDir + bottom-up rmdir keeps this resilient to stray files
    # the manifest didn't enumerate (rare; the upstream installer
    # logs but tolerates the same).
    removeEmptyDirTree(componentDir)

  # The merged prefix no longer needs the installer metadata files.
  # Keep them (they document provenance) but strip the now-redundant
  # ``install.sh`` to discourage operators from invoking a second
  # merge inside our already-merged layout.
  let installSh = destination / "install.sh"
  if fileExists(extendedPath(installSh)):
    try: removeFile(extendedPath(installSh))
    except OSError: discard

proc extractTarballArchive*(archivePath, destination, archiveType: string;
                           stripComponents: int;
                           declaredExecutablePath = "";
                           tools = ExtractorTools()) =
  ## `tools` are the extractors this archive needs (`extractorRolesFor`),
  ## realized by the provisioning edge's DEPENDENCY EDGES. An archive whose
  ## extractor is absent from `tools` is refused; nothing here searches PATH
  ## for one (Dependency-Provisioning-In-Build-Graph.md section 4).
  validateTarEntries(archivePath, archiveType)
  createDir(extendedPath(destination))
  let lowerType = archiveType.toLowerAscii()
  case lowerType
  of "tar.gz", "tgz", "tar.xz", "txz", "tar.bz2", "tbz", "tbz2", "tar":
    # N48: BOTH operands carry a Windows defect here and BOTH are fixed, for
    # the reasons measured in builtin_adapter's W16 block comment.
    #
    #   * ``destination`` is a store prefix — an absolute Windows path whose
    #     backslashes GNU tar UNQUOTES, because ``--unquote`` is its default.
    #     A leaf beginning ``a b f n r t v`` made tar raise with zero files
    #     extracted; a leaf beginning ``\0`` made tar chdir to the PARENT,
    #     extract the whole tree there and EXIT 0 — a tool installed outside
    #     its own prefix with a success verdict, and no error to notice.
    #   * ``archivePath`` is the downloaded tarball's absolute path, and GNU
    #     tar reads a ``-f`` operand whose first ``:`` precedes any ``/`` as a
    #     remote ``host:path``, so ``M:\…`` and ``M:/…`` alike died with
    #     "Cannot connect to M: resolve failed" before opening anything.
    #
    # ``tarOperand`` removes the unquoting trigger and ``--force-local``
    # answers the ``host:path`` misreading, in an attempt that is ALLOWED TO
    # FAIL so a bsdtar host still reaches its own shape. Measured, so the
    # attribution is not guessed: on GNU tar 1.35 the unquoting reaches ``-C``
    # and NOT ``-f``, so ``tarOperand`` is load-bearing on the destination and
    # defence in depth on the archive, while ``--force-local`` is the reverse.
    # Both operands go through both anyway — see
    # ``repro_core/paths.tarOperand`` for the table.
    var tailArgs =
      case lowerType
      of "tar.gz", "tgz":
        @["-xzf", tarOperand(archivePath), "-C", tarOperand(destination)]
      of "tar.xz", "txz":
        @["-xJf", tarOperand(archivePath), "-C", tarOperand(destination)]
      of "tar.bz2", "tbz", "tbz2":
        @["-xjf", tarOperand(archivePath), "-C", tarOperand(destination)]
      else: # "tar"
        @["-xf", tarOperand(archivePath), "-C", tarOperand(destination)]
    if stripComponents > 0:
      tailArgs.add("--strip-components=" & $stripComponents)
    let tarExe = requireHostTar()
    requireTarDecompressor(tarExe, archivePath, archiveType)
    let res = runTarTwice(tarExe, ["--force-local"], tailArgs,
      proc(command: string): tuple[output: string, exitCode: int] =
        execCmdExCloseOnce(command))
    if res.exitCode != 0:
      raise newException(OSError,
        "tool-resolution failed: tar extraction failed for " & archivePath &
        " using " & tarExe &
        (if res.attempts.len > 0: res.attempts else: "\n" & res.output))
    mergeRustInstallerComponents(destination)
  of "zip":
    let res = execCmdExCloseOnce(zipExtractCommand(resolveZipExtractor(),
      archivePath, destination))
    if res.exitCode != 0:
      raise newException(OSError,
        "tool-resolution failed: zip extraction failed for " & archivePath &
        "\n" & res.output)
    flattenStripComponents(destination, stripComponents)
  of "conda":
    # conda-forge's package format: a ZIP envelope carrying exactly two
    # zstd-compressed tars — ``info-<name>.tar.zst`` (metadata, discarded) and
    # ``pkg-<name>.tar.zst`` (the payload). Binaries land under
    # ``Library/bin`` inside the payload on Windows.
    #
    # It exists as an archiveType because for some libraries it is the only
    # redistributable upstream form. clingo is the motivating case: potassco
    # publishes source tarballs only, and the PyPI wheel statically links the C
    # library into a ``.pyd``, so conda-forge is the sole source of a standalone
    # ``clingo.dll``. Before this, the only way to provision it on Windows was
    # an out-of-band PowerShell script.
    #
    # Nothing new is needed to unpack either layer — the ZIP arm above and the
    # host tar both already exist — so the arm composes them rather than adding
    # an extractor. The outer layer recurses through this same proc so the ZIP
    # extractor discovery (PowerShell / unzip) stays in one place.
    #
    # The inner payload is a ``.tar.zst``, so a conda archive takes the same
    # zstd dependency edge that arm does (``extractorRolesFor``) and recurses
    # into it. This used to probe for a tar that "speaks zstd" -- System32's
    # bsdtar, then ``bsdtar`` / ``tar`` on PATH -- and fall back to a ``zstd``
    # and ``tar`` from PATH: three ambient lookups in a provisioning step.
    let staging = destination & ".conda-staging"
    removeDir(extendedPath(staging))
    createDir(extendedPath(staging))
    try:
      extractTarballArchive(archivePath, staging, "zip", 0, tools = tools)
      # N48: the walk is EXTENDED-LENGTH (``\?\…``) because that is what
      # opens reliably from Nim, but the result is a CHILD PROCESS OPERAND and
      # the ``\?\`` prefix does not survive one (MSYS2's zstd.exe answered
      # ``can't stat \?M:mdevreprobuild…``). ``relative = true`` keeps the
      # extended path on the Nim side of the boundary and hands the child an
      # ordinary one.
      var payload = ""
      for kind, entry in walkDir(extendedPath(staging), relative = true):
        if kind != pcFile: continue
        let leaf = entry.extractFilename.toLowerAscii()
        if leaf.startsWith("pkg-") and leaf.endsWith(".tar.zst"):
          payload = staging / entry
          break
      if payload.len == 0:
        raise newException(OSError,
          "tool-resolution failed: no pkg-*.tar.zst payload inside conda " &
          "archive " & archivePath &
          " (expected the conda-forge two-member envelope)")
      extractTarballArchive(payload, destination, "tar.zst", 0, tools = tools)
    finally:
      removeDir(extendedPath(staging))
    flattenStripComponents(destination, stripComponents)
  of "tar.zst", "tzst", "pkg.tar.zst":
    # MSYS2 distributes its packages as ``<name>-<version>.pkg.tar.zst``, and
    # nothing else in this catalog needed that format until a project asked
    # for tmux — which has no native Windows build and runs on the MSYS2
    # POSIX layer, so the MSYS2 package IS the upstream artifact.
    #
    # Decompress then untar, in two steps, rather than asking tar to do both:
    # GNU tar shells out to a separate zstd and dies with "zstd: Cannot exec"
    # when it is absent, while bsdtar links libzstd and handles it directly.
    # Probing for which one is present is what the conda arm below does,
    # because it has a second reason to care; here the two-step form works
    # against either tar and is the shape the other ``.tar.zst`` call sites
    # in this tree already use.
    #
    # The zstd is the provisioned package the provisioning edge's zstd
    # dependency edge realized -- never one found on PATH.
    let zstdExe = tools.zstd
    if zstdExe.len == 0:
      raise missingExtractor(ExtractorRoleZstd, archivePath)
    let staging = destination & ".zst-staging"
    removeDir(extendedPath(staging))
    createDir(extendedPath(staging))
    try:
      let payloadTar = staging / "payload.tar"
      # A provisioned executable named by absolute path: a controlled
      # execution, so `execCmdEx`, not the ambient-execution hatch.
      let zstdRes = execCmdExCloseOnce(shellCommand(
        @[zstdExe, "-d", "-f", "-q", "-o", payloadTar, archivePath]))
      if zstdRes.exitCode != 0:
        raise newException(OSError,
          "tool-resolution failed: decompressing " & archivePath & " with " &
          zstdExe & " exited " & $zstdRes.exitCode & "\n" & zstdRes.output)
      # Recurse rather than re-implement: the plain-tar arm already owns the
      # tar discovery, the ``--force-local`` retry for Windows drive letters,
      # and the strip handling.
      extractTarballArchive(payloadTar, destination, "tar", stripComponents,
        declaredExecutablePath, tools)
    finally:
      removeDir(extendedPath(staging))
  of "7z", "7z.exe", "7z-sfx":
    # The 7-Zip is the provisioned package the provisioning edge's 7-Zip
    # dependency edge realized -- never one found on PATH.
    let sevenZipExe = tools.sevenZip
    if sevenZipExe.len == 0:
      raise missingExtractor(ExtractorRoleSevenZip, archivePath)
    # `x` = extract with full paths preserved.
    # `-o<dir>` = output directory (NO space between -o and the path).
    # `-y` = assume yes for all prompts (overwrites).
    # `-bsp0` = no progress output on stdout.
    # `-bso0` = no standard output (only errors go to stderr).
    # 7z transparently recognises `.7z.exe` SFX envelopes; same call.
    let command = quoteShell(sevenZipExe) & " x " &
      quoteShell("-o" & destination) & " " & quoteShell(archivePath) &
      " -y -bsp0 -bso0"
    let res = execCmdExCloseOnce(command)
    if res.exitCode != 0:
      raise newException(OSError,
        "tool-resolution failed: 7z extraction failed for " & archivePath &
        "\n" & res.output)
    flattenStripComponents(destination, stripComponents)
  of "msi":
    # A Windows Installer database, extracted by an ADMINISTRATIVE INSTALL
    # rather than by an archive tool.
    #
    # `msiexec /a <msi> /qn TARGETDIR=<dir>` lays the payload out at its
    # logical install hierarchy and needs no elevation: it writes files and
    # nothing else. That is the distinction that makes an MSI packageable at
    # all — a normal `/i` install registers services, writes the registry
    # and may load a driver, none of which belongs in a content-addressed
    # prefix.
    #
    # What it CANNOT do is the other half of some MSIs. WinFsp is the
    # motivating case: the administrative install yields the headers, the
    # import libraries and the user-mode tools — everything needed to BUILD
    # against it — while the kernel-mode filesystem driver still requires
    # the signed machine-wide install. A package covers the first half and
    # must declare the second as a requirement rather than pretend to it.
    when not defined(windows):
      raise newException(OSError,
        "tool-resolution failed: archiveType=msi needs msiexec, which " &
        "exists only on Windows; this archive cannot be realized on " &
        "this host")
    else:
      createDir(extendedPath(destination))
      # msiexec parses its own command line and wants native separators; it
      # also refuses a relative TARGETDIR.
      let nativeArchive = absolutePath(archivePath).replace('/', '\\')
      let nativeDest = absolutePath(destination).replace('/', '\\')
      # By absolute path under System32: msiexec is one of the tools
      # provisioning takes from the OS (section 4.1 of
      # Dependency-Provisioning-In-Build-Graph.md).
      let msiexec = requireWindowsSystemTool("msiexec.exe",
        "extracting an MSI archive")
      let res = execCmdEx(quoteShell(msiexec) & " /a " &
        quoteShell(nativeArchive) &
        " /qn TARGETDIR=" & quoteShell(nativeDest))
      if res.exitCode != 0:
        raise newException(OSError,
          "tool-resolution failed: msiexec /a exited " & $res.exitCode &
          " for " & archivePath & "\n" & res.output)
      # An administrative install copies the .msi itself beside the payload.
      # Dropping it keeps the prefix to the files a consumer asked for, and
      # keeps the realized bytes from carrying a second copy of an archive
      # the store already holds.
      let strayMsi = destination / extractFilename(archivePath)
      if fileExists(extendedPath(strayMsi)):
        removeFile(extendedPath(strayMsi))
      flattenStripComponents(destination, stripComponents)
  of "raw":
    # `raw` payloads are the executable themselves (e.g. iden3/circom's
    # `circom-windows-amd64.exe` or argotorg/solidity's `solc-windows.exe`).
    # The `executablePath` declared by the package definition is the
    # relative path inside the prefix; copy the downloaded archive into
    # place under that name. `stripComponents` is meaningless here.
    if declaredExecutablePath.len == 0:
      raise newException(ValueError,
        "tool-resolution failed: archiveType=raw extraction requires the " &
        "caller to supply executablePath as the destination filename")
    let normalized = declaredExecutablePath.replace('\\', '/')
    if normalized.startsWith("/") or normalized == ".." or
        normalized.startsWith("../") or normalized.contains("/../") or
        normalized.endsWith("/.."):
      raise newException(ValueError,
        "tool-resolution failed: unsafe raw executablePath: " &
        declaredExecutablePath)
    let target = destination / declaredExecutablePath
    createDir(extendedPath(parentDir(target)))
    copyFile(extendedPath(archivePath), extendedPath(target))
    when not defined(windows):
      # Linux / macOS direct-download solc/circom binaries are shipped
      # without an executable bit on the GitHub release asset; restore
      # 0o755 so they can be exec'd from the prefix.
      setFilePermissions(extendedPath(target),
        {fpUserExec, fpUserRead, fpUserWrite,
         fpGroupExec, fpGroupRead,
         fpOthersExec, fpOthersRead})
  else:
    raise newException(ValueError,
      "tool-resolution failed: unsupported tarball archiveType " & archiveType)

proc tarballReceiptPath(prefix: string): string =
  prefix / ".reprobuild-tarball-receipt.json"

proc planHoldsApplication(plan: TarballAcquisitionPlan): bool =
  ## Whether the prefix this plan realizes holds a macOS application: an
  ## ``app-bundle`` record or an installer application, on a macOS host.
  ## ``archiveInstallerFeatures`` is broader (any record with an extract
  ## path, installer arguments or launchers), so it only pre-selects.
  when defined(macosx):
    if archiveInstallerFeatures(plan.record).len == 0:
      return false
    let resolution = archiveRealizationOf(plan.packageSelector, plan.record)
    resolution.installMethod == imAppBundle or isMacosInstallerApp(resolution)
  else:
    discard plan
    false

proc writeTarballReceipt(prefix: string; plan: TarballAcquisitionPlan;
                         selectedUrl: string) =
  let receipt = %*{
    "installMethod": "tarball",
    "digestAlgorithm": plan.digestAlgorithm,
    "digestValue": plan.digestValue,
    "packageSelector": plan.packageSelector,
    "packageId": plan.packageId,
    "url": plan.url,
    "mirrors": plan.mirrors,
    "selectedUrl": selectedUrl,
    "sha256": plan.sha256,
    "archiveType": plan.archiveType,
    "stripComponents": plan.stripComponents,
    "prunePaths": plan.declaredPrunePaths,
    "executableAlias": plan.declaredExecutableAlias,
    "declaredExecutablePath": plan.declaredExecutablePath,
    "lockIdentity": plan.lockIdentity,
    # The prefix itself. This receipt is sealed into the prefix and published
    # with it, so it must not record the absolute path it was written at:
    # that is the staging directory, which exists only on the realizing host
    # and only until the prefix is moved into place.
    "realizationBoundary": ".",
    # Whether realization changed the archive's bytes beyond the alias,
    # launcher and prunes (an ELF relocation, installer steps, extra
    # aliases: ``installationIdentity``). A sibling-prefix clone must not
    # copy such a prefix into a view that declares none of it.
    "installationDeclared": installationIdentity(plan).len > 0
  }
  if planHoldsApplication(plan):
    # What the application in this prefix must be: the cached-prefix check
    # and the publish guard compare the bundle against it, so a prefix whose
    # updater rewrote the bundle is told apart from the one the record pins.
    let resolution = archiveRealizationOf(plan.packageSelector, plan.record)
    let expectation = appBundleExpectationOf(resolution)
    receipt["appBundle"] = %*{
      "item": appPlacedItem(resolution).item,
      "bundleId": expectation.bundleId,
      "version": expectation.version,
      "teamId": expectation.teamId}
  writeFile(extendedPath(tarballReceiptPath(prefix)), receipt.pretty())

proc selectedUrlFromReceipt(prefix: string): string =
  let path = tarballReceiptPath(prefix)
  if not fileExists(extendedPath(path)):
    return "existing"
  try:
    result = parseFile(path){"selectedUrl"}.getStr("existing")
  except CatchableError:
    result = "existing"

proc tarballPrefixLayoutMismatch(prefix: string;
                                 plan: TarballAcquisitionPlan): string =
  ## Why the existing ``prefix`` was NOT realized with ``plan``'s alias and
  ## prune list, from the receipt realize sealed into it; "" when it was, or
  ## when the receipt does not say. A receipt records ``prunePaths`` since
  ## pruning exists and ``executableAlias`` since the prefix key binds it
  ## (``tarballPrefixLayoutParts``), so an older engine's prefix left
  ## where a plan without a prune now resolves is refused rather than served
  ## with files missing. A receipt without the ``executableAlias`` key is
  ## not evidence either way and is accepted (its only possible difference
  ## is an extra copy of the declared executable under another name).
  let path = tarballReceiptPath(prefix)
  if not fileExists(extendedPath(path)):
    return ""
  var receipt: JsonNode
  try:
    receipt = parseFile(path)
  except CatchableError:
    return ""
  if receipt.kind != JObject:
    return ""
  if receipt.hasKey("prunePaths"):
    var recorded: seq[string] = @[]
    for item in receipt["prunePaths"].getElems():
      recorded.add(item.getStr())
    if recorded != plan.declaredPrunePaths:
      return "prunePaths [" & recorded.join(", ") & "] (the plan declares [" &
        plan.declaredPrunePaths.join(", ") & "])"
  if receipt.hasKey("executableAlias"):
    let recorded = receipt["executableAlias"].getStr()
    if recorded != plan.declaredExecutableAlias:
      return "executableAlias \"" & recorded & "\" (the plan declares \"" &
        plan.declaredExecutableAlias & "\")"
  ""

proc flushStoreDiagnostics() =
  ## Push a store diagnostic out of the buffer immediately.
  ##
  ## These lines report steps that take minutes — a multi-gigabyte download,
  ## a cache substitution, a publish — and they are the only account of what
  ## a long-running realize is doing. stderr is block-buffered whenever it is
  ## a pipe or a file rather than a console, so without this they accumulate
  ## and arrive all at once at exit, or not at all if the realize is
  ## interrupted. An operator watching a slow realize needs them as they
  ## happen, which is the entire reason they are written.
  try:
    flushFile(stderr)
  except IOError, OSError:
    discard

proc closureManifestPath(plan: TarballAcquisitionPlan): string =
  if plan.declaredClosureManifest.len == 0:
    return ""
  if plan.declaredClosureManifest.isAbsolute:
    return plan.declaredClosureManifest
  if plan.closureManifestRoot.len == 0:
    return plan.declaredClosureManifest
  plan.closureManifestRoot / plan.declaredClosureManifest

proc resolvedClosureManifest*(plan: TarballAcquisitionPlan): string =
  ## The closure manifest the in-process realize of ``plan`` would open, as
  ## an absolute path; empty when the record declares none.
  ##
  ## For a caller that hands the plan to another process — the store daemon
  ## client — whose working directory, and whose idea of the declaring file,
  ## differ from this one's. A relative manifest resolves against the
  ## declaring file's directory, and failing that against THIS process's
  ## working directory, exactly as ``closureManifestPath`` is opened here.
  ## The cache key is the manifest's content, not its path, so sending the
  ## absolute path does not move the prefix.
  let path = closureManifestPath(plan)
  if path.len == 0 or path.isAbsolute: path
  else: absolutePath(path)

proc closureEntries(plan: TarballAcquisitionPlan): seq[ClosureEntry] =
  ## The archives the record's closure unpacks, validated: the entries
  ## INLINED in the record when it has them (a record from a published
  ## artifact, whose consumer has no manifest file), else the manifest file
  ## it names. Inlined entries win and the file is never opened, so a
  ## consumer without the catalog checkout realizes the same prefix the
  ## publisher's checkout would.
  ##
  ## Inlined entries are re-validated through the grammar rather than
  ## trusted: an artifact is read from a clone another party committed, and a
  ## destination reaching outside the prefix must be refused here, before any
  ## download, as it would be in a file.
  if plan.record.closureEntries.len > 0:
    return parseClosureManifestText(
      plan.record.closureEntries.mapIt(canonicalClosureLine(it)).join("\n"),
      "inlined closure entries of " & plan.packageSelector)
  let path = closureManifestPath(plan)
  if not fileExists(extendedPath(path)):
    raise newException(OSError,
      "tool-resolution failed: closure manifest not found: " & path)
  parseClosureManifestText(readFile(extendedPath(path)), path)

proc hasClosure(plan: TarballAcquisitionPlan): bool =
  plan.declaredClosureManifest.len > 0 or plan.record.closureEntries.len > 0

proc closureManifestDigest(plan: TarballAcquisitionPlan): string =
  ## The manifest's CONTENT, canonicalised, as the cache-key contribution.
  ##
  ## Its path is a local detail — two checkouts hold it at different
  ## absolute paths and realize the same prefix — so keying on the path
  ## would split the cache for no reason. Keying on the parsed entries
  ## rather than the raw bytes means a comment or a reordering does not
  ## move the key either, which is what lets the generator reformat.
  var canonical: seq[string] = @[]
  for entry in closureEntries(plan):
    canonical.add(canonicalClosureLine(entry))
  canonical.sort()
  $blake3.digest(canonical.join("\n"))

proc placeClosureEntry(plan: TarballAcquisitionPlan; entry: ClosureEntry;
                       destination, storeRoot: string;
                       tools: ExtractorTools)

proc overlayClosureArchive(archive, root: string; entry: ClosureEntry;
                           storeRoot: string; tools: ExtractorTools) =
  ## Unpack ``archive`` into a scratch directory beside the store's
  ## temporaries, then merge it into ``root`` (``isClosureRootOverlay``): a
  ## shared directory merges, a file ``root`` already has is refused naming
  ## the entry and the file, and a ``tar.zst`` entry's top-level pacman
  ## metadata is not placed.
  # A fresh directory per call: two edges of one process (concurrent
  # provisioning) may overlay the same pinned entry at once, and a name
  # derived from the entry and the process alone would let one delete the
  # other's half-merged scratch.
  createDir(extendedPath(storeRoot / "tmp"))
  let scratch = createTempDir("overlay-" & entry.sha256[0 .. 15] & "-", "",
    storeRoot / "tmp")
  try:
    extractTarballArchive(archive, scratch, entry.archiveType,
      entry.stripComponents, "", tools)
    if entry.archiveType == "tar.zst":
      for name in PacmanPackageMetadata:
        if fileExists(extendedPath(scratch / name)):
          removeFile(extendedPath(scratch / name))
    var pending = @[""]
    while pending.len > 0:
      let relative = pending.pop()
      let source = if relative.len == 0: scratch else: scratch / relative
      for kind, path in walkDir(extendedPath(source)):
        let name = lastPathPart(path)
        let rel = if relative.len == 0: name else: relative / name
        let target = root / rel
        if kind == pcDir:
          if fileExists(extendedPath(target)) or
              symlinkExists(extendedPath(target)):
            raise newException(OSError, "tool-resolution failed: the " &
              "closure entry " & entry.url & " has a directory " & rel &
              " where the prefix already has a file")
          createDir(extendedPath(target))
          pending.add(rel)
        else:
          if fileExists(extendedPath(target)) or
              dirExists(extendedPath(target)) or
              symlinkExists(extendedPath(target)):
            raise newException(OSError, "tool-resolution failed: the " &
              "closure entry " & entry.url & " would replace " & rel &
              ", which the prefix already has; root-overlay entries never " &
              "replace each other's files")
          createDir(extendedPath(parentDir(target)))
          moveFile(extendedPath(path), extendedPath(target))
  finally:
    if dirExists(extendedPath(scratch)):
      try: removeDir(extendedPath(scratch))
      except CatchableError: discard

proc unpackClosure(plan: TarballAcquisitionPlan;
                   destination, storeRoot: string;
                   tools: ExtractorTools) =
  ## Unpack every archive the manifest names into its declared subdirectory.
  ##
  ## Runs against the STAGING prefix, before anything is sealed, so a
  ## closure that fails half way leaves nothing under the store path — the
  ## same rule pruning follows.
  ##
  ## Each entry goes through ``verifiedDownload``, so every archive is
  ## checksum-verified and shares the store's download cache with every
  ## other consumer of the same bytes. That is the whole reason this is a
  ## manifest of pinned archives rather than a call to a package manager:
  ## the fetch is content-addressed, cached, and offline after the first
  ## time, and nothing resolves a version range at build time.
  if not hasClosure(plan):
    return
  for entry in closureEntries(plan):
    placeClosureEntry(plan, entry, destination, storeRoot, tools)

proc placeClosureEntry(plan: TarballAcquisitionPlan; entry: ClosureEntry;
                       destination, storeRoot: string;
                       tools: ExtractorTools) =
  ## Fetch one closure entry through ``verifiedDownload`` (checksum-verified,
  ## sharing the store's download cache) and lay it down under
  ## ``destination``: unpacked into the entry's directory, or, for a
  ## ``file`` entry, copied to the entry's path as the file itself.
  block:
    var entryPlan = plan
    entryPlan.url = entry.url
    entryPlan.mirrors = @[]
    entryPlan.sha256 = entry.sha256
    entryPlan.digestAlgorithm = "sha256"
    entryPlan.digestValue = entry.sha256
    entryPlan.archiveType = entry.archiveType
    entryPlan.stripComponents = entry.stripComponents
    entryPlan.declaredClosureManifest = ""
    entryPlan.record.closureEntries = @[]
    let downloaded = verifiedDownload(entryPlan, storeRoot)
    if isClosureRootOverlay(entry):
      overlayClosureArchive(downloaded.path, destination, entry,
        storeRoot, tools)
      return
    let target = destination / entry.path
    createDir(extendedPath(parentDir(target)))
    if dirExists(extendedPath(target)):
      removeDir(extendedPath(target))
    if entry.archiveType == ClosureFileKind:
      # The verified bytes themselves, under the entry's own name.
      copyFile(extendedPath(downloaded.path), extendedPath(target))
    else:
      extractTarballArchive(downloaded.path, target, entryPlan.archiveType,
        entryPlan.stripComponents, "", tools)

proc toolCacheIdentity(plan: TarballAcquisitionPlan;
                       packageName, version: string;
                       prefix: string): CacheEntryIdentity =
  ## The shared-cache identity of a realized tool prefix.
  ##
  ## Keyed on the things that actually determine the prefix's bytes: the
  ## package, its version, the host platform, and — as options — the upstream
  ## artifact digest plus the declared layout (executable path, alias, strip
  ## depth, archive type). Two hosts that would download the same archive and
  ## unpack it the same way derive the same key, which is the whole point;
  ## change any of them and the key moves, so a prefix is never served for a
  ## layout it was not built with.
  ##
  ## The URL is deliberately NOT part of the key. A mirror serving identical
  ## bytes should hit the same entry — the digest is the identity, the URL is
  ## only where it was fetched from.
  let localPlatform = detectLocalPlatform("")
  let platform = bcTypes.PlatformTriple(
    cpu: localPlatform.cpu,
    os: localPlatform.os,
    abi: "",
    libcVariant: "",
    microarch: "")
  let toolchain = bcTypes.ToolchainIdentity(name: "tarball-realize")
  result = newCacheEntryIdentity(packageName, version, platform, toolchain,
    "repro-tool-profiles-v1")
  result.addOption(archiveDigestAlgorithm(plan), archiveDigestValue(plan))
  if installationIdentity(plan).len > 0:
    result.addOption("installation", installationIdentity(plan))
  result.addOption("archiveType", plan.archiveType)
  result.addOption("executablePath", plan.declaredExecutablePath)
  result.addOption("executableAlias", plan.declaredExecutableAlias)
  # Pruning changes the prefix's bytes, so it must change its key. A host
  # that prunes nothing and a host that drops a 671 MB GUI produce different
  # realizations of the same archive and must not serve each other.
  #
  # Recorded only when non-empty, so introducing the field does not move
  # the key of every package that prunes nothing. An unconditional option
  # would have invalidated every entry already in the shared cache the day
  # this landed, for packages whose bytes did not change at all.
  if plan.declaredPrunePaths.len > 0:
    result.addOption("prunePaths", plan.declaredPrunePaths.join("\n"))
  # A launcher WRITES FILES into the prefix, so it changes the bytes and has
  # to change the key — the same argument as pruning, in the other
  # direction. Conditional for the same reason too: recording it
  # unconditionally would move the key of every package that has no
  # launcher, invalidating shared-cache entries whose content did not change.
  if plan.declaredLauncher.len > 0:
    result.addOption("launcher", plan.declaredLauncher)
  # The closure's archives ARE the prefix's bytes, as much as the root
  # archive is. Two hosts resolving the same package against different
  # manifests hold different trees and must not serve each other, so the
  # manifest's CONTENT — not its path, which is a local detail — keys the
  # entry. Conditional like the others, so a package with no closure keeps
  # the key it already had.
  if hasClosure(plan):
    result.addOption("closure", closureManifestDigest(plan))
  # A post-extraction step is one more declared change to the bytes: its
  # kind and contract, its manifest, configuration, pinned input files,
  # prunes and rewrites, and the normalisation contract all key the entry,
  # and so does every tool it ran with, by that tool's own complete key.
  # Conditional, so a package with no step keeps the key it already had.
  #
  # The tools' keys are an OPTION, not the entry's ``depClosure``: the cache
  # protocol treats ``depClosure`` as the entries a consumer must substitute
  # together with this one (its runtime references), and a prefix does not
  # need the compiler that built it at run time. Listing the compiler there
  # would make every consumer fetch it, and would make an entry built with a
  # compiler from the Nix store unsubstitutable, since no cache entry exists
  # under that key.
  #
  # A step that ran with a tool whose identity is incomplete produces a
  # prefix whose identity is incomplete too: the reserved pending option
  # makes every substitute and every publish refuse it, while the prefix is
  # still realized and used on this host.
  if hasPostExtractStep(plan.postExtract):
    for option in postExtractStepIdentityOptions(plan.postExtract):
      result.addOption(option.name, option.value)
    result.addOption("buildInputs", buildInputKeys(plan.stepInputs))
    var incomplete = incompleteReasons(plan.stepInputs)
    # Every tool the step declares must have been resolved to an identity
    # by the edge executor. One that was not would simply be absent from
    # ``buildInputs``, and the key would then claim a complete identity for
    # bytes built with a tool it does not name; so a missing one makes the
    # identity incomplete rather than silently smaller.
    for dependency in plan.postExtract.dependencies:
      var resolved = false
      for input in plan.stepInputs:
        if input.role == dependency.packageSelector:
          resolved = true
          break
      if not resolved:
        incomplete.add(dependency.packageSelector &
          " has no resolved identity")
    if incomplete.len > 0:
      result.addOption(PendingCacheIdentityOptionKey,
        "the post-extraction step ran with inputs whose identity is " &
        "incomplete: " & incomplete.join("; "))
  result.addOption("stripComponents", $plan.stripComponents)
  # An ELF relocation writes the realized prefix's ABSOLUTE path into every
  # rewritten program (its ``PT_INTERP``) and shared object (its
  # ``DT_RPATH``), so the bytes are a function of where the prefix lives.
  # Two hosts whose stores sit at different paths hold different trees and
  # must not serve each other; conditional, so no other package's key moves.
  if declaresElfRelocation(plan.record):
    result.addOption("relocatedTo", prefix)

proc cloneSiblingRealization(plan: TarballAcquisitionPlan;
                             tempPrefix, storeRoot: string): bool =
  ## Hardlink a prefix another package realized from the SAME declaration,
  ## instead of extracting the same archive a second time.
  ##
  ## The case that pays for this is a distribution whose parts are separate
  ## public interfaces. ``rustc``, ``cargo``, ``clippy`` and ``rustfmt`` are
  ## four packages over ONE archive: identical url, sha256, archiveType and
  ## strip, differing only in ``executablePath`` — which selects a VIEW of
  ## the prefix and changes none of its bytes. Realizing them independently
  ## costs four extractions and, measured on Windows at Rust 1.92, 3.84 GB
  ## of store for 0.96 GB of distinct content.
  ##
  ## **Keyed on a DECLARATION, not on a digest collision.** The four declare
  ## a byte-identical ``lockIdentity`` per platform, which is the recipe
  ## author saying these are one realization; two packages that merely
  ## happened to share an archive would not share that string.
  ##
  ## **And on every input that changes the sealed bytes.** A prefix is not a
  ## pure function of its archive: realize also copies the declared program
  ## under ``executableAlias``, writes a launcher pair for ``launcher``, and
  ## drops ``prunePaths``. A clone that ignored those would carry an alias
  ## the cloning package never declared, so the same prefix id would hold
  ## different bytes on two machines and whichever published first would
  ## decide what everyone substitutes. Receipt v3 records all three for
  ## exactly this comparison; a v1/v2 receipt decodes them empty and
  ## therefore only ever matches a plan that declares none — which is the
  ## safe direction, because "empty" and "unknown" are the same bytes.
  ##
  ## **Every uncertainty extracts instead.** Missing receipt, mismatched
  ## field, unreadable candidate, a link the filesystem will not make, or a
  ## result whose declared executable does not resolve — each moves on. The
  ## failure mode of this optimisation is that it does nothing.
  if installationIdentity(plan).len > 0:
    return false
  if hasPostExtractStep(plan.postExtract):
    # A step's output depends on the tools it ran with, which no receipt
    # field compares; a clone could carry a sibling's differently built tree.
    return false
  if plan.lockIdentity.len == 0:
    # No declaration to key on. Matching on the checksum alone would clone
    # between packages whose authors never said they were the same thing.
    return false
  let prefixesRoot = storeRoot / "prefixes"
  if not dirExists(extendedPath(prefixesRoot)):
    return false
  let wantChecksum = normalizedSha256(plan.sha256)
  for packageDir in walkDirs(prefixesRoot / "*"):
    for candidate in walkDirs(packageDir / "*"):
      let receiptPath = candidate / ".repro-receipt"
      if not fileExists(extendedPath(receiptPath)):
        continue
      var receipt: RealizationReceipt
      try:
        receipt = readReceiptFile(receiptPath)
      except CatchableError:
        continue
      if receipt.adapter != "tarball" or
          receipt.lockIdentity != plan.lockIdentity or
          normalizedSha256(receipt.provenanceChecksum) != wantChecksum:
        continue
      if receipt.declaredExecutableAlias != plan.declaredExecutableAlias or
          receipt.declaredLauncher != plan.declaredLauncher or
          receipt.declaredPrunePaths != @(plan.declaredPrunePaths):
        continue
      # A sibling realized WITH installation declarations (an ELF
      # relocation: rust-lang's ``rustc`` view is relocated onto the store
      # root's C library on Linux, its ``rustfmt`` view is not) holds bytes
      # this plain view's extraction would not produce. Its adapter receipt
      # says so; one written before the field existed does not, and is
      # judged by the fields above as before.
      try:
        let adapterReceipt = candidate / ".reprobuild-tarball-receipt.json"
        if fileExists(extendedPath(adapterReceipt)) and
            parseFile(adapterReceipt){"installationDeclared"}.getBool(false):
          continue
      except CatchableError:
        continue
      # The sibling must already carry what THIS package declares. If it
      # does not, the two disagree about the extraction whatever their lock
      # identity claims, and the disagreement is the interesting fact.
      if executableInStorePath(candidate, plan.declaredExecutablePath,
          rejectSymlinks = true).len == 0:
        continue
      var report: MaterializeReport
      try:
        materializeDirectory(candidate, tempPrefix, report)
      except CatchableError:
        if dirExists(extendedPath(tempPrefix)):
          try: removeDir(extendedPath(tempPrefix))
          except CatchableError: discard
        continue
      # The clone carries the sibling's receipt. Drop it: the caller seals
      # this package's own, and a prefix holding somebody else's provenance
      # is worse than one holding none.
      for receiptName in [".repro-receipt", ".reprobuild-tarball-receipt.json",
                          PrefixIdentityFileName]:
        let clonedReceipt = tempPrefix / receiptName
        if fileExists(extendedPath(clonedReceipt)):
          try:
            # The payload may share inodes, but each view writes its own
            # provenance. Truncating a linked adapter receipt edits the source.
            removeFile(extendedPath(clonedReceipt))
          except CatchableError:
            removeDir(extendedPath(tempPrefix))
            raise
      if executableInStorePath(tempPrefix, plan.declaredExecutablePath,
          rejectSymlinks = true).len == 0:
        try: removeDir(extendedPath(tempPrefix))
        except CatchableError: discard
        continue
      return true
  false

proc validateExtraTarballExecutables(plan: TarballAcquisitionPlan; prefix: string)

proc reportIncompleteIdentity(label, verb, reason: string) =
  ## One line naming a prefix whose identity is incomplete and what that
  ## prevented. ``binary-cache-identity-incomplete`` is the same reason name
  ## the build engine traces for an action whose identity is incomplete, so
  ## one search finds both.
  stderr.writeLine("repro cache: binary-cache-identity-incomplete: " &
    label & " is not " & verb & ": " & reason)
  flushStoreDiagnostics()

proc substitutePrefixFromCache*(identity: CacheEntryIdentity;
                                label, prefix, storeRoot: string;
                                verify: proc(staging: string): bool):
    bool =
  ## Lay down ``prefix`` from the shared binary cache entry ``identity``
  ## names, when a trusted cache holds it; true on a hit.
  ##
  ## The shared step of every tool-prefix provisioning edge (a plain or
  ## closure tarball, one with a post-extraction step, a source build): it
  ## runs before the edge downloads anything, and the edge realizes the
  ## prefix itself only on a miss.
  ##
  ## An identity that is incomplete (it carries the reserved pending option)
  ## never substitutes: an entry under it could hold bytes built from inputs
  ## the key does not name. The refusal is logged by name when a cache is
  ## configured, so "why did this host rebuild" has an answer.
  ##
  ## ``verify`` checks the unpacked staging tree before it is moved into
  ## place (the declared executable is present, say); false rejects the hit.
  ## Soft-fail on every other path: an unreachable, unconfigured or missing
  ## entry costs only the lookup.
  let cacheCfg = resolveTrustedCacheConfig()
  if not cacheCfg.configured:
    return false
  let identityError = cacheEntryIdentityError(identity)
  if identityError.len > 0:
    reportIncompleteIdentity(label, "substituted", identityError)
    return false
  let endpoints = cacheCfg.endpoints
  var keyHex = ""
  try:
    keyHex = deriveCacheEntryKeyHex(identity)
  except CatchableError:
    return false
  try:
    let outcome = bcInProcess.substituteInProcess(keyHex, storeRoot, endpoints)
    if not outcome.ok or outcome.outcomes.len == 0:
      return false
    # `substituteInProcess` populates the CAS; it does not lay down a prefix.
    # The root entry's blob IS the packed prefix archive the publish path
    # produced, so unpacking it here is what turns a cache hit into a
    # realization. Missing this step is not a visible failure — the cache
    # reports a hit, nothing lands on disk, and the caller silently falls
    # through to downloading from upstream every single time.
    let rootOutcome = outcome.outcomes[^1]
    if rootOutcome.casPath.len == 0 or
        not fileExists(extendedPath(rootOutcome.casPath)):
      return false
    let archiveText = readFile(extendedPath(rootOutcome.casPath))
    var archiveBytes = newSeq[byte](archiveText.len)
    for i, ch in archiveText:
      archiveBytes[i] = byte(ch)
    # Unpack into a temporary sibling and move into place, so an interrupted
    # extraction never leaves a half-populated prefix that the next run would
    # accept as complete.
    let staging = prefix & ".cache-staging"
    removeDir(extendedPath(staging))
    createDir(extendedPath(staging))
    try:
      bcInProcess.extractPrefix(archiveBytes, staging)
      # A prefix sealed with an identity record must have been published
      # under the key it is being served for. A mismatch is a mis-filed or
      # tampered entry, and it is refused rather than trusted.
      let recorded = readPrefixIdentityFile(staging)
      if recorded.found and recorded.keyHex != keyHex:
        removeDir(extendedPath(staging))
        return false
      if not verify(staging):
        removeDir(extendedPath(staging))
        return false
      createDir(extendedPath(prefix.parentDir))
      moveDir(extendedPath(staging), extendedPath(prefix))
    except CatchableError:
      removeDir(extendedPath(staging))
      return false
  except CatchableError:
    return false
  result = dirExists(extendedPath(prefix))
  if result:
    stderr.writeLine("repro cache: substituted " & label &
      " from the shared cache (no download)")
    flushStoreDiagnostics()

proc publishPrefixToCache*(identity: CacheEntryIdentity;
                           label, prefix: string) =
  ## Publish the sealed ``prefix`` under ``identity`` so the next host
  ## substitutes it.
  ##
  ## Who publishes is decided by configuration, not by this code: only a
  ## host given an operator-supplied keypair (``REPRO_BINARY_CACHE_KEY_PATH``
  ## and ``REPRO_BINARY_CACHE_CERT_PATH`` naming existing files) publishes,
  ## and a key is never generated here. The organisation delivers that key
  ## only to CI legs that run on a push to a protected branch; pull-request
  ## runs and developer machines hold none and so only read.
  ##
  ## An incomplete identity is never published (see
  ## ``substitutePrefixFromCache``); on a publishing host the refusal is
  ## logged by name. Soft-fail otherwise: a publish that does not happen
  ## costs the next host a realization, never this one its toolchain.
  ##
  ## Calls ``publishInProcess`` directly rather than going through the
  ## engine's ``mkBinaryCachePublisher`` closure: that type lives in
  ## ``repro_build_engine``, which sits ABOVE this module, and importing it
  ## here would invert the layering for the sake of one call.
  # (``REPRO_CACHE_DISABLE`` is honoured by the shared resolver below.)
  let cacheCfg = resolveTrustedCacheConfig()
  if not (cacheCfg.configured and cacheCfg.keypairOk):
    return
  let identityError = cacheEntryIdentityError(identity)
  if identityError.len > 0:
    reportIncompleteIdentity(label, "published", identityError)
    return
  try:
    let keypair = peerAuth.loadOrGenerateKeypair(cacheCfg.certPath,
      cacheCfg.keyPath)
    let request = bcInProcess.PublishInProcessRequest(
      entryKeyHex: deriveCacheEntryKeyHex(identity),
      prefixDir: prefix,
      identity: identity,
      endpoint: cacheCfg.publishEndpoint,
      keypair: keypair)
    if request.endpoint.len == 0:
      return
    let outcome = bcInProcess.publishInProcess(request)
    if outcome.ok:
      # Said out loud. A publish is the step that makes this prefix cheap for
      # everyone else, and an operator asking "did my toolchain reach the
      # shared cache" should not have to infer the answer from silence.
      stderr.writeLine("repro cache: published " & label & " (" &
        request.entryKeyHex & ")")
      flushStoreDiagnostics()
    if not outcome.ok and outcome.error.len > 0:
      # Reported, not raised. Knowing a publish did not happen is useful;
      # failing the realization over it would be absurd.
      stderr.writeLine("repro cache: warning: publishing " & label &
        " to " & request.endpoint & " failed: " & outcome.error)
      flushStoreDiagnostics()
  except CatchableError as err:
    stderr.writeLine("repro cache: warning: publishing " & label &
      " skipped: " & err.msg)
    flushStoreDiagnostics()

proc sealPrefixIdentity(identity: CacheEntryIdentity; stagingPrefix: string) =
  ## Record the key ``stagingPrefix`` is about to be sealed under (or why it
  ## has none) inside it, so a step that later runs a tool from this prefix
  ## can name the tool's identity (``realizedInputIdentity``).
  let identityError = cacheEntryIdentityError(identity)
  if identityError.len > 0:
    writePrefixIdentityFile(stagingPrefix, "", identityError)
  else:
    writePrefixIdentityFile(stagingPrefix, deriveCacheEntryKeyHex(identity),
      "")

proc substituteToolPrefix(plan: TarballAcquisitionPlan;
                          packageName, version, prefix, storeRoot: string):
    bool =
  ## Try the shared binary cache before downloading from upstream.
  ##
  ## Before this existed, a direct-download package was ALWAYS fetched from
  ## its upstream URL: the realize path had no CAS lookup and no substitution
  ## step, so a prefix was never read from — nor written to — the shared
  ## cache. Publishing a toolchain so other machines install it quickly had
  ## no mechanism behind it, because the cache only ever held build-ACTION
  ## outputs, a different population entirely.
  # The shared resolver (``caches_config.resolveTrustedCacheConfig``): the
  # same trust the provider-compile cache and the apply-time build-action
  # substitute act on. Three private copies of "which caches, with which
  # keys" is three places for a trust decision to drift.
  let verify = proc(staging: string): bool =
    if executableInStorePath(staging, plan.declaredExecutablePath,
        rejectSymlinks = true).len == 0:
      return false
    validateExtraTarballExecutables(plan, staging)
    if archiveInstallerFeatures(plan.record).len > 0:
      verifyArchiveApplication(archiveRealizationOf(plan.packageSelector,
        plan.record), staging, tarballAppTrust)
    true
  if not substitutePrefixFromCache(toolCacheIdentity(plan, packageName,
      version, prefix), packageName & "@" & version, prefix, storeRoot,
      verify):
    return false
  # A hit is only a hit if the declared executable is actually there.
  # Verifying the member this package promises is what stops a partial or
  # mismatched entry from being accepted as a realization.
  dirExists(extendedPath(prefix)) and
    executableInStorePath(prefix, plan.declaredExecutablePath,
      rejectSymlinks = true).len > 0

proc barredFromCachePublication*(plan: TarballAcquisitionPlan): bool =
  ## Whether a realized prefix must NOT be uploaded to a shared binary cache,
  ## as a property of the PACKAGE rather than of the machine running it. The
  ## sole bar today is a ``nonRedistributable`` payload: a licence that lets
  ## this machine fetch and realize the bytes for its own use does not
  ## necessarily let it re-serve them to everyone else, and a cache is
  ## re-serving. ``publishToolPrefix`` consults this BEFORE it looks for
  ## publish credentials, so the payload stays unpublished on a machine
  ## configured to publish exactly as on one that is not — the refusal cannot
  ## be an accident of who happens to have credentials.
  plan.declaredNonRedistributable

proc publishToolPrefix(plan: TarballAcquisitionPlan;
                       packageName, version, prefix: string) =
  ## Publish a freshly realized prefix so the next machine substitutes it.
  ##
  ## Publishing requires credentials to be configured. Their absence is the
  ## ordinary case for most developers and is silent by design; it is not an
  ## error and must not read like one.
  # A caller may relax application trust checks for local fixtures. Such a
  # prefix has not met the normal publication contract, so it must never be
  # advertised under the same cache identity as a strictly verified product.
  if tarballAppTrust != {}:
    return
  # The package said so. Realizing it is fine, substituting it from a cache
  # somebody else populated is fine; what must not happen is THIS machine
  # re-serving a payload its licence does not let it redistribute — and
  # the trigger for that would be nothing more deliberate than a developer
  # having publish credentials configured.
  #
  # Checked before the credential test rather than after, so the refusal is
  # a property of the package rather than an accident of who is running.
  if barredFromCachePublication(plan):
    return
  publishPrefixToCache(toolCacheIdentity(plan, packageName, version, prefix),
    packageName & "@" & version, prefix)

proc tarballPrefixLayoutParts(plan: TarballAcquisitionPlan): seq[string] =
  ## The declared LAYOUT a realized prefix is keyed on, beyond the executable
  ## path and the archive: everything that changes the bytes the realize step
  ## leaves in the prefix. The cache-entry identity (`toolCacheIdentity`)
  ## already keys on the same facts; the local prefix directory did not.
  ##
  ## It keyed on the archive type and strip depth only, so a package that
  ## gained an `executableAlias` -- Windows `python3` gained `python3.exe` --
  ## kept resolving to the prefix realized BEFORE the alias existed: the
  ## directory existed, it held `python.exe`, and reuse checked nothing else.
  ## `python3` then never reached PATH. The alias, the launcher and the prune
  ## set are added only when declared, so no other package's key moves.
  result = @[plan.archiveType, $plan.stripComponents]
  if installationIdentity(plan).len > 0:
    result.add("installation=" & installationIdentity(plan))
  if plan.declaredExecutableAlias.len > 0:
    result.add("alias=" & plan.declaredExecutableAlias)
  if plan.declaredLauncher.len > 0:
    result.add("launcher=" & plan.declaredLauncher)
  if plan.declaredPrunePaths.len > 0:
    result.add("prune=" & plan.declaredPrunePaths.join(","))
  # The step and the tools it ran with change the bytes, so they key the
  # local directory as they key the cache entry. A tool with no complete
  # identity contributes its local location, so rebuilding or moving it
  # realizes the prefix again instead of reusing one built against the old
  # tool.
  if hasPostExtractStep(plan.postExtract):
    var stepText = ""
    for option in postExtractStepIdentityOptions(plan.postExtract):
      stepText.add(option.name & "=" & option.value & "\0")
    result.add("step=" & blake3.toHex(blake3.digest(stepText &
      "\0inputs=" & localInputsDigest(plan.stepInputs)))[0 .. 31])

proc validateExtraTarballExecutables(plan: TarballAcquisitionPlan; prefix: string) =
  for extra in plan.record.detail.extraExecutables:
    let probe = probeDeclaredExecutable(prefix, extra, rejectSymlinks = false)
    if probe.verdict != deOk:
      raise newException(OSError, "tool-resolution failed: " & probe.reason)
    let realPrefix = expandFilename(extendedPath(prefix))
    let realExtra = expandFilename(extendedPath(probe.resolvedPath))
    if not realExtra.startsWith(realPrefix & DirSep):
      raise newException(OSError, "tool-resolution failed: extraExecutable " &
        extra & " resolves outside the realized prefix: " & realExtra)

proc runPostExtractStep(plan: TarballAcquisitionPlan;
                        stagingPrefix, finalPrefix, storeRoot: string) =
  ## Run the arm's post-extraction step over the staging prefix. Every
  ## pinned input file is verified against its SHA-256 first, so the step
  ## reads exactly the bytes the prefix's identity names. The step gets an
  ## empty scratch directory outside the prefix, removed afterwards whether
  ## or not it succeeded.
  let decl = plan.postExtract
  let runner = postExtractStepRunner(decl.kind)
  var inputs: seq[string]
  for input in decl.inputFiles:
    let path = resolvedInputFilePath(input, plan.closureManifestRoot)
    if not fileExists(extendedPath(path)):
      raise newException(OSError, "tool-resolution failed: the " &
        "post-extraction step of " & plan.packageSelector & " reads " &
        path & ", which does not exist")
    let observed = fileShaHex(path, "sha256")
    if observed != input.sha256.toLowerAscii:
      raise newException(OSError, "tool-resolution failed: the " &
        "post-extraction step of " & plan.packageSelector & " reads " &
        path & ", whose SHA-256 is " & observed & ", not the declared " &
        input.sha256)
    inputs.add(path)
  let scratch = stagingPrefix & ".step-scratch"
  if dirExists(extendedPath(scratch)):
    removeDir(extendedPath(scratch))
  createDir(extendedPath(scratch))
  try:
    runner(PostExtractStepContext(
      packageSelector: plan.packageSelector,
      stagingPrefix: stagingPrefix,
      finalPrefix: finalPrefix,
      scratchDir: scratch,
      storeRoot: storeRoot,
      decl: decl,
      tools: plan.stepTools,
      inputFiles: inputs,
      placeFile: proc(entry: ClosureEntry; destination: string) {.gcsafe.} =
        if entry.archiveType != ClosureFileKind:
          raise newException(ValueError, "tool-resolution failed: the " &
            "post-extraction step of " & plan.packageSelector & " asked " &
            "for " & entry.url & " as a file, but it is a " &
            entry.archiveType & " entry")
        {.cast(gcsafe).}:
          placeClosureEntry(plan, entry, destination, storeRoot,
            ExtractorTools())))
  finally:
    if dirExists(extendedPath(scratch)):
      try: removeDir(extendedPath(scratch))
      except CatchableError: discard

proc materializeTarballPrefix(plan: TarballAcquisitionPlan; storeRoot: string;
                              writerMode = "direct";
                              tools = ExtractorTools()):
    tuple[prefix: string; archivePath: string; selectedUrl: string; cacheHit: bool] =
  ## Materializes a tarball realization into the unified M56 layout
  ## (`<store-root>/prefixes/<package>/<version>-<hash>/`).
  # The whole closure is validated before anything is reused, substituted or
  # fetched: a malformed manifest must cost neither the primary archive's
  # download nor any entry's, and must not be served an existing prefix.
  if hasClosure(plan):
    discard closureEntries(plan)
  validatePostExtractStepDecl(plan.postExtract, plan.packageSelector,
    plan.closureManifestRoot)
  let tmpRoot = storeRoot / "tmp"
  createDir(extendedPath(tmpRoot))
  let packageName = safeStoreSegment(plan.packageSelector, "package")
  let resolvedVersion =
    if versionFromPackageSelector(plan.packageSelector).len > 0:
      versionFromPackageSelector(plan.packageSelector)
    elif plan.record.detail.version.len > 0:
      plan.record.detail.version
    else:
      archiveDigestValue(plan)[0 .. 15]
  let unified = unifiedPrefixPath(storeRoot, packageName, resolvedVersion,
    "tarball", plan.lockIdentity, plan.declaredExecutablePath,
    plan.url, archiveDigestValue(plan), tarballPrefixLayoutParts(plan))
  let prefix = unified.absolutePath
  let isAppPrefix = planHoldsApplication(plan)
  let appResolution =
    if isAppPrefix: archiveRealizationOf(plan.packageSelector, plan.record)
    else: ArchiveRealization()

  proc sealReceipt() =
    ## The typed ``.repro-receipt`` and the store index row for the prefix at
    ## ``prefix``. One call for every way a prefix reaches its place (a fresh
    ## extraction, a cache substitution, a prefix found without a receipt),
    ## so none of them leaves a prefix the realizer cannot read back.
    discard registerInUnifiedStore(storeRoot, packageName,
      resolvedVersion, "tarball", plan.lockIdentity,
      plan.declaredExecutablePath, plan.url, archiveDigestValue(plan),
      "directory", tarballPrefixLayoutParts(plan), prefix,
      @[plan.declaredExecutablePath] & plan.record.detail.extraExecutables,
      writerMode = writerMode,
      declaredExecutableAlias = plan.declaredExecutableAlias,
      declaredLauncher = plan.declaredLauncher,
      declaredPrunePaths = plan.declaredPrunePaths)

  proc settleAppPrefix() =
    ## A prefix that holds an application and passed the trust checks:
    ## receipted, read-only, and out of Launch Services
    ## (Store-And-Installation-Layout.md, macOS application bundles,
    ## "Cached prefixes").
    if not isAppPrefix:
      return
    if not fileExists(extendedPath(prefix / ".repro-receipt")):
      sealReceipt()
    settleVerifiedPrefix(prefix, appResolution)

  if dirExists(extendedPath(prefix)):
    var reusable = true
    if isAppPrefix:
      # A cached application is trusted only while it verifies. The checks
      # run on the cached bytes: a prefix an updater rewrote, or one an
      # interrupted or substituted realization left without its receipt, is
      # judged by them like a freshly extracted one, and repaired -- never
      # refused -- when it fails.
      let verdict = cachedBundleVerdict(appResolution, prefix, tarballAppTrust)
      if verdict.verified:
        let mismatch = tarballPrefixLayoutMismatch(prefix, plan)
        if mismatch.len > 0:
          raise newException(OSError,
            "tool-resolution failed: the existing tarball realization at " &
            prefix & " was realized with " & mismatch & "; it is not " &
            "reused for a plan that differs. Remove the prefix (an older " &
            "engine keyed it without the prune list and alias) and " &
            "realize again.")
        settleAppPrefix()
      else:
        stderr.writeLine("repro: the cached prefix of " & plan.packageSelector &
          " at " & prefix & " fails verification (" & verdict.check &
          "); realizing it again")
        stderr.writeLine("  " & verdict.detail.splitLines()[0])
        flushStoreDiagnostics()
        try:
          discardCachedPrefix(prefix, verdict)
          reusable = false
        except EPrefixRepairDeferred as deferred:
          # A process runs from the prefix: it is not replaced under it. The
          # apply goes on with the prefix as it is (a placed copy that needs
          # no change never reads it; one that does is verified when staged,
          # and refused there if it is the rewritten bundle), and the next
          # apply repairs it. Not sealed: it does not verify.
          stderr.writeLine("repro: deferred the repair of " &
            plan.packageSelector & ": " & deferred.msg)
          flushStoreDiagnostics()
          # The apply still needs the prefix's id, which the receipt
          # carries and which derives from the plan, not from the bundle's
          # trustworthiness. Every resolution verifies the bundle itself, so
          # a receipt does not make this prefix trusted.
          if not fileExists(extendedPath(prefix / ".repro-receipt")):
            sealReceipt()
    else:
      let existing = probeDeclaredExecutable(prefix,
        plan.declaredExecutablePath, rejectSymlinks = true)
      if existing.verdict != deOk:
        raise newException(OSError,
          "tool-resolution failed: existing tarball realization " &
          existing.reason & ": " & prefix)
      let mismatch = tarballPrefixLayoutMismatch(prefix, plan)
      if mismatch.len > 0:
        raise newException(OSError,
          "tool-resolution failed: the existing tarball realization at " &
          prefix & " was realized with " & mismatch & "; it is not reused " &
          "for a plan that differs. Remove the prefix (an older engine " &
          "keyed it without the prune list and alias) and realize again.")
    if reusable:
      let probed = probeDeclaredExecutable(prefix,
        plan.declaredExecutablePath, rejectSymlinks = true)
      if probed.verdict != deOk:
        raise newException(OSError,
          "tool-resolution failed: existing tarball realization " &
          probed.reason & ": " & prefix)
      return (prefix: prefix, archivePath: "",
          selectedUrl: selectedUrlFromReceipt(prefix), cacheHit: true)

  let tempPrefix = tmpRoot / ("extract." & $getCurrentProcessId() & "." &
    $getTime().toUnix & "." & archiveDigestValue(plan)[0 .. 15])
  if dirExists(extendedPath(tempPrefix)):
    removeDir(extendedPath(tempPrefix))

  # A sibling package may already hold these exact bytes. Tried BEFORE the
  # shared cache, because a local hardlink is cheaper than a substitution:
  # no request at all, and on a filesystem with hardlinks no new bytes,
  # against a substitution that still transfers a whole prefix over the
  # network.
  #
  # That ordering is what makes the saving reach a CLEAN machine. Each of
  # the four packages over one Rust distribution publishes its own cache
  # entry, so with the cache first, a fresh host substitutes four ~975 MB
  # prefixes and the clone never fires. With the clone first it fetches one
  # and hardlinks the rest — which is most of what a single shared cache
  # entry would buy, without changing the cache key at all.
  #
  # The clone lands in the SAME staging directory an extraction would, so
  # everything downstream — prunes, alias, launcher, receipt, the move into
  # place, registration and publish — runs unchanged over it. The prune loop
  # and the alias write are both idempotent (a missing prune path is not an
  # error, an existing alias is not overwritten), and the clone only matched
  # a sibling that declared the same ones, so they are no-ops here rather
  # than special cases.
  let cloned = cloneSiblingRealization(plan, tempPrefix, storeRoot)

  # Shared cache before upstream. A hit means another machine already
  # realized this exact prefix and we can skip the download and the unpack
  # entirely; a miss costs one lookup. This is the step whose absence meant
  # nothing a dev env provisioned was ever cache-substitutable.
  if not cloned and substituteToolPrefix(plan, packageName, resolvedVersion,
      prefix, storeRoot):
    if isAppPrefix:
      verifyArchiveApplication(appResolution, prefix, tarballAppTrust)
    # A substituted prefix arrives without the receipt the publisher sealed
    # only after publishing; seal this host's own.
    if not fileExists(extendedPath(prefix / ".repro-receipt")):
      sealReceipt()
    settleAppPrefix()
    return (prefix: prefix, archivePath: "",
        selectedUrl: selectedUrlFromReceipt(prefix), cacheHit: true)
  let downloaded =
    if cloned: (path: "", selectedUrl: plan.url)
    else: verifiedDownload(plan, storeRoot)
  try:
    if not cloned:
      if archiveInstallerFeatures(plan.record).len > 0:
        let resolution = archiveRealizationOf(plan.packageSelector, plan.record)
        let installed = stageArchiveInstallation(resolution, downloaded.path,
          tempPrefix, plan.stripComponents, tools.installation,
          proc(path, dest, kind: string; strip: int; executable: string) =
            extractTarballArchive(path, dest, kind, strip, executable, tools),
          tarballAppTrust, prefix,
          proc(path: string; count: int) = flattenStripComponents(path, count))
        var installerArgv: seq[string]
        for arg in installed.installerArgvUsed:
          installerArgv.add(arg.replace(tempPrefix, "${prefix}").replace(
            downloaded.path, "${archive}"))
        writeFile(extendedPath(tempPrefix / ".repro-installation.json"), $(%*{
          "installerArgvUsed": installerArgv}))
      else:
        extractTarballArchive(downloaded.path, tempPrefix, plan.archiveType,
          plan.stripComponents, plan.declaredExecutablePath, tools)
      # The declared closure, unpacked into the same staging prefix. After
      # the root archive because an entry lands UNDER it
      # (``node_modules/...``), and before the prune/alias/launcher steps
      # because those describe the finished tree. A clone skips this for
      # the same reason it skips the extraction: the sibling it matched
      # already carries the result, and the clone only matches a sibling
      # whose closure keyed the same cache entry.
      unpackClosure(plan, tempPrefix, storeRoot, tools)
      # The post-extraction step, over the finished unpacked tree and before
      # the prunes, which also cover what the step declares it leaves behind.
      if hasPostExtractStep(plan.postExtract):
        runPostExtractStep(plan, tempPrefix, prefix, storeRoot)
    # Declared prunes, applied to the temporary prefix before anything is
    # sealed — so the dropped bytes never appear under the store path, never
    # reach the receipt, and never reach the archive the publish step packs.
    #
    # A missing path is not an error: upstream layouts move between versions
    # and a stale entry should cost a version bump, not a broken realize. A
    # prune that removes the declared executable IS an error, and the check
    # immediately below is what reports it.
    for prunePath in plan.declaredPrunePaths & plan.postExtract.prunePaths:
      if prunePath.len == 0 or prunePath.isAbsolute or
          prunePath.contains(".."):
        raise newException(OSError,
          "tool-resolution failed: prune path must be a relative path " &
          "inside the prefix: " & prunePath)
      let target = tempPrefix / prunePath
      if dirExists(extendedPath(target)):
        removeDir(extendedPath(target))
      elif fileExists(extendedPath(target)):
        removeFile(extendedPath(target))
      # Confirm rather than assume. A prune that quietly does nothing is the
      # worst outcome available here: the prefix is sealed and published at
      # its full size under a key that CLAIMS the content was pruned, so
      # every consumer that substitutes it gets bytes the declaration says
      # are absent. Nim's ``removeDir`` can return without having emptied a
      # tree it could not fully traverse, so the post-condition is checked.
      if dirExists(extendedPath(target)) or fileExists(extendedPath(target)):
        raise newException(OSError,
          "tool-resolution failed: prune path could not be removed: " &
          target)
    # A dynamically linked archive that carries its own loader and C
    # library: point its programs and shared objects at them, as absolute
    # paths in the prefix it is about to become (``elf_relocation``). After
    # the prunes, which describe what is in the tree, and before the alias
    # copy, so a copied program carries the rewritten bytes. The step is
    # keyed: the declaration is in ``installationIdentity`` (so in the local
    # prefix key) and the prefix path in ``toolCacheIdentity``.
    if declaresElfRelocation(plan.record):
      let runRelocationTool: ElfToolRunner =
        proc(argv: seq[string]): tuple[output: string; exitCode: int] =
          # Every argument quoted, so the shell it runs under splits nothing.
          execCmdExCloseOnce(quoteShellCommand(argv),
            options = {poStdErrToStdOut})
      discard relocateElfTree(plan.record.detail, tempPrefix, prefix,
        tools.patchelf, runRelocationTool, tools.elfRuntimePrefix)
      writeGccLinkSpecs(plan.record.detail, plan.declaredExecutablePath,
        tempPrefix, prefix, runRelocationTool)
    let extractedProbe = probeDeclaredExecutable(tempPrefix,
      plan.declaredExecutablePath, rejectSymlinks = true)
    if extractedProbe.verdict != deOk:
      raise newException(OSError,
        "tool-resolution failed: extracted tarball " & extractedProbe.reason)
    let extractedExecutable = extractedProbe.resolvedPath
    # Optional alias. Some upstreams ship a binary named for its target
    # triple (``codex-x86_64-pc-windows-msvc.exe``) while every consumer
    # invokes it as ``codex``; a realized prefix goes on PATH as a DIRECTORY,
    # so the program's name there is the file's own and the two never meet.
    # Placing the copy inside the prefix keeps that reconciliation in the
    # content-addressed store instead of a hand-written shim beside it.
    #
    # A copy rather than a symlink: creating one on Windows needs a privilege
    # not every developer has, and the store must not depend on it.
    #
    # Done BEFORE the receipt is written and before the move into place, so
    # the alias is part of the sealed prefix rather than an edit to a
    # published one.
    if plan.declaredExecutableAlias.len > 0:
      let aliasPath = extractedExecutable.parentDir /
        plan.declaredExecutableAlias
      if plan.declaredLauncher.len > 0:
        # A SCRIPT payload. Copying it under a second name would produce a
        # second file the OS still cannot execute, so the alias becomes a
        # LAUNCHER PAIR instead — the same thing npm generates beside a
        # bundle, and for the same reason.
        #
        # The target is referenced by its own file name, not by an absolute
        # path: both launchers `cd` nowhere and resolve the script beside
        # themselves, so the prefix stays relocatable and content-addressed
        # rather than baking in the store path it happened to be realized
        # at. The interpreter is resolved from PATH, because it is itself a
        # declared package and the consuming activation decides which one.
        let scriptName = extractFilename(extractedExecutable)
        if not fileExists(extendedPath(aliasPath)):
          # POSIX launcher. `exec` so signals and the exit status belong to
          # the interpreter rather than to a shell that outlives it.
          writeFile(extendedPath(aliasPath),
            "#!/bin/sh\n" &
            "exec " & plan.declaredLauncher & " \"$(dirname \"$0\")/" &
            scriptName & "\" \"$@\"\n")
          when not defined(windows):
            setFilePermissions(extendedPath(aliasPath),
              {fpUserRead, fpUserWrite, fpUserExec,
               fpGroupRead, fpGroupExec, fpOthersRead, fpOthersExec})
        let cmdPath = aliasPath & ".cmd"
        if not fileExists(extendedPath(cmdPath)):
          # Windows launcher. `%~dp0` is the batch file's own directory and
          # carries a trailing separator. `%*` forwards arguments unparsed.
          writeFile(extendedPath(cmdPath),
            "@echo off\r\n" &
            plan.declaredLauncher & " \"%~dp0" & scriptName & "\" %*\r\n")
      elif not fileExists(extendedPath(aliasPath)):
        copyFile(extendedPath(extractedExecutable), extendedPath(aliasPath))
        when not defined(windows):
          # Preserve the execute bit the copy does not carry on POSIX.
          setFilePermissions(extendedPath(aliasPath),
            getFilePermissions(extendedPath(extractedExecutable)))
    # Further names for the same executable (``executableExtraAliases``):
    # a C driver that must also answer to ``cc``. Copies, for the reason
    # the alias above is one. A name the archive already has is refused,
    # not overwritten: the declaration would otherwise silently replace a
    # program the vendor shipped.
    for extraAlias in plan.record.detail.executableExtraAliases:
      if plan.declaredLauncher.len > 0:
        raise newException(OSError,
          "tool-resolution failed: executableExtraAlias " & extraAlias &
          " cannot be combined with a launcher")
      if extraAlias.len == 0 or '/' in extraAlias or '\\' in extraAlias:
        raise newException(OSError,
          "tool-resolution failed: executableExtraAlias must be a file " &
          "name: " & extraAlias.escape())
      let extraPath = extractedExecutable.parentDir / extraAlias
      if fileExists(extendedPath(extraPath)) or
          dirExists(extendedPath(extraPath)) or
          symlinkExists(extendedPath(extraPath)):
        raise newException(OSError,
          "tool-resolution failed: executableExtraAlias " & extraAlias &
          " already exists in the archive beside " &
          extractFilename(extractedExecutable))
      copyFile(extendedPath(extractedExecutable), extendedPath(extraPath))
      when not defined(windows):
        setFilePermissions(extendedPath(extraPath),
          getFilePermissions(extendedPath(extractedExecutable)))
    validateExtraTarballExecutables(plan, tempPrefix)
    if archiveInstallerFeatures(plan.record).len > 0:
      verifyArchiveApplication(archiveRealizationOf(plan.packageSelector,
        plan.record), tempPrefix, tarballAppTrust)
    writeTarballReceipt(tempPrefix, plan, downloaded.selectedUrl)
    sealPrefixIdentity(toolCacheIdentity(plan, packageName, resolvedVersion,
      prefix), tempPrefix)
    # Last check before sealing: the staging tree must not name itself. A
    # prefix that does works only at the path it was built at, so it is
    # neither moved into place nor published under its portable identity;
    # the edge fails naming the file.
    refuseStagingPathLeaks(tempPrefix, plan.packageSelector)
    createDir(extendedPath(prefix.parentDir))
    try:
      moveDir(extendedPath(tempPrefix), extendedPath(prefix))
    except OSError:
      if dirExists(extendedPath(prefix)):
        removeDir(extendedPath(tempPrefix))
      else:
        raise
    let materializedProbe = probeDeclaredExecutable(prefix,
      plan.declaredExecutablePath, rejectSymlinks = true)
    if materializedProbe.verdict != deOk:
      raise newException(OSError,
        "tool-resolution failed: materialized tarball " &
        materializedProbe.reason)
    # Publish so the NEXT machine substitutes instead of downloading. Soft
    # fail: a developer without publish credentials still has a working
    # toolchain, they just did not contribute this one.
    publishToolPrefix(plan, packageName, resolvedVersion, prefix)
    # Register in the unified M56 index and seal the typed binary
    # `.repro-receipt` envelope (the JSON receipt already written by
    # writeTarballReceipt is adapter-specific provenance and stays
    # alongside the binary receipt).
    sealReceipt()
    settleAppPrefix()
    (prefix: prefix, archivePath: downloaded.path,
      selectedUrl: downloaded.selectedUrl, cacheHit: false)
  except CatchableError:
    if dirExists(extendedPath(tempPrefix)):
      removeDir(extendedPath(tempPrefix))
    raise

type
  TarballHostLoaderMissing* = object of OSError
    ## A tarball-realized executable names a dynamic loader (ELF
    ## ``PT_INTERP``) that cannot start it on this host: the loader does not
    ## exist, or it exists and refuses (see ``hostLoaderRefusal``). NixOS is
    ## the common case: a generic-Linux binary asks for
    ## ``/lib64/ld-linux-x86-64.so.2``, which NixOS either lacks or — since
    ## 24.05 — fills with ``stub-ld``, a stub that prints a diagnostic and
    ## exits 127 (https://nix.dev/permalink/stub-ld).
    ## A distinct type so nix mode's in-range-archive fall-back can tell
    ## "this archive cannot run here" from an archive that failed, and keep
    ## its range refusal as the answer.
    ##
    ## The name predates the refusing-loader case and is kept because the
    ## type is matched by callers and named by the specification.
    loader*: string
      ## The ``PT_INTERP`` the executable asks for.
    executable*: string
      ## The realized executable that cannot start.
    prefix*: string
      ## The sealed store prefix the executable was realized into. The bytes
      ## are realized and verified; only this host cannot run them, so a
      ## caller judging the archive (conformance) keeps inspecting it.
    probeOutput*: string
      ## What the loader printed when probed; "" when it does not exist.

  HostLoaderRefusal* = object
    ## Why this host's dynamic loader cannot start an ELF executable.
    ## ``reason`` is "" when nothing stands in the way: the file is not a
    ## dynamically linked ELF, or its loader accepted it.
    loader*: string
    reason*: string
    probeOutput*: string

proc elfProgramInterpreter*(path: string): string =
  ## The ``PT_INTERP`` string of the ELF file at ``path``, or "" when the
  ## file is not a little-endian ELF or carries no program interpreter (a
  ## static binary, a script, a non-ELF payload). Reads only the header,
  ## the program-header table and the interpreter bytes.
  var f: File
  if not open(f, extendedPath(path), fmRead):
    return ""
  defer: close(f)
  proc readAt(f: File; offset, count: int): string =
    if offset < 0 or count <= 0 or count > 1 shl 20:
      return ""
    result = newString(count)
    try:
      f.setFilePos(offset)
      let got = f.readBuffer(addr result[0], count)
      result.setLen(got)
    except CatchableError:
      result = ""
  proc u16(b: string; o: int): int =
    if o + 2 > b.len: return -1
    ord(b[o]) or (ord(b[o + 1]) shl 8)
  proc u32(b: string; o: int): int64 =
    if o + 4 > b.len: return -1
    int64(ord(b[o])) or (int64(ord(b[o + 1])) shl 8) or
      (int64(ord(b[o + 2])) shl 16) or (int64(ord(b[o + 3])) shl 24)
  proc u64(b: string; o: int): int64 =
    if o + 8 > b.len: return -1
    let lo = u32(b, o)
    let hi = u32(b, o + 4)
    if lo < 0 or hi < 0 or hi > 0x7fff_ffff: return -1
    lo or (hi shl 32)
  let hdr = readAt(f, 0, 64)
  if hdr.len < 52 or hdr[0] != char(0x7f) or hdr[1] != 'E' or
      hdr[2] != 'L' or hdr[3] != 'F' or ord(hdr[5]) != 1:
    return ""
  let is64 = ord(hdr[4]) == 2
  let phoff = if is64: u64(hdr, 32) else: u32(hdr, 28)
  let phentsize = if is64: u16(hdr, 54) else: u16(hdr, 42)
  let phnum = if is64: u16(hdr, 56) else: u16(hdr, 44)
  if phoff <= 0 or phentsize < 32 or phnum <= 0:
    return ""
  let table = readAt(f, int(phoff), phentsize * phnum)
  for i in 0 ..< phnum:
    let e = i * phentsize
    if u32(table, e) != 3: # PT_INTERP
      continue
    let offset = if is64: u64(table, e + 8) else: u32(table, e + 4)
    let size = if is64: u64(table, e + 32) else: u32(table, e + 16)
    if offset <= 0 or size <= 0 or size > 4096:
      return ""
    var interp = readAt(f, int(offset), int(size))
    let nul = interp.find('\0')
    if nul >= 0: interp.setLen(nul)
    return interp
  ""

const LoaderCouldNotStartExitCodes = {126, 127}
  ## Exit statuses that mean the loader refused to start anything. 127 is
  ## what NixOS's ``stub-ld`` returns for every invocation
  ## (https://nix.dev/permalink/stub-ld), and the shell's "command not
  ## found"; 126 is the shell's "found but cannot execute" (no execute
  ## permission, or an ELF for another architecture). The probe runs through
  ## ``/bin/sh -c`` (``runProbe``), so both are what a loader the kernel
  ## cannot run looks like. A real glibc ``ld.so --verify`` answers 0 (a
  ## dynamic executable with an interpreter), 2 (a dynamic object without
  ## one, such as a shared library) or 1 (static, not ELF, or not loadable)
  ## -- the codes glibc's own ``ldd`` script branches on
  ## (https://sourceware.org/git/?p=glibc.git;a=blob;f=elf/ldd.bash.in) --
  ## and a loader that does not know ``--verify`` (musl's) prints its usage
  ## and exits 1, so none of them is mistaken for a refusal.

proc hostLoaderRefusal*(executable: string): HostLoaderRefusal =
  ## Whether this host's dynamic loader can start the ELF ``executable``.
  ##
  ## Checking that ``PT_INTERP`` exists is not enough. NixOS 24.05 and later
  ## put ``stub-ld`` at ``/lib64/ld-linux-x86-64.so.2``: the file the
  ## generic-Linux binary asks for is present, and it refuses every program
  ## with exit 127 ("NixOS cannot run dynamically linked executables
  ## intended for generic linux environments out of the box"). So an
  ## existing loader is asked: ``<loader> --verify <executable>`` is glibc
  ## ld.so's "can you load this?" query (the one ``ldd`` asks before it
  ## lists anything), which inspects the object without running it. The
  ## loader is the one the kernel would run for this executable anyway, so
  ## probing it executes nothing the realized tool would not. A probe that
  ## cannot be started, that exits with one of
  ## ``LoaderCouldNotStartExitCodes``, or that does not answer within
  ## ``probeTimeoutSeconds`` is a refusal.
  ##
  ## The probe goes through ``runProbe``, the bounded launcher every tool
  ## probe uses, not a blocking exec: a real ld.so answers ``--verify`` at
  ## once, but ``PT_INTERP`` is whatever path the archive's author wrote,
  ## and realization must not hang on whatever that path names.
  ##
  ## Linux only; elsewhere (and for a static binary, a script or a non-ELF
  ## payload) the result carries no reason.
  when defined(linux):
    result.loader = elfProgramInterpreter(executable)
    if result.loader.len == 0:
      return
    if not fileExists(result.loader):
      result.reason = "which this host does not have"
      return
    let probe = runProbe(result.loader, ToolProbeSpec(kind: tpkCapability,
      name: "loader-verify", args: @["--verify", executable]))
    result.probeOutput = probe.output
    if probe.timedOut:
      result.reason = "which on this host does not answer (`" &
        result.loader & " --verify` was killed after " &
        $probeTimeoutSeconds & "s)"
    elif probe.exitCode == -1:
      # ``runProbe`` reports a launch failure as -1, its error as output.
      result.reason = "which this host cannot run (`" & result.loader &
        " --verify` could not be started: " & probe.output.strip() & ")"
    elif probe.exitCode in LoaderCouldNotStartExitCodes:
      let firstLine = probe.output.strip().splitLines()
      result.reason = "which on this host refuses to start it (`" &
        result.loader & " --verify` exited " & $probe.exitCode &
        (if firstLine.len > 0 and firstLine[0].len > 0:
           ": " & firstLine[0].strip() else: "") & ")"
  else:
    discard executable

proc refuseUnrunnableTarballExecutable(useDef: InterfaceToolUse;
                                       executable, prefix: string) =
  ## Linux only: refuse a realized executable that this host's dynamic
  ## loader cannot start (``hostLoaderRefusal``). Starting it would fail
  ## with exit 127 inside whatever action first runs it, far from the
  ## provisioning decision that caused it; refusing here names the tool,
  ## the loader and the remedy, as a distinct ``TarballHostLoaderMissing``.
  when defined(linux):
    let refusal = hostLoaderRefusal(executable)
    if refusal.reason.len == 0:
      return
    let name =
      if useDef.executableName.len > 0: useDef.executableName
      else: useDef.packageSelector
    var err = newException(TarballHostLoaderMissing,
      "tool-resolution failed: the tarball-provisioned `" & name &
      "` (" & executable & ") is a dynamically linked generic-Linux " &
      "binary that needs the loader " & refusal.loader & ", " &
      refusal.reason & " (NixOS without nix-ld, and other hosts " &
      "without an FHS loader, cannot run it). Provide `" & name &
      "` on PATH (e.g. from the project's dev shell), or use Nix " &
      "provisioning: --tool-provisioning=nix or " &
      "REPRO_TOOL_PROVISIONING=nix.")
    err.loader = refusal.loader
    err.executable = executable
    err.prefix = prefix
    err.probeOutput = refusal.probeOutput
    raise err
  else:
    discard useDef
    discard executable
    discard prefix

proc tarballProfileFor(useDef: InterfaceToolUse; plan: TarballAcquisitionPlan;
                       prefix, selectedUrl, resolved: string):
    PathOnlyToolProfile =
  result = PathOnlyToolProfile(
    installMethod: "tarball",
    packageSelector: useDef.packageSelector,
    packageId: plan.packageId,
    tarballUrl: plan.url,
    tarballMirrors: plan.mirrors,
    tarballSelectedUrl: selectedUrl,
    tarballSha256: plan.sha256,
    archiveType: plan.archiveType,
    stripComponents: plan.stripComponents,
    declaredExecutablePath: plan.declaredExecutablePath,
    realizedStorePaths: @[prefix],
    selectedStorePath: prefix,
    lockIdentity: plan.lockIdentity,
    realizationBoundary: prefix,
    executableName: useDef.executableName,
    pathSearchList: @[parentDir(resolved)],
    resolvedExecutablePath: resolved,
    adapterStrength: asStrong,
    cachePortability: cpPortable)
  # The further executables the arm exports (``extraExecutable``). Realize
  # has already checked each resolves to an executable inside the prefix
  # (``validateExtraTarballExecutables``).
  # Not ``addUniquePath``: that helper keeps only existing DIRECTORIES.
  for extra in plan.record.detail.extraExecutables:
    let exported = os.normalizedPath(prefix / extra)
    if exported notin result.exportedExecutables:
      result.exportedExecutables.add(exported)

  # M9.R.14e.7 — auxiliary search-path channels for the tarball-resolved
  # prefix. Mirrors the nix-resolved population so tarball-shipped libs
  # contribute to the consumer recipe's PKG_CONFIG_PATH /
  # CMAKE_PREFIX_PATH / CPATH / LIBRARY_PATH at action fork time.
  addUniquePath(result.cmakePrefixList, prefix)
  addUniquePath(result.pkgConfigSearchList, prefix / "lib" / "pkgconfig")
  addUniquePath(result.pkgConfigSearchList, prefix / "lib64" / "pkgconfig")
  addUniquePath(result.pkgConfigSearchList, prefix / "share" / "pkgconfig")
  addUniquePath(result.cpathList, prefix / "include")
  if not declaresElfRelocation(plan.record):
    addUniquePath(result.libraryPathList, prefix / "lib")
    addUniquePath(result.libraryPathList, prefix / "lib64")
  # An archive whose ELF files realization relocated (the Linux C toolchain
  # in the store root) contributes no library directory. Its programs find
  # their own libraries through the `DT_RPATH` realization wrote, which the
  # loader searches before `LD_LIBRARY_PATH`, and its compiler driver finds
  # its link-time libraries from its own installation. Threading `lib/` onto
  # `LIBRARY_PATH` / `LD_LIBRARY_PATH` would only leak the toolchain's
  # private libraries (libgmp, libmpfr, libstdc++) into every program the
  # action runs, and a runtime library directory makes the engine start the
  # monitored payload through a shell that exports it
  # (`deferRuntimeLibraryEnvForShell`): that host shell and its libraries
  # then sit inside the monitored tree, outside every logical root, and the
  # compile edge could never have a portable identity.

  result.probes = collectConfiguredProbes(resolved,
    useDef.packageSelector, useDef.executableName)

  refreshProfileIdentity(result)

# ---------------------------------------------------------------------------
# Tarball realization as a build-graph edge.
#
# Dependency-Provisioning-In-Build-Graph.md sections 2-4. Realizing a
# tarball-provisioned package is a `bakForeignProvision` edge whose
# provisioner is `"tarball"`:
#
#   * its STATIC INPUTS are the pin -- URL, mirrors, SHA-256, archive type,
#     layout declarations, lock identity, closure manifest -- carried in the
#     edge's `builtinText` and folded into its weak fingerprint, so the action
#     cache serves a repeat realization and a changed pin is a miss;
#   * its OUTPUT is a receipt naming the realized prefix and executable;
#   * the extractors its archive needs (`extractorRolesFor`) are provisioned
#     packages realized by their OWN provisioning edges, which are this
#     edge's dependencies: `deps` orders them first, and their receipts are
#     this edge's declared inputs, so re-realizing an extractor under a new
#     pin invalidates every edge that extracted with it.
#
# The only tools an edge takes from the host are the irreducible OS tools of
# section 4.1 (see `provisioningCurl`, `requireHostTar`,
# `resolveZipExtractor`, and the msi arm).
# ---------------------------------------------------------------------------

const
  TarballProvisionerName* = "tarball"
  PostExtractDependencyRolePrefix = "step-dependency:"
    ## The role of a dependency edge that provisions a tool a
    ## post-extraction step runs with; the package selector follows.
  NixProvisionerName = "nix"
  TarballProvisionEdgeSchema = "reprobuild.tarball-provision.v2"

type
  ProvisioningEdges* = object
    ## A provisioning subgraph: the requested package's edge and, before it,
    ## every edge it depends on. `actions` is in dependency order.
    actions*: seq[BuildAction]
    rootId*: string
    rootReceipt*: string
    graphOutputs*: seq[string]
      ## The outputs the consuming build graph declares, when the caller
      ## knows them. A post-extraction step that would read one into a tool
      ## prefix is refused when its edge is declared (see
      ## ``validatePostExtractStepDecl``).

  TarballProvisionReceipt* = object
    ## What a tarball provisioning edge wrote as its output.
    packageSelector*: string
    planIndex*: int
    prefix*: string
    executable*: string
    selectedUrl*: string
    cacheHit*: bool

proc provisioningStateRoot*(storeRoot: string): string =
  ## Where the provisioning subgraph keeps its receipts and its action cache.
  ## Under the tool store it provisions into, because a receipt names a
  ## prefix of THAT store and is meaningless against any other.
  storeRoot / "provisioning"

proc planJson(plan: TarballAcquisitionPlan): JsonNode =
  %*{
    "record": jsonutils.toJson(plan.record),
    "digestAlgorithm": plan.digestAlgorithm,
    "digestValue": plan.digestValue,
    "packageSelector": plan.packageSelector,
    "packageId": plan.packageId,
    "url": plan.url,
    "mirrors": plan.mirrors,
    "sha256": plan.sha256,
    "archiveType": plan.archiveType,
    "declaredExecutablePath": plan.declaredExecutablePath,
    "declaredExecutableAlias": plan.declaredExecutableAlias,
    "declaredPrunePaths": plan.declaredPrunePaths,
    "declaredNonRedistributable": plan.declaredNonRedistributable,
    "declaredLauncher": plan.declaredLauncher,
    "declaredClosureManifest": plan.declaredClosureManifest,
    "closureManifestRoot": plan.closureManifestRoot,
    "stripComponents": plan.stripComponents,
    "lockIdentity": plan.lockIdentity,
    "postExtract": jsonutils.toJson(plan.postExtract)}

proc jsonStrings(node: JsonNode): seq[string] =
  if node != nil and node.kind == JArray:
    for item in node:
      result.add(item.getStr())

proc planFromJson(node: JsonNode): TarballAcquisitionPlan =
  TarballAcquisitionPlan(
    record: jsonutils.jsonTo(node["record"], InterfaceTarballProvisioning),
    digestAlgorithm: node{"digestAlgorithm"}.getStr(),
    digestValue: node{"digestValue"}.getStr(),
    packageSelector: node{"packageSelector"}.getStr(),
    packageId: node{"packageId"}.getStr(),
    url: node{"url"}.getStr(),
    mirrors: jsonStrings(node{"mirrors"}),
    sha256: node{"sha256"}.getStr(),
    archiveType: node{"archiveType"}.getStr(),
    declaredExecutablePath: node{"declaredExecutablePath"}.getStr(),
    declaredExecutableAlias: node{"declaredExecutableAlias"}.getStr(),
    declaredPrunePaths: jsonStrings(node{"declaredPrunePaths"}),
    declaredNonRedistributable:
      node{"declaredNonRedistributable"}.getBool(),
    declaredLauncher: node{"declaredLauncher"}.getStr(),
    declaredClosureManifest: node{"declaredClosureManifest"}.getStr(),
    closureManifestRoot: node{"closureManifestRoot"}.getStr(),
    stripComponents: node{"stripComponents"}.getInt(),
    lockIdentity: node{"lockIdentity"}.getStr(),
    postExtract:
      if node.hasKey("postExtract"):
        jsonutils.jsonTo(node["postExtract"], PostExtractStepDecl)
      else: PostExtractStepDecl())

proc provisionEdgeIdentity(provisioner, packageSelector,
                           executablePath: string): string =
  ## The edge's STABLE identity: which package, for which executable, on
  ## which host -- and deliberately NOT the pin. A re-pinned package is the
  ## same edge with a new weak fingerprint, so the action cache sees a miss
  ## on the edge it already knows, and the edge's receipt (the input of every
  ## consumer) changes content in place instead of moving to a new path.
  digestHex(weakFingerprintFromText(
    "reprobuild.provision-edge.identity.v1\0" & provisioner & "\0" &
    packageSelector & "\0" & executablePath & "\0" & hostOsToken() & "\0" &
    hostCpuToken()))[0 .. 31]

proc safeIdSegment(value: string): string =
  for ch in value:
    result.add(if ch.isAlphaNumeric or ch in {'.', '-', '_', '@'}: ch
               else: '_')

type ProvisionEdgeRef = object
  role: string
  id: string
  receipt: string
  kind: string            # "tarball" | "nix"
  executablePath: string  # nix: relative to the store path in the receipt

proc nixToolEdgesFor(useDef: InterfaceToolUse;
                     storeRoot, workspaceRoot: string): ProvisioningEdges
  ## `nixToolProvisioningEdges` with its defaults, declared ahead of it.

proc addNixProvisionEdge(edges: var ProvisioningEdges; useDef: InterfaceToolUse;
                         storeRoot: string): ProvisionEdgeRef =
  ## A POSIX extractor package (or a post-extraction step's tool), realised
  ## through the same `nix-eval` / `nix-realise` pair as any Nix tool
  ## (`nixToolProvisioningEdges`), resolved against this process's working
  ## directory. Its realisation keeps this edge's own id and receipt, so an
  ## extractor and the same package used as a tool do not share a receipt.
  ##
  ## It used to be one edge keyed on the selector's text and the lock
  ## identity (`reprobuild.nix-provision.v1`), which served an unlocked
  ## selector's previous realisation after its registry or flake moved
  ## (campaign M19 deliverable 5a).
  let plan = nixAcquisitionPlan(useDef)
  let identity = provisionEdgeIdentity(NixProvisionerName,
    useDef.packageSelector, plan.declaredExecutablePath)
  let id = "nix-provision." & safeIdSegment(useDef.packageSelector) & "." &
    identity[0 .. 11]
  let receipt = provisioningStateRoot(storeRoot) / "receipts" /
    (id & ".receipt")
  result = ProvisionEdgeRef(id: id, receipt: receipt, kind: NixProvisionerName,
    executablePath: plan.declaredExecutablePath)
  for existing in edges.actions:
    if existing.id == id:
      return
  let pair = nixToolEdgesFor(useDef, storeRoot, getCurrentDir())
  # The evaluation edges once each: two packages can share a selector's.
  for i in 0 ..< pair.actions.len - 1:
    let evaluation = pair.actions[i]
    var present = false
    for existing in edges.actions:
      if existing.id == evaluation.id:
        present = true
    if not present:
      edges.actions.add(evaluation)
  var realisation = pair.actions[^1]
  realisation.id = id
  realisation.outputs = @[receipt]
  realisation.commandStatsId = "repro nix provision edge"
  # Its own record: the same realisation under the tool edge's id writes
  # another receipt, so the two must not answer for each other.
  realisation.weakFingerprint = weakFingerprintFromText(
    digestHex(pair.actions[^1].weakFingerprint) & "\0" & id)
  edges.actions.add(realisation)

proc addTarballProvisionEdge(edges: var ProvisioningEdges;
                             alternatives: openArray[InterfaceToolUse];
                             storeRoot, writerMode: string;
                             visiting: var seq[string];
                             extractor = false): ProvisionEdgeRef

proc addExtractorEdge(edges: var ProvisioningEdges; role, storeRoot,
                      writerMode: string;
                      visiting: var seq[string]): ProvisionEdgeRef =
  let uses = extractorToolUses(role)
  var hostUses: seq[InterfaceToolUse]
  for use in uses:
    if hasHostTarballProvisioning(use):
      hostUses.add(use)
  if hostUses.len > 0:
    result = addTarballProvisionEdge(edges, hostUses, storeRoot, writerMode,
      visiting, extractor = true)
  elif isElfRuntimeRole(role):
    # The relocation writes absolute paths into the runtime package's
    # prefix; only a tarball realization in this tool store has one that is
    # inside the store root and keyed with this archive. A Nix realization
    # would put the loader under /nix/store, outside every logical root.
    raise newException(OSError,
      "tool-resolution failed: " & role[ElfRuntimeRolePrefix.len .. ^1] &
      ", the package this archive's programs are relocated onto, has no " &
      "tarball realization for host cpu=" & hostCpuToken() & " os=" &
      hostOsToken())
  elif uses.len > 0 and uses[0].nixProvisioning.len > 0:
    result = addNixProvisionEdge(edges, uses[0], storeRoot)
  else:
    raise newException(OSError,
      "tool-resolution failed: the " & role & " extractor has no " &
      "provisioning for host cpu=" & hostCpuToken() & " os=" & hostOsToken())
  result.role = role

proc addTarballProvisionEdge(edges: var ProvisioningEdges;
                             alternatives: openArray[InterfaceToolUse];
                             storeRoot, writerMode: string;
                             visiting: var seq[string];
                             extractor = false): ProvisionEdgeRef =
  ## One tarball provisioning edge for the package `alternatives[0]` names.
  ## Later entries are pinned ALTERNATIVES the executor tries in order when
  ## an earlier one fails to realize (the 7-Zip MSI, then the standalone
  ## decoder). Its extractor dependency edges are added first.
  ##
  ## An `extractor` edge's package is reprobuild's own bootstrap pin, which
  ## has one contributor, so it is selected with
  ## `honorRequestedContributor = false`: the removed environment selector
  ## (`REPRO_PROVISIONING_CONTRIBUTOR`), which refuses a USER package's
  ## selection while it is set, is not consulted for it.
  if alternatives.len == 0:
    raise newException(ValueError, "tarball provisioning edge needs a package")
  var plans: seq[TarballAcquisitionPlan]
  for use in alternatives:
    plans.add(tarballAcquisitionPlan(use,
      honorRequestedContributor = not extractor))
  let first = alternatives[0]
  let identity = provisionEdgeIdentity(TarballProvisionerName,
    first.packageSelector, plans[0].declaredExecutablePath)
  let id = "tarball-provision." & safeIdSegment(first.packageSelector) & "." &
    identity[0 .. 11]
  let receipt = provisioningStateRoot(storeRoot) / "receipts" /
    (id & ".receipt")
  result = ProvisionEdgeRef(id: id, receipt: receipt,
    kind: TarballProvisionerName)
  if id in visiting:
    raise newException(ValueError,
      "tool-resolution failed: provisioning cycle through " & id &
      " (an extractor whose own archive needs itself)")
  var plansNode = newJArray()
  for plan in plans:
    plansNode.add(planJson(plan))
  for existing in edges.actions:
    if existing.id == id:
      if parseJson(existing.builtinText){"plans"} != plansNode:
        raise newException(ValueError,
          "tool-resolution failed: two different pins for one provisioning " &
          "edge " & id & " in one graph")
      return
  var fingerprintText = TarballProvisionEdgeSchema & "\0" & storeRoot &
    "\0" & $plansNode
  var inputs: seq[string]
  for plan in plans:
    if hasClosure(plan):
      # Inlined entries have no file to be an input of the edge.
      if plan.record.closureEntries.len == 0:
        inputs.add(closureManifestPath(plan))
      fingerprintText.add("\0closure:" & closureManifestDigest(plan))
    # A post-extraction step is checked here, when the edge is declared and
    # before anything runs: a graph output it would read into the prefix,
    # an unpinned input or a path outside the prefix is a declaration error.
    # Its pinned input files are inputs of the edge, by content.
    validatePostExtractStepDecl(plan.postExtract, plan.packageSelector,
      plan.closureManifestRoot, edges.graphOutputs)
    for input in plan.postExtract.inputFiles:
      inputs.add(resolvedInputFilePath(input, plan.closureManifestRoot))
      fingerprintText.add("\0step-input:" & input.sha256.toLowerAscii)

  var roles: seq[string]
  for plan in plans:
    var closureRoles: seq[string]
    if hasClosure(plan):
      # A closure entry of a kind the built-in extractor cannot unpack
      # (``tar.zst``) needs its extractor edge exactly as a primary archive
      # of that kind does.
      for entry in closureEntries(plan):
        closureRoles.add(extractorRolesFor(entry.archiveType))
    for role in extractorRolesFor(plan.archiveType) &
        installationToolRoles(plan.record) & closureRoles:
      if role notin roles:
        roles.add(role)
  visiting.add(id)
  var extractorNodes = newJArray()
  var deps: seq[string]
  for role in roles:
    let extractor = addExtractorEdge(edges, role, storeRoot, writerMode,
      visiting)
    deps.add(extractor.id)
    inputs.add(extractor.receipt)
    fingerprintText.add("\0extractor:" & role & ":" & extractor.id)
    extractorNodes.add(%*{"role": role, "receipt": extractor.receipt,
      "kind": extractor.kind, "executablePath": extractor.executablePath})
  # The tools a post-extraction step runs with are provisioned packages,
  # each realized by its own edge before this one, exactly as an extractor
  # is: never a tool found on the host. Their receipts are inputs of this
  # edge, and the executor reads each tool's identity from the prefix the
  # receipt names.
  var stepDependencies: seq[string]
  for plan in plans:
    for dependency in plan.postExtract.dependencies:
      let role = PostExtractDependencyRolePrefix & dependency.packageSelector
      if role in stepDependencies:
        continue
      stepDependencies.add(role)
      var edge: ProvisionEdgeRef
      if hasHostTarballProvisioning(dependency):
        edge = addTarballProvisionEdge(edges, [dependency], storeRoot,
          writerMode, visiting)
      elif dependency.nixProvisioning.len > 0:
        edge = addNixProvisionEdge(edges, dependency, storeRoot)
      else:
        raise newException(ToolPrefixDeclarationError,
          "tool-resolution failed: the post-extraction step of " &
          plan.packageSelector & " runs with " & dependency.packageSelector &
          ", which has no tarball or nix provisioning for host cpu=" &
          hostCpuToken() & " os=" & hostOsToken() & "; a step's tools are " &
          "provisioned packages")
      deps.add(edge.id)
      inputs.add(edge.receipt)
      fingerprintText.add("\0step-dependency:" & dependency.packageSelector &
        ":" & edge.id)
      extractorNodes.add(%*{"role": role, "receipt": edge.receipt,
        "kind": edge.kind, "executablePath": edge.executablePath})
  discard visiting.pop()

  var destinations: seq[string]
  for plan in plans:
    for url in @[plan.url] & plan.mirrors:
      if url notin destinations:
        destinations.add(url)
  let text = $(%*{
    "schema": TarballProvisionEdgeSchema,
    "storeRoot": storeRoot,
    "writerMode": writerMode,
    "plans": plansNode,
    "extractors": extractorNodes})
  var action = builtinAction(bakForeignProvision, id,
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = storeRoot,
    deps = deps,
    inputs = inputs,
    outputs = [receipt],
    commandStatsId = "repro tarball provision edge",
    cacheable = true,
    weakFingerprint = weakFingerprintFromText(fingerprintText),
    text = text,
    networkMode = netFetch,
    netDestinations = destinations)
  action.argv = @[TarballProvisionerName, first.packageSelector]
  edges.actions.add(action)

proc graphOutputPaths*(actions: openArray[BuildAction]): seq[string] =
  ## The absolute paths a build graph's actions declare as outputs, for
  ## ``refuseStepDeclarationsUnderGraphOutputs``. A relative output is
  ## resolved against its action's working directory, as the engine
  ## resolves it.
  for action in actions:
    for output in action.outputs:
      if output.len == 0:
        continue
      let path =
        if output.isAbsolute: output
        elif action.cwd.len > 0: absolutePath(action.cwd) / output
        else: absolutePath(output)
      result.add(os.normalizedPath(path))

proc refuseStepDeclarationsUnderGraphOutputs*(
    uses: openArray[InterfaceToolUse]; graphOutputs: openArray[string]) =
  ## Refuse a post-extraction step, declared by the host tarball record of
  ## one of ``uses``, whose input files or declaring files lie under one of
  ## the build graph's outputs: a graph output is cached by the action
  ## cache under its own action identity, never inside a tool prefix.
  ##
  ## For ``repro build``, which resolves its tools BEFORE the provider emits
  ## the graph: the graph's outputs are first known here, after lowering
  ## and before any graph action runs. The same check runs earlier, when a
  ## caller that already knows them passes them to
  ## ``tarballProvisioningEdges`` / ``resolveTarballTool``.
  if graphOutputs.len == 0:
    return
  for use in uses:
    if not hasHostTarballProvisioning(use):
      continue
    var plan: TarballAcquisitionPlan
    try:
      plan = tarballAcquisitionPlan(use)
    except ToolPrefixDeclarationError:
      raise
    except CatchableError:
      # No selectable record for this host: the use was realized some other
      # way (or its resolution already failed), so it declares no step here.
      continue
    validatePostExtractStepDecl(plan.postExtract, plan.packageSelector,
      plan.closureManifestRoot, graphOutputs)

proc tarballProvisioningEdges*(useDef: InterfaceToolUse; storeRoot: string;
                               writerMode = "direct";
                               graphOutputs: openArray[string] = []):
    ProvisioningEdges =
  ## The provisioning subgraph that realizes `useDef` from its tarball pin:
  ## the extractor edges its archive needs, then its own edge.
  ## ``graphOutputs`` are the consuming build graph's declared outputs, when
  ## the caller has them; a post-extraction step reading one is refused.
  result.graphOutputs = @graphOutputs
  var visiting: seq[string]
  let root = addTarballProvisionEdge(result, [useDef], storeRoot, writerMode,
    visiting)
  result.rootId = root.id
  result.rootReceipt = root.receipt

proc receiptStoreRoot(receiptPath: string): string =
  ## The tool store a receipt belongs to: receipts live at
  ## ``<store>/provisioning/receipts/<id>.receipt`` (``provisioningStateRoot``).
  receiptPath.parentDir.parentDir.parentDir

proc storeRelativePath(path, storeRoot: string): string =
  ## ``path`` spelled relative to ``storeRoot`` with ``/`` separators when it
  ## lies inside it, else unchanged. A receipt records its realization this
  ## way so its CONTENT is the same on every host that realizes the same pin:
  ## consumers declare the receipt as an input (Dependency-Provisioning-In-
  ## Build-Graph.md section 3, step 5), and an absolute store path in it
  ## would make that input differ between two hosts whose stores sit in
  ## different places.
  if path.len == 0 or storeRoot.len == 0:
    return path
  let relative = relativePath(absolutePath(path), absolutePath(storeRoot))
  if relative.len == 0 or relative.startsWith("..") or isAbsolute(relative):
    return path
  relative.replace('\\', '/')

proc storeResolvedPath(recorded, storeRoot: string): string =
  ## Inverse of ``storeRelativePath``. An absolute spelling (a receipt written
  ## before receipts were store-relative, or a path outside the store) is
  ## returned as recorded.
  if recorded.len == 0 or isAbsolute(recorded):
    return recorded
  os.normalizedPath(storeRoot / recorded)

proc readTarballProvisionReceipt*(path: string): TarballProvisionReceipt =
  let node = parseJson(readFile(extendedPath(path)))
  let storeRoot = receiptStoreRoot(absolutePath(path))
  TarballProvisionReceipt(
    packageSelector: node{"packageSelector"}.getStr(),
    planIndex: node{"planIndex"}.getInt(),
    prefix: storeResolvedPath(node{"prefix"}.getStr(), storeRoot),
    executable: storeResolvedPath(node{"executable"}.getStr(), storeRoot),
    selectedUrl: node{"selectedUrl"}.getStr(),
    cacheHit: node{"cacheHit"}.getBool())

proc extractorExecutable(node: JsonNode): string =
  ## The executable a dependency edge's receipt names.
  let receipt = node{"receipt"}.getStr()
  if not fileExists(extendedPath(receipt)):
    raise newException(OSError,
      "tool-resolution failed: the " & node{"role"}.getStr() &
      " dependency edge left no receipt at " & receipt)
  if node{"kind"}.getStr() == NixProvisionerName:
    # The receipt's first path is the executable-bearing output.
    let paths = readNixReceiptPaths(receipt)
    result = (if paths.len > 0: paths[0] else: "") /
      node{"executablePath"}.getStr()
  else:
    result = readTarballProvisionReceipt(receipt).executable
  if not fileExists(extendedPath(result)):
    raise newException(OSError,
      "tool-resolution failed: the " & node{"role"}.getStr() &
      " dependency edge's receipt names " & result & ", which does not exist")

var lastProvisionError {.threadvar.}: ref CatchableError
  ## The exception a provisioning executor (tarball, scoop) turned into a
  ## failed ActionResult, kept so the resolver re-raises the realizer's own
  ## error -- its type (`ValueError`, `OSError`, `EScoopBucketMissing`, ...)
  ## and message -- rather than a flattened copy. The executor runs inline
  ## on the scheduler's thread.

proc resetProvisionError*() =
  ## Forget a provisioning executor's kept exception. A command's bootstrap
  ## tool graph calls it after its run, so a failure there is never
  ## re-raised as a later resolution's own (that resolution realises its
  ## tool again and reports what it finds).
  lastProvisionError = nil

proc executeTarballProvisionEdge*(action: BuildAction): ActionResult {.gcsafe.} =
  ## The `"tarball"` provisioner's executor: realize the pinned archive into
  ## the tool store with the extractors the dependency edges realized, and
  ## write the receipt.
  result = ActionResult(id: action.id, launched: true,
    runQuotaBackend: "provision-tarball",
    dependencyPolicyKind: action.dependencyPolicy.kind)
  {.cast(gcsafe).}:
    try:
      let spec = parseJson(action.builtinText)
      if spec{"schema"}.getStr() != TarballProvisionEdgeSchema:
        raise newException(ValueError,
          "tarball provision edge carries an unknown schema: " & action.id)
      let storeRoot = spec{"storeRoot"}.getStr()
      let writerMode = spec{"writerMode"}.getStr("direct")
      var tools = ExtractorTools()
      var toolIdentities = ""
      var stepTools: seq[PostExtractStepTool]
      var stepInputs: seq[RealizedInputIdentity]
      for node in spec{"extractors"}:
        let exe = extractorExecutable(node)
        let nodeRole = node{"role"}.getStr()
        if nodeRole.startsWith(PostExtractDependencyRolePrefix):
          # A tool the post-extraction step runs with. Its identity is read
          # from the prefix its edge realized (the key that prefix was
          # sealed under), never from its path, so the step's prefix is keyed
          # the same on every host.
          let selector = nodeRole[PostExtractDependencyRolePrefix.len .. ^1]
          let receiptPath = node{"receipt"}.getStr()
          let prefix =
            if node{"kind"}.getStr() == NixProvisionerName:
              (let paths = readNixReceiptPaths(receiptPath);
               if paths.len > 0: paths[0] else: "")
            else: readTarballProvisionReceipt(receiptPath).prefix
          stepTools.add(PostExtractStepTool(role: selector, prefix: prefix,
            executable: exe))
          stepInputs.add(realizedInputIdentity(selector, prefix))
          continue
        toolIdentities.add(node{"role"}.getStr() & ":" &
          storeRelativePath(exe, storeRoot) & "\n")
        if isElfRuntimeRole(node{"role"}.getStr()):
          # The relocation needs the runtime package's PREFIX, not its
          # executable; the receipt names both. Its store-relative
          # executable path, which names the prefix, is already in
          # ``toolIdentities`` and so in this realization's key.
          tools.elfRuntimePrefix =
            readTarballProvisionReceipt(node{"receipt"}.getStr()).prefix
        case node{"role"}.getStr()
        of ExtractorRoleSevenZip:
          tools.sevenZip = exe
          tools.installation.sevenZip = exe
        of ExtractorRoleZstd: tools.zstd = exe
        of "lessmsi": tools.installation.lessmsi = exe
        of "wix3": tools.installation.dark = exe
        of "innounp": tools.installation.innounp = exe
        of ElfRelocationToolRole: tools.patchelf = exe
        else: discard # declared interpreters are mapped in declaration order below
      var failures: seq[string]
      var firstError: ref CatchableError = nil
      var index = 0
      for planNode in spec{"plans"}:
        var plan = planFromJson(planNode)
        plan.installationToolsIdentity = toolIdentities
        if hasPostExtractStep(plan.postExtract):
          plan.stepTools = stepTools
          plan.stepInputs = stepInputs
          # Tools realized outside this subgraph carry the identity their
          # caller stated; a step tool is handed to the step either way.
          for external in plan.postExtract.externalInputs:
            plan.stepTools.add(PostExtractStepTool(role: external.role,
              prefix: external.prefix))
            plan.stepInputs.add(RealizedInputIdentity(role: external.role,
              keyHex: (if external.incomplete.len == 0:
                         external.cacheKey.toLowerAscii else: ""),
              incomplete: (if external.incomplete.len > 0:
                             external.role & ": " & external.incomplete
                           else: ""),
              localIdentity: external.prefix))
        tools.installation.interpreters = @[]
        for encoded in plan.record.detail.launcherEmit:
          let launcher = decodeLauncherEmitSpec(encoded)
          let role = launcherToolRole(launcher)
          for dependency in spec{"extractors"}:
            if dependency{"role"}.getStr() == role:
              tools.installation.interpreters.add(extractorExecutable(dependency))
        try:
          let materialized = materializeTarballPrefix(plan, storeRoot,
            writerMode, tools)
          let edgeProbe = probeDeclaredExecutable(materialized.prefix,
            plan.declaredExecutablePath, rejectSymlinks = true)
          if edgeProbe.verdict != deOk:
            raise newException(OSError,
              "tool-resolution failed: tarball realization " &
              edgeProbe.reason)
          let resolved = edgeProbe.resolvedPath
          let receipt = action.outputs[0]
          createDir(extendedPath(parentDir(receipt)))
          let receiptStore = receiptStoreRoot(absolutePath(receipt))
          publishBuiltinFileOutput(receipt, $(%*{
            "schema": TarballProvisionEdgeSchema,
            "digestAlgorithm": plan.digestAlgorithm,
            "digestValue": plan.digestValue,
            "packageSelector": plan.packageSelector,
            "planIndex": index,
            "prefix": storeRelativePath(materialized.prefix, receiptStore),
            "executable": storeRelativePath(resolved, receiptStore),
            "selectedUrl": materialized.selectedUrl,
            "cacheHit": materialized.cacheHit}) & "\n")
          result.status = asSucceeded
          result.exitCode = 0
          result.evidence = PathSetEvidence(declaredInputs: action.inputs,
            declaredOutputs: action.outputs)
          return
        except CatchableError as err:
          if firstError.isNil:
            firstError = err
          failures.add(plan.packageSelector & ": " & err.msg)
        inc index
      if failures.len == 1:
        raise firstError
      raise newException(OSError,
        "tool-resolution failed: every pinned alternative of " & action.id &
        " failed:\n  " & failures.join("\n  "))
    except CatchableError as err:
      lastProvisionError = err
      result.status = asFailed
      result.exitCode = 1
      result.stderr = err.msg

proc registerTarballProvisioner*() =
  ## Install the `"tarball"` executor on this thread. `resolveTarballTool`
  ## calls it before every provisioning run, so no entry point depends on
  ## module-initialization order to find it.
  registerForeignProvisionExecutor(TarballProvisionerName,
    executeTarballProvisionEdge)

registerTarballProvisioner()

proc provisioningEngineConfig*(storeRoot: string;
                               forceRebuild = false): BuildEngineConfig =
  ## The engine configuration of a provisioning subgraph. Its action cache
  ## lives beside the receipts, under the tool store. RunQuota is not
  ## consulted. Every edge in it is a built-in except a pure flake's
  ## `nix-eval`, which runs `nix eval` (0.6 s of wall time measured, as
  ## light as the helper request it replaces; Edge-Derived-Identities.md
  ## §5.3, the amendment "the `nix-eval` edge as built", item 6), and a Nix
  ## tool's `nix-realise` edge, which runs the graph helper's
  ## `internal nix-realise` (campaign M19 deliverable 5b).
  ##
  ## THE MONITOR a build runs process edges under: this engine's own
  ## `internal io monitor` (`selfSpawnIoMonitorPath`), so a realisation is a
  ## monitored process here too, and its daemon connection is graded as the
  ## approved branch says. An image that cannot spawn the monitor (a library
  ## consumer that is not the engine) wires none, and a monitored edge then
  ## fails naming the missing driver rather than running unseen.
  let state = provisioningStateRoot(storeRoot)
  result = defaultBuildEngineConfig(state / "scratch", state / "cache")
  result.bypassRunQuota = true
  result.maxParallelism = 1
  result.forceRebuild = forceRebuild
  result.suppressTrace = true
  let monitor = selfSpawnIoMonitorPath()
  if monitor.len > 0:
    result.monitorCliPath = monitor
    result.monitorCliArgs = internalIoMonitorArgs

proc registerNixEvaluationProvisioners*()

# ---------------------------------------------------------------------------
# The command's bootstrap tool graph (campaign M19 deliverable 5, part 5c-i).
#
# A command that resolves tool identities runs every tool's provisioning
# edges as ONE graph, under its own engine configuration (its RunQuota
# lease, its monitor, its trace), before it resolves the identities. The
# resolution then reads the receipts that graph wrote instead of running a
# private nested graph per tool, and the tool-identity key binds those
# receipts instead of realising the tools again to compute itself.
#
# This registry is how the two halves meet: the command notes each receipt
# its graph realised, and the resolver and the key binding read a noted
# receipt as this command's realisation. A receipt that is not noted (a
# command with no bootstrap graph, a resolution the graph did not cover) is
# realised as before, by the private run.

type CommandGraphReceipt = object
  text: string
    ## The receipt's bytes as the graph left them, read once when it ended.
  cacheHit: bool
    ## Whether the edge that wrote it was served from the action cache.

var commandGraphReceipts {.threadvar.}: Table[string, CommandGraphReceipt]
  ## Each receipt the command's bootstrap tool graph realised.
  ##
  ## A receipt's path names its tool, not the realisation: another pin of
  ## the tool, another checkout sharing the store, or a nested build can
  ## rewrite the file between the graph and the resolution that reads it.
  ## So the TEXT the graph left is what is noted, and a receipt counts as
  ## this command's only while the file still holds exactly that text
  ## (`isCommandGraphReceipt`). Readers use the noted text; when the file has
  ## moved on, they fall back to the private run, which realises this
  ## command's own.

proc receiptKey(receipt: string): string =
  os.normalizedPath(absolutePath(receipt))

proc readReceiptText(receipt: string): tuple[ok: bool; text: string] =
  try: (ok: true, text: readFile(extendedPath(receipt)))
  except IOError, OSError: (ok: false, text: "")

proc noteCommandGraphReceipt*(receipt: string; cacheHit = false) =
  ## Record that this command's bootstrap tool graph realised `receipt`,
  ## with the text it left there and whether the edge that wrote it was a
  ## cache hit. A receipt that cannot be read is not noted.
  let read = readReceiptText(receipt)
  if read.ok and read.text.len > 0:
    commandGraphReceipts[receiptKey(receipt)] =
      CommandGraphReceipt(text: read.text, cacheHit: cacheHit)

proc forgetCommandGraphReceipt*(receipt: string) =
  ## Stop treating `receipt` as this command's: its tool's resolution needs
  ## a realisation the graph did not make (every output, for an executable
  ## outside the default ones).
  commandGraphReceipts.del(receiptKey(receipt))

proc forgetCommandGraphReceipts*() =
  ## Forget every noted receipt: the command is over, or a new bootstrap
  ## graph is about to run.
  commandGraphReceipts.clear()

proc isCommandGraphReceipt*(receipt: string): bool =
  ## Whether this command's bootstrap tool graph realised `receipt`, and the
  ## file still holds the text it left there.
  if receipt.len == 0:
    return false
  let key = receiptKey(receipt)
  if not commandGraphReceipts.hasKey(key):
    return false
  let read = readReceiptText(receipt)
  read.ok and read.text == commandGraphReceipts[key].text

proc commandGraphReceiptText*(receipt: string): string =
  ## The text the bootstrap graph left in `receipt` ("" when it is not
  ## noted). Read it only after `isCommandGraphReceipt`.
  commandGraphReceipts.getOrDefault(receiptKey(receipt)).text

proc commandGraphReceiptCacheHit*(receipt: string): bool =
  ## Whether the bootstrap graph's edge that wrote `receipt` was served
  ## from the action cache (false for a receipt it did not write).
  commandGraphReceipts.getOrDefault(receiptKey(receipt)).cacheHit

proc runProvisioningEdges*(edges: ProvisioningEdges; storeRoot: string;
                           forceRebuild = false): BuildRunResult =
  registerTarballProvisioner()
  registerNixEvaluationProvisioners()
  lastProvisionError = nil
  try:
    runBuild(graph(edges.actions), provisioningEngineConfig(storeRoot,
      forceRebuild))
  except BuildEngineError:
    # A failed helper can leave its consumer blocked before the engine can
    # return results. Keep the realizer's original structured diagnostic,
    # just as raiseProvisioningFailure does for a failed root edge.
    if not lastProvisionError.isNil:
      let error = lastProvisionError
      lastProvisionError = nil
      raise error
    raise

proc raiseProvisioningFailure(run: BuildRunResult) =
  for item in run.results:
    if item.status == asFailed:
      if not lastProvisionError.isNil:
        let err = lastProvisionError
        lastProvisionError = nil
        raise err
      raise newException(OSError,
        "tool-resolution failed: provisioning edge " & item.id &
        " failed: " & item.stderr)
  for item in run.results:
    if item.status == asBlocked:
      raise newException(OSError,
        "tool-resolution failed: provisioning edge " & item.id &
        " was blocked by " & item.blockedBy)

proc elfRuntimeReceiptOf*(edges: ProvisioningEdges): string =
  ## The receipt of the ``elf-runtime:<package>`` dependency edge of the
  ## requested package's edge, or "" when its archive names no
  ## ``elfRuntimePackage``. Read from the root edge's own spec, the one its
  ## executor reads the runtime prefix from.
  for action in edges.actions:
    if action.id != edges.rootId:
      continue
    let spec = parseJson(action.builtinText)
    for node in spec{"extractors"}:
      if isElfRuntimeRole(node{"role"}.getStr()):
        return node{"receipt"}.getStr()
  ""

proc resolveTarballTool*(useDef: InterfaceToolUse; storeRoot: string;
                         writerMode = "direct";
                         graphOutputs: openArray[string] = []):
    PathOnlyToolProfile =
  ## Realize a tarball-provisioned package THROUGH ITS PROVISIONING EDGE and
  ## return its profile. See the section comment above for the edge's shape.
  let plan = tarballAcquisitionPlan(useDef)
  let root =
    if storeRoot.len > 0:
      absolutePath(storeRoot)
    else:
      getCurrentDir() / ".repro" / "tool-store"
  let edges = tarballProvisioningEdges(useDef, root, writerMode,
    graphOutputs)
  let runtimeReceipt = elfRuntimeReceiptOf(edges)
  var runtimePrefix = ""
  var receipt: TarballProvisionReceipt
  var actionCacheHit = false
  let holdsApplication = planHoldsApplication(plan)
  var appVerdict = CachedBundleVerdict(verified: true)
  for attempt in 0 .. 1:
    # A receipt restored or kept by the action cache can outlive the prefix
    # it names -- the store is garbage-collectable and the cache does not
    # own it. The second attempt forces the subgraph to execute, which
    # re-realizes whatever is missing.
    #
    # The command's bootstrap tool graph ran these very edges already: the
    # first attempt reads what it wrote. A problem found below forces the
    # second attempt, which runs them privately, as before.
    if attempt == 0 and isCommandGraphReceipt(edges.rootReceipt):
      actionCacheHit = commandGraphReceiptCacheHit(edges.rootReceipt)
    else:
      let run = runProvisioningEdges(edges, root, forceRebuild = attempt > 0)
      raiseProvisioningFailure(run)
      for item in run.results:
        if item.id == edges.rootId:
          actionCacheHit = item.status in {asCacheHit, asUpToDate}
    receipt = readTarballProvisionReceipt(edges.rootReceipt)
    # The receipt must name a prefix that carries what the package declares
    # NOW, its alias included. An edge record from before a package gained an
    # alias names the prefix realized without it, and accepting that
    # receipt because the primary executable is there is how Windows
    # `python3` stayed off PATH after `python3.exe` was declared. Re-running
    # the edge realizes the prefix the current layout keys on. (The alias is
    # written beside the executable; a launcher-pair alias is not a plain
    # file of that name and is not checked here.)
    #
    # A relocated prefix needs the prefix its programs were rewritten onto as
    # well: its PT_INTERP and run path name files there, so with that prefix
    # gone the receipt and the executable are still in place and the
    # programs cannot start. The forced run re-realizes it at the same path.
    let rootPresent = receipt.executable.len > 0 and
        fileExists(extendedPath(receipt.executable)) and
        (plan.declaredExecutableAlias.len == 0 or
         plan.declaredLauncher.len > 0 or
         fileExists(extendedPath(receipt.executable.parentDir /
           plan.declaredExecutableAlias)))
    if runtimeReceipt.len > 0:
      runtimePrefix = readTarballProvisionReceipt(runtimeReceipt).prefix
    let runtimePresent = runtimeReceipt.len == 0 or
      (runtimePrefix.len > 0 and dirExists(extendedPath(runtimePrefix)))
    if holdsApplication and rootPresent and runtimePresent:
      # A recorded edge outlives what happened to its prefix: an updater can
      # have rewritten the bundle, and an interrupted or substituted
      # realization can have left no receipt. Either is repaired by running
      # the edge again, whose realizer verifies the prefix, seals or
      # replaces it (``materializeTarballPrefix``); it is not an error of
      # this resolution until that has been tried.
      appVerdict = cachedBundleVerdict(archiveRealizationOf(
        plan.packageSelector, plan.record), receipt.prefix, tarballAppTrust)
      if attempt == 0 and (not appVerdict.verified or
          not fileExists(extendedPath(receipt.prefix / ".repro-receipt"))):
        continue
      if appVerdict.verified:
        settleVerifiedPrefix(receipt.prefix, archiveRealizationOf(
          plan.packageSelector, plan.record))
    if rootPresent and runtimePresent:
      break
    if attempt > 0 and rootPresent:
      raise newException(RuntimePrefixMissing,
        "tool-resolution failed: " & receipt.prefix & " was relocated " &
        "onto the loader and C library of " & runtimePrefix &
        ", which is missing after it was realized again (receipt " &
        runtimeReceipt & ")")
    if attempt > 0:
      # Name the reason the prefix the receipt points at does not satisfy the
      # declaration, not merely that it does not. When the prefix is gone
      # there is nothing to probe and the verdict is the honest "missing".
      let receiptProbe =
        if receipt.prefix.len > 0 and dirExists(extendedPath(receipt.prefix)):
          probeDeclaredExecutable(receipt.prefix,
            plan.declaredExecutablePath, rejectSymlinks = true)
        else:
          DeclaredExecutableProbe(verdict: deMissing,
            declaredPath: plan.declaredExecutablePath)
      raise newException(OSError,
        "tool-resolution failed: tarball realization " & receiptProbe.reason &
        " (receipt " & edges.rootReceipt &
        " names " & receipt.executable & ")")
  validateExtraTarballExecutables(plan, receipt.prefix)
  let finalProbe = probeDeclaredExecutable(receipt.prefix,
    plan.declaredExecutablePath, rejectSymlinks = true)
  if finalProbe.verdict != deOk:
    raise newException(OSError, finalProbe.reason)
  if holdsApplication and not appVerdict.verified and
      processesRunningFromPrefix(receipt.prefix).len == 0:
    # Repair was tried and the prefix still fails: refuse, naming the check.
    # (A prefix a running process holds is left for the next apply; the
    # realizer reported the deferral.)
    verifyArchiveApplication(archiveRealizationOf(plan.packageSelector,
      plan.record), receipt.prefix, tarballAppTrust)
  refuseUnrunnableTarballExecutable(useDef, receipt.executable,
    receipt.prefix)
  if runtimeReceipt.len > 0:
    # Keep the runtime prefix for as long as this one is indexed. Recorded
    # on every resolution, a reused prefix included; see
    # ``recordRuntimePrefixReference``.
    let outcome = recordRuntimePrefixReference(root, receipt.prefix,
      runtimePrefix)
    if outcome != rroRecorded:
      stderr.writeLine("WRuntimeReferenceUnrecorded: store GC is not told " &
        "that " & receipt.prefix & " needs its runtime prefix " &
        runtimePrefix & ": " &
        (if outcome == rroUnindexed: "one of them has no store index row"
         else: "the store index is not writable by this process"))
  result = tarballProfileFor(useDef, plan, receipt.prefix,
    receipt.selectedUrl, receipt.executable)
  # Not part of the profile fingerprint (see the field), so set after the
  # profile is sealed.
  result.provisioningReceipt = edges.rootReceipt
  result.tarballCacheHit = actionCacheHit or receipt.cacheHit

# ---------------------------------------------------------------------------
# Nix realization in tool resolution as a build-graph edge.
#
# Dependency-Provisioning-In-Build-Graph.md sections 2 and 3, applied to the
# `nixPackage` realizations `resolveNixTool` performs (reprobuild-pm issue
# 2026-10-07, "from-source and out-of-dev-env Nix realizations are not
# provisioning edges"). The edge is a `bakForeignProvision` whose provisioner
# (`argv[0]`) is `"nix"`, executed by the ENGINE's own `"nix"` executor -- the
# one the dev env's `devEnvNixProvisioningActions` and the POSIX extractor
# edges (`addNixProvisionEdge`) use -- which asks `reprobuild-nix-daemon` to
# realize the selector and writes the receipt. Nothing here registers a
# second Nix executor.
#
#   * IDENTITY: package selector, declared executable and host, not the pin
#     (`provisionEdgeIdentity`), so a re-pin -- and the all-outputs retry --
#     is the same edge and the same receipt path with new content;
#   * STATIC INPUTS, in the weak fingerprint: the materialization key
#     (`nixMaterializationCacheKey`: selector, nixpkgs pin, lock identity,
#     expression file and its digest, executable, probes, host), the selector
#     actually requested and the working directory a `.#…` selector is
#     resolved against. DECLARED INPUTS, keyed by content: the expression
#     file, when there is one, and the `flake.nix` / `flake.lock` of that
#     directory when present -- the files the helper reads for every request
#     (`dependencies_for`) and reports back. The report itself is kept as the
#     edge's provisioner-reported inputs, which are attribution, not a cache
#     key: nothing revalidates them on a hit, so the files that decide a
#     `.#…` selector's realization are declared (section 3, step 3);
#   * OUTPUT: the receipt, naming every realized store path, the
#     executable-bearing output first. Store paths are content-addressed and
#     host-independent, so the receipt reads the same on every host that
#     realizes the same pin;
#   * a receipt whose store paths have since been collected is re-executed
#     rather than trusted (`realizeNixToolPaths`).
#
# The edge is `netFetch`: realizing a selector fetches its sources and
# substitutes. Its destination is the logical `nix://<selector>` source the
# pin names; what Nix itself contacts is Nix's substituter configuration.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# The `nix-eval` edge (Edge-Derived-Identities.md §5.1 and §5.3, and the
# amendment "the `nix-eval` edge as built"): an expression file to its
# derivation path. `repro_core/nix_eval` decides the mode and the command;
# these are the edges. In both modes the host's Nix runs, and the helper
# takes no part.
#
#   * MODE 1, a pure locked flake beside the expression file, is TWO edges.
#     First `nix-flake-archive`, a fetch built-in (`netFetch`), keyed by
#     `flake.lock`: it copies the locked inputs into the store and names
#     them in a receipt, which the run ledger roots. Then `nix-eval`, a
#     `netDenied` process edge that runs Nix in pure mode, under the monitor
#     where one is wired. It is cacheable: its evidence is the recognized
#     format `nix-pure-flake`, which the engine reads back from the flake
#     tree after every run. Its declared inputs are `flake.lock`, the
#     archive receipt, the Nix executable (which binds the Nix version) and
#     the system `nix.conf`. A monitored read outside the tree, the store and
#     Nix's own reads keeps no record. The split exists because pure
#     evaluation still downloads a missing locked input, even with
#     `--offline` (measured), and a process edge may not fetch.
#   * MODE 2, anything else, is one `nix-eval` built-in that fetches what
#     the expression fetches (`netFetch`) and is never cacheable, so it
#     evaluates on every build.
#
# The last edge's output is the `drvPath`, with no newline, which the `"nix"`
# provisioning edge then realises.
# ---------------------------------------------------------------------------

const
  NixEvalEdgeSchema = "reprobuild.nix-eval.v1"
  NixEvalProvisionerName* = "nix-eval"
    ## The provisioner of a mode-2 `nix-eval` edge, a built-in.
  NixFlakeArchiveProvisionerName* = "nix-flake-archive"
    ## The provisioner of a mode-1 plan's fetch edge, a built-in.
  NixPureEvalEntropyJustification = "Nix draws randomness for its own " &
    "temporary names and connection state; a pure evaluation's result, the " &
    "derivation path, is a hash of the derivation it computes from the " &
    "flake tree and its locked inputs, so that randomness cannot reach it " &
    "(operator decision, 2026-11-29)"
  NixBuiltinEntropyJustification = "Nix draws randomness for its own " &
    "temporary names and connection state; the Nix language has no " &
    "randomness builtin, so it cannot reach the derivation path an " &
    "expression evaluates to or the list of locked store paths a flake " &
    "archive prints (operator decision, 2026-12-06)"
  NixDaemonNetworkEscapeHatch* = "Nix evaluates and realises through the " &
    "nix-daemon, which fetches and substitutes on its behalf; Nix's own " &
    "sandbox and substituter policy govern what the daemon reaches"
    ## The declared network escape hatch (Sandbox-And-Monitoring.md, "The
    ## declared network escape hatch (SRE-AREQ2)") of the process edges that
    ## run the host's Nix client: run-time `netDenied` enforcement covers
    ## the nix-daemon's socket, without which the client cannot evaluate or
    ## realise anything.
  NixRealiseEntropyJustification = "Nix draws randomness for its own " &
    "bookkeeping (temporary roots, connection state); the outputs are built " &
    "by the Nix daemon from the derivation, in its sandbox, so the client's " &
    "randomness cannot reach them, and the receipt holds only the realised " &
    "store paths and the NAR hashes the store registered for them " &
    "(operator decision, 2026-12-02)"
proc nixConfDir(): string =
  ## The directory Nix reads its system configuration from: `NIX_CONF_DIR`,
  ## else `/etc/nix`. The edges set it explicitly, so the configuration they
  ## bind is the one Nix reads.
  let fromEnv = getEnv("NIX_CONF_DIR")
  os.normalizedPath(
    if fromEnv.len > 0: absolutePath(fromEnv) else: "/etc/nix")

const
  NixRealisePassthroughEnv* = ["NIX_CONFIG", "NIX_REMOTE",
    "NIX_DAEMON_SOCKET_PATH", "NIX_STATE_DIR", "NIX_SSL_CERT_FILE",
    "SSL_CERT_FILE", "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY"]
    ## The host variables a `nix-realise` edge's closed launch passes
    ## (Edge-Derived-Identities.md §3.2, the amendment "configuration roots",
    ## item 10, as built): the inline configuration, the store Nix talks to
    ## and where its daemon listens, and the TLS roots and proxies a fetch
    ## the client makes uses. Each is bound by value in a published record.
  NixConfigRootLabel* = "nix-config"
    ## The configuration root of Nix's system configuration directory
    ## (`nixConfDir`): Edge-Derived-Identities.md §3.2, the amendment
    ## "configuration roots", item 4.
  NixUserConfigRootLabelPrefix* = "nix-user-config."
    ## Followed by `<i>`: the configuration root of the directory of the
    ## `i`-th file of Nix's user configuration list on this host
    ## (`nixUserConfigFiles`), counting from 0.
  NixUserConfigCredentials* = ["access-tokens.conf"]
    ## The credential files each Nix user root declares
    ## (`LogicalRoot.credentials`): bound by presence, never by content
    ## (Edge-Derived-Identities.md §3.2, the amendment "configuration
    ## roots", item 11, operator decision of 2026-12-05). A user
    ## configuration commonly `!include`s its access tokens from this file.

proc nixConfigurationRoots*(confDir: string;
                            userFiles: openArray[string] = []):
    seq[LogicalRoot] =
  ## The configuration roots of a Nix edge that reads the system
  ## configuration in `confDir` and the user files `userFiles`
  ## (`nixUserConfigFiles`): `nix-config` at `confDir`, then
  ## `nix-user-config.<i>` at the directory of the `i`-th user file. A
  ## directory already declared, by an earlier user file or as `confDir`,
  ## gets no second name: one root names it, and the key spells the file
  ## by that root.
  result = @[LogicalRoot(label: NixConfigRootLabel,
    path: os.normalizedPath(absolutePath(confDir)), kind: lrkTracked)]
  var seen = @[result[0].path]
  for i, file in userFiles:
    let dir = os.normalizedPath(absolutePath(parentDir(file)))
    if dir in seen:
      continue
    # A root names a configuration directory, nothing broader: a user file
    # kept directly in a home or a system directory (`NIX_USER_CONF_FILES=
    # ~/nix.conf`) would make that whole directory a root of the
    # invocation, rewriting every path text beneath it. Such a file gets no
    # root, so a read of it is outside every root and its record stays on
    # this host.
    if lastPathPart(dir) != "nix":
      continue
    seen.add(dir)
    result.add(LogicalRoot(label: NixUserConfigRootLabelPrefix & $i,
      path: dir, kind: lrkTracked, credentials: @NixUserConfigCredentials))

type
  NixEvalEdges* = object
    ## The edges that evaluate one expression file's `drvPath`, in
    ## dependency order: mode 1 is the `nix-flake-archive` fetch edge and
    ## the `nix-eval` process edge, mode 2 one `nix-eval` built-in.
    mode*: NixEvalMode
    actions*: seq[BuildAction]
    drvPathFile*: string
      ## The last action's first output: the `drvPath`, with no newline.
    outputsFile*: string
      ## A selector's only (`nixSelectorEvalEdges`): the last action's second
      ## output, the outputs the realisation takes (`*`, or names joined by
      ## commas). "" for an expression file, whose realisation takes every
      ## output.

proc nixEdgeEnvironment(confDir, dataHome: string): seq[string] =
  ## The environment entries every Nix edge runs with: the user's
  ## configuration isolated (`NixEvalEnvironment`), the system configuration
  ## directory named explicitly, and an empty data directory, so that no
  ## saved flake `nixConfig` answer applies (`NixEvalPinnedOptions`).
  @NixEvalEnvironment & @["NIX_CONF_DIR=" & confDir,
    "NIX_DATA_HOME=" & dataHome]

proc runHostNix(nix: string; args, environment: openArray[string];
                workingDir = ""; mergeStderr = true):
    tuple[output, errorOutput: string; exitCode: int] =
  ## Run the host's Nix with `hostNixEnvironment` (the caller's environment
  ## minus loader controls) overlaid with `environment` (`KEY=value`
  ## entries), in `workingDir` ("" is this process's), and return its output
  ## and the exit code. With `mergeStderr` the output is stdout and stderr
  ## merged and `errorOutput` is ""; without it, `output` is stdout alone and
  ## `errorOutput` is stderr, both drained at once.
  ## Uncontrolled deliberately: a built-in edge runs the developer's own Nix
  ## against the developer's own store, as the `"nix"` provisioner's helper
  ## does.
  let env = hostNixEnvironment()
  for entry in environment:
    let eq = entry.find('=')
    env[entry[0 ..< eq]] = entry[eq + 1 .. ^1]
  let options: set[ProcessOption] =
    if mergeStderr: {poStdErrToStdOut} else: {}
  var p = uncontrolledStartProcess(nix, args = args, env = env,
    workingDir = workingDir, options = options)
  try:
    if mergeStderr:
      result.output = drainStream(p.outputStream)
    else:
      (result.output, result.errorOutput) = drainStdoutAndStderr(p)
    result.exitCode = p.waitForExit()
  finally:
    p.close()

proc provisionProcessEnv*(action: BuildAction): StringTableRef =
  ## The environment a monitored built-in Nix edge's process runs with:
  ## `hostNixEnvironment`, then the monitor-shim seed, then the edge's own
  ## `env` (last write wins, so an explicit entry in the edge's `env` beats
  ## the seed).
  ##
  ## THE SEED. The engine's monitor driver at the head of `provisionArgv`
  ## (`provisionWrapperLen`) has to find `librepro_monitor_shim`. A process
  ## launched for an ordinary action gets `REPRO_MONITOR_SHIM_LIB` from
  ## `launchChildEnv`, resolved by `resolveMonitorShimLibForInstall`. This
  ## path used to pass only the caller's environment, which the daemon does
  ## not carry the variable in. The daemon runs a STAGED COPY of its image,
  ## with no `lib/` beside it, so io-mon's own discovery found nothing, and
  ## every daemon-hosted build that provisioned a Nix tool failed at once
  ## with "could not provision the C compiler" (2026-12-09). The seed is
  ## resolved the same way as for every other action, including the shim
  ## beside the declared original image, and is withheld when the edge's
  ## policy sets `suppressMonitorShimSeed`. Like `launchChildEnv`'s, it is a
  ## launch fact: the action's key does not contain it.
  result = hostNixEnvironment()
  if not action.dependencyPolicy.suppressMonitorShimSeed:
    let shimLib = resolveMonitorShimLibForInstall()
    if shimLib.len > 0:
      result["REPRO_MONITOR_SHIM_LIB"] = shimLib
  for entry in action.env:
    let eq = entry.find('=')
    result[entry[0 ..< eq]] = entry[eq + 1 .. ^1]

proc runProvisionProcess(action: BuildAction; workingDir = ""):
    tuple[output, errorOutput: string; exitCode: int] =
  ## Run a monitored built-in Nix edge's one process (Edge-Derived-Identities.md
  ## §5.3, the amendment "the built-in Nix edges, monitored", item 1): its
  ## `provisionArgv` as the engine hands it, wrapped in the engine's monitor
  ## driver or not, with `hostNixEnvironment` overlaid with the edge's own
  ## `env`, the composition the engine keys the variables it reads against
  ## (`actionEnvResolver`).
  ## Raises `ValueError`, running nothing, unless what follows the engine's
  ## driver (`provisionWrapperLen`) is exactly the process the edge's text
  ## describes (`nixBuiltinExpectedArgv`).
  ##
  ## `output` is Nix's stdout and `errorOutput` its stderr, read apart: the
  ## process runs with `--log-format internal-json`
  ## (`NixBuiltinLogFormatArgs`), so stderr is Nix's structured log, the one
  ## source of the URLs it fetched (`nixFetchedUrls`), and nothing printed
  ## on stdout can add a line to it.
  let expected = nixBuiltinExpectedArgv(action)
  if expected.len == 0:
    raise newException(ValueError, "the edge's text names no process this " &
      "host's Nix runs: " & action.id)
  let argv = if action.provisionArgv.len > 0: action.provisionArgv
             else: expected
  let cut = action.provisionWrapperLen
  if cut < 0 or cut >= argv.len or argv[cut .. ^1] != expected:
    raise newException(ValueError, "the edge's process is not the process " &
      "its text describes (" & expected.join(" ") & "): " & action.id)
  let env = provisionProcessEnv(action)
  var p = uncontrolledStartProcess(argv[0], args = argv[1 .. ^1], env = env,
    workingDir = workingDir, options = {})
  try:
    (result.output, result.errorOutput) = drainStdoutAndStderr(p)
    result.exitCode = p.waitForExit()
  finally:
    p.close()

const NixLogLinePrefix = "@nix "
  ## The prefix of each line of Nix's `internal-json` log
  ## (`nix/src/libutil/logging.cc`, `JSONLogger::write`).
const NixActFileTransfer = 101
  ## `ActivityType::actFileTransfer` (`nix/src/libutil/include/nix/util/logging.hh`):
  ## one activity per transfer, whose one field is the URL, credentials
  ## removed (`FileTransferRequest::displayUri`).

proc nixLogEntries(log: string): seq[JsonNode] =
  ## The JSON objects of Nix's `internal-json` log, one per `@nix ` line; a
  ## line of any other shape is not one.
  for line in log.splitLines():
    if not line.startsWith(NixLogLinePrefix):
      continue
    try:
      let node = parseJson(line[NixLogLinePrefix.len .. ^1])
      if node.kind == JObject:
        result.add(node)
    except CatchableError:
      discard

proc nixFetchedUrls*(log: string): seq[string] =
  ## The URL of every transfer Nix's `internal-json` log `log` reports: the
  ## one field of each activity start of type `actFileTransfer`. A URL is
  ## listed once, in the order first reported. Edge-Derived-Identities.md
  ## §5.3, the amendment "the built-in Nix edges, monitored", item 4, the
  ## decision of 2026-12-08.
  var seen: HashSet[string]
  for node in nixLogEntries(log):
    if node{"action"}.getStr() != "start" or
        node{"type"}.getInt(-1) != NixActFileTransfer:
      continue
    let fields = node{"fields"}
    if fields.isNil or fields.kind != JArray or fields.len == 0 or
        fields[0].kind != JString:
      continue
    let url = fields[0].getStr()
    if url.len > 0 and url notin seen:
      seen.incl(url)
      result.add(url)

proc stripAnsi(text: string): string =
  ## `text` without its ANSI SGR escapes (`ESC [ … m`), which Nix puts in a
  ## message to colour it.
  var i = 0
  while i < text.len:
    if text[i] == '\e' and i + 1 < text.len and text[i + 1] == '[':
      var j = i + 2
      while j < text.len and text[j] in {'0' .. '9', ';'}:
        inc j
      if j < text.len and text[j] == 'm':
        i = j + 1
        continue
    result.add(text[i])
    inc i

proc nixLogText*(log: string): string =
  ## Nix's `internal-json` log `log` as the text its default logger would
  ## have printed for an error report: each message, uncoloured, and each
  ## line that is not a log entry as it is.
  var lines: seq[string]
  for line in log.splitLines():
    if not line.startsWith(NixLogLinePrefix):
      if line.strip().len > 0:
        lines.add(line)
      continue
    try:
      let node = parseJson(line[NixLogLinePrefix.len .. ^1])
      if node.kind == JObject and node{"action"}.getStr() == "msg":
        lines.add(stripAnsi(node{"msg"}.getStr()))
    except CatchableError:
      lines.add(line)
  lines.join("\n")

proc nixRunReport(run: tuple[output, errorOutput: string; exitCode: int]):
    string =
  ## What a failed built-in Nix edge reports: Nix's messages, then its
  ## stdout.
  let text = nixLogText(run.errorOutput)
  let output = run.output.strip()
  if text.len > 0 and output.len > 0: text & "\n" & output
  elif text.len > 0: text
  else: output

proc resetEmptyDir(dir: string) =
  ## Make `dir` an empty directory: a built-in Nix edge's data directory is
  ## emptied before every run, as the process edge's scratch directory is.
  if dir.len == 0 or not dir.isAbsolute:
    raise newException(ValueError,
      "a Nix edge's data directory must be absolute: " & dir)
  if symlinkExists(dir):
    removeFile(dir)
  elif dirExists(dir):
    removeDir(dir)
  createDir(dir)

proc nixEdgeSpec(action: BuildAction): JsonNode =
  ## The JSON object a `nix-eval` or `nix-flake-archive` edge carries in its
  ## text.
  try:
    result = parseJson(action.builtinText)
  except CatchableError as err:
    raise newException(ValueError, "the edge's text is not JSON (" &
      err.msg & "): " & action.id)
  if result.kind != JObject or result{"schema"}.getStr() != NixEvalEdgeSchema:
    raise newException(ValueError,
      "the edge's text is not a " & NixEvalEdgeSchema & " object: " &
      action.id)

proc executeNixFlakeArchiveEdge*(action: BuildAction): ActionResult
    {.gcsafe.} =
  ## The `"nix-flake-archive"` provisioner's executor: copy a pure locked
  ## flake's inputs into the store, and write the store path of each, one per
  ## line, as the receipt. The run ledger roots what the receipt names, and
  ## re-runs this edge when one of them is collected.
  result = ActionResult(id: action.id, launched: true,
    runQuotaBackend: "provision-" & NixFlakeArchiveProvisionerName,
    dependencyPolicyKind: action.dependencyPolicy.kind)
  try:
    {.cast(gcsafe).}:
      let spec = nixEdgeSpec(action)
      let flakeDir = spec{"flakeDir"}.getStr()
      if action.outputs.len != 1 or flakeDir.len == 0:
        raise newException(ValueError, "a " & NixFlakeArchiveProvisionerName &
          " edge names one flake and one receipt: " & action.id)
      let dataHome = spec{"dataHome"}.getStr()
      resetEmptyDir(dataHome)
      let run = runProvisionProcess(action)
      if run.exitCode != 0:
        raise newException(OSError, "tool-resolution failed: nix flake " &
          "archive of " & flakeDir & " failed (exit " & $run.exitCode &
          "): " & nixRunReport(run))
      # The result is on stdout, the last line that has the result's
      # shape.
      var inputs: seq[string]
      var parsed = false
      for line in run.output.splitLines():
        if line.startsWith("{\"inputs\":"):
          try:
            inputs = nixFlakeArchiveInputs(line)
            parsed = true
          except NixEvalError:
            discard
      if not parsed:
        raise newException(OSError, "tool-resolution failed: nix flake " &
          "archive of " & flakeDir & " printed no result: " &
          nixRunReport(run))
      # The edges this executor serves name absolute outputs
      # (`nixEvalEdges`).
      publishBuiltinFileOutput(action.outputs[0],
        inputs.join("\n") & (if inputs.len > 0: "\n" else: ""))
      result.nixFetchedUrls = nixFetchedUrls(run.errorOutput)
      result.status = asSucceeded
      result.exitCode = 0
      result.evidence = PathSetEvidence(declaredInputs: action.inputs,
        declaredOutputs: action.outputs)
  except CatchableError as err:
    {.cast(gcsafe).}:
      lastProvisionError = err
    result.status = asFailed
    result.exitCode = 1
    result.stderr = err.msg

proc evaluateNixSelector(action: BuildAction; spec: JsonNode): seq[string] =
  ## The selector half of `executeNixEvalEdge`: write the selector's
  ## derivation path, and the outputs its realisation takes, evaluated from
  ## the workspace it is resolved against (`nixSelectorEvalArgs`). The
  ## outputs are the selector's own specification when it carries one
  ## (`^out,bin`, `^*`), and otherwise the ones `nix build` would realise
  ## for it.
  ##
  ## THE CLIENT'S NIX CONFIGURATION, AS THE HELPER USES IT. A selector is
  ## fetched as well as evaluated, and the configuration carries the
  ## credentials a private flake's fetch presents (`access-tokens`) and the
  ## registry an indirect reference resolves through. The `"nix"` helper ran
  ## selectors with the requesting client's configuration for that reason, so
  ## this edge does too; its data directory is still its own and empty, and
  ## the settings that could undo a pure evaluation are pinned on the command
  ## line (`NixSelectorEvalPinnedOptions`).
  ##
  ## Returns the URLs Nix reported fetching (`nixFetchedUrls`).
  let selector = spec{"selector"}.getStr()
  let workspaceRoot = spec{"workspaceRoot"}.getStr()
  let outputsSpec = spec{"outputs"}.getStr()
  if action.outputs.len != 2 or selector.len == 0 or workspaceRoot.len == 0 or
      (outputsSpec.len > 0 and not isNixOutputsSpec(outputsSpec)):
    raise newException(ValueError, "a " & NixEvalProvisionerName &
      " edge for a selector names one selector, its workspace, at most one " &
      "well-formed output specification, and two outputs: " & action.id)
  for output in action.outputs:
    createDir(parentDir(output))
  let dataHome = spec{"dataHome"}.getStr()
  resetEmptyDir(dataHome)
  let run = runProvisionProcess(action, workspaceRoot)
  let evaluated =
    try:
      if run.exitCode != 0:
        raise newException(NixEvalError, "exit " & $run.exitCode)
      nixSelectorEvalResult(run.output)
    except NixEvalError as err:
      raise newException(OSError, "tool-resolution failed: nix evaluation " &
        "of the selector " & selector & " (from " & workspaceRoot &
        ") failed (" & err.msg & "): " & nixRunReport(run))
  publishBuiltinFileOutput(action.outputs[0], evaluated.drvPath)
  publishBuiltinFileOutput(action.outputs[1],
    if outputsSpec.len > 0: outputsSpec else: evaluated.outputs.join(","))
  nixFetchedUrls(run.errorOutput)

proc executeNixEvalEdge*(action: BuildAction): ActionResult {.gcsafe.} =
  ## The `"nix-eval"` provisioner's executor: write the `drvPath` of a mode-2
  ## expression, or of a selector (`evaluateNixSelector`). An expression's
  ## edge is never cacheable, so it runs on every build; a selector's is
  ## cacheable only when the selector is content-locked.
  result = ActionResult(id: action.id, launched: true,
    runQuotaBackend: "provision-" & NixEvalProvisionerName,
    dependencyPolicyKind: action.dependencyPolicy.kind)
  try:
    {.cast(gcsafe).}:
      let spec = nixEdgeSpec(action)
      if spec{"selector"}.getStr().len > 0:
        result.nixFetchedUrls = evaluateNixSelector(action, spec)
        result.status = asSucceeded
        result.exitCode = 0
        result.evidence = PathSetEvidence(declaredInputs: action.inputs,
          declaredOutputs: action.outputs)
        return
      let expressionFile = spec{"expressionFile"}.getStr()
      if action.outputs.len != 1 or expressionFile.len == 0:
        raise newException(ValueError, "a " & NixEvalProvisionerName &
          " edge names one expression file and one output: " & action.id)
      let output = action.outputs[0]
      createDir(parentDir(output))
      # `--write-to` refuses a path that exists.
      if fileExists(output) or symlinkExists(output):
        removeFile(output)
      let dataHome = spec{"dataHome"}.getStr()
      resetEmptyDir(dataHome)
      # An empty fetcher cache on every run (the amendment "the built-in Nix
      # edges, monitored", item 3): a fetch by URL alone then reaches the
      # network every time, which the monitor sees, instead of being served
      # from a cache the edge ignores.
      let cacheHome = spec{"cacheHome"}.getStr()
      if cacheHome.len == 0:
        raise newException(ValueError, "a " & NixEvalProvisionerName &
          " edge for an expression names its scratch cache home: " &
          action.id)
      resetEmptyDir(cacheHome)
      let run = runProvisionProcess(action)
      if run.exitCode != 0 or not fileExists(output):
        raise newException(OSError, "tool-resolution failed: nix eval of " &
          expressionFile & " failed (exit " & $run.exitCode & "): " &
          nixRunReport(run))
      let drv = readFile(output)
      if not (drv.startsWith(PortableNixStoreDir & "/") and
          drv.endsWith(".drv")):
        raise newException(OSError, "tool-resolution failed: nix eval of " &
          expressionFile & " wrote no derivation path: " & drv)
      result.nixFetchedUrls = nixFetchedUrls(run.errorOutput)
      result.status = asSucceeded
      result.exitCode = 0
      result.evidence = PathSetEvidence(declaredInputs: action.inputs,
        declaredOutputs: action.outputs)
  except CatchableError as err:
    {.cast(gcsafe).}:
      lastProvisionError = err
    result.status = asFailed
    result.exitCode = 1
    result.stderr = err.msg

proc nixBuildOutputPaths*(json, drv, outputs: string): seq[string] =
  ## The store paths `nix build --json` reported on stdout for `drv^outputs`,
  ## in the order Nix reported them, and nothing else. `outputs` is `*` or
  ## output names joined by commas.
  ##
  ## Raises `ValueError` for anything that is not exactly that derivation's
  ## requested outputs: not one result, another derivation, an output not
  ## requested or one missing, or a path that is not the output's store path.
  ## Nix names an output `<drv name>` for `out` and `<drv name>-<output>`
  ## otherwise, so a path whose name does not follow from the derivation's is
  ## refused too: a closure path (a dependency Nix fetched) can never pass.
  let node =
    try: parseJson(json)
    except JsonParsingError, ValueError:
      raise newException(ValueError, "not the JSON `nix build --json` " &
        "writes: " & getCurrentExceptionMsg() & ": " & json.strip())
  if node.kind != JArray or node.len != 1 or node[0].kind != JObject:
    raise newException(ValueError, "expected one build result, got: " &
      json.strip())
  let entry = node[0]
  let reported = entry{"drvPath"}.getStr()
  if reported != drv:
    raise newException(ValueError, "the result is for " &
      (if reported.len > 0: reported else: "no derivation") & ", not " & drv)
  let outs = entry{"outputs"}
  if outs.isNil or outs.kind != JObject or outs.len == 0:
    raise newException(ValueError, "the result for " & drv &
      " names no outputs")
  let wanted =
    if outputs == "*": newSeq[string]()
    else: outputs.split(',')
  let storePrefix = PortableNixStoreDir & "/"
  let drvBase = drv.extractFilename
  # `<hash>-<name>.drv`: the name follows the 32-character hash and its dash.
  let drvName =
    if drvBase.len > 33 and drvBase[32] == '-':
      drvBase[33 ..< drvBase.len - ".drv".len]
    else:
      raise newException(ValueError, "not a derivation path: " & drv)
  for name, value in outs:
    if wanted.len > 0 and name notin wanted:
      raise newException(ValueError, "output " & name & " of " & drv &
        " was not requested (" & outputs & ")")
    if value.kind != JString:
      raise newException(ValueError, "output " & name & " of " & drv &
        " has no store path")
    let path = value.getStr()
    let base = path.extractFilename
    let expectedName =
      if name == "out": drvName else: drvName & "-" & name
    if not path.startsWith(storePrefix) or
        path.len <= storePrefix.len or
        '/' in path[storePrefix.len .. ^1] or
        base.len <= 33 or base[32] != '-' or
        base[33 .. ^1] != expectedName:
      raise newException(ValueError, "output " & name & " of " & drv &
        " is not that output's store path: " & path)
    if path in result:
      raise newException(ValueError, "output " & name & " of " & drv &
        " repeats " & path)
    result.add(path)
  for name in wanted:
    if outs{name}.isNil:
      raise newException(ValueError, "output " & name & " of " & drv &
        " is missing from the result")

proc runNixRealise*(drvPathFile, outputsFile, executable, receipt,
                    nix: string): int =
  ## The process of a Nix tool's `nix-realise` edge (``repro internal
  ## nix-realise``, run by the graph helper image under the monitor): realise
  ## the derivation its evaluation wrote, then write the receipt, each output
  ## by store path and the NAR hash this store holds (`repro_core/
  ## nix_receipt`), the output holding `executable` first.
  ##
  ## Edge-Derived-Identities.md §5.4, the amendment "5b", approved by the
  ## operator on 2026-12-02. `nix build` asks the Nix daemon to build the
  ## derivation (`BuildPathsWithResults`, measured). Under `sandbox = true`
  ## the builder reads only the closure the derivation names, and the edge's
  ## key binds that derivation, so the engine trusts this process's
  ## connection to the daemon socket exactly when the store's realisation
  ## policy keeps a record (`nixRealiseEndpoints`).
  ##
  ## The outputs are `outputsFile`'s (`*`, or names joined by commas), or
  ## every output when it is "". Returns 0, or raises with what failed.
  let drv =
    try: readFile(drvPathFile).strip()
    except IOError, OSError:
      raise newException(OSError, "cannot read the derivation path the " &
        "evaluation wrote, " & drvPathFile & ": " & getCurrentExceptionMsg())
  if not (drv.startsWith(PortableNixStoreDir & "/") and
      drv.endsWith(".drv")) or '\n' in drv:
    raise newException(ValueError, drvPathFile &
      " does not hold a derivation path: " & drv)
  var outputs = "*"
  if outputsFile.len > 0:
    outputs =
      try: readFile(outputsFile).strip()
      except IOError, OSError:
        raise newException(OSError, "cannot read the outputs the " &
          "evaluation wrote, " & outputsFile & ": " & getCurrentExceptionMsg())
    if not isNixOutputsSpec(outputs):
      raise newException(ValueError, outputsFile &
        " does not hold an output specification: " & outputs)
  # The outputs are read from `--json` on stdout alone. Nix's progress goes
  # to stderr, and on a store that has to fetch the closure it lists every
  # path it will fetch, one store path per line. When that was merged into
  # the output and read as the realisation, a cold store's receipt named the
  # whole closure, and the unwrapped `gcc-*` (which sorts before
  # `gcc-wrapper-*` and also holds `bin/gcc`) went first, and the recipe
  # compile linked with the unwrapped compiler (`cannot find Scrt1.o`).
  let run = runHostNix(nix, ["--extra-experimental-features", "nix-command",
    "build", "--no-link", "--json", "--", drv & "^" & outputs], [],
    mergeStderr = false)
  if run.exitCode != 0:
    raise newException(OSError, "nix build of " & drv & "^" & outputs &
      " failed (exit " & $run.exitCode & "): " &
      (run.errorOutput.strip() & "\n" & run.output.strip()).strip())
  var outPaths =
    try: nixBuildOutputPaths(run.output, drv, outputs)
    except ValueError:
      raise newException(OSError, "nix build of " & drv & "^" & outputs &
        " did not report that derivation's outputs: " &
        getCurrentExceptionMsg())
  # The output holding the executable goes first. When the first output
  # already holds it, nothing moves: an executable path present in two
  # outputs (`bin/` in both `out` and `bin`) keeps the order Nix printed.
  if executable.len > 0 and not fileExists(outPaths[0] / executable):
    for i in 1 ..< outPaths.len:
      if fileExists(outPaths[i] / executable):
        let holder = outPaths[i]
        outPaths.delete(i)
        outPaths.insert(holder, 0)
        break
  # The NAR hashes are asked of the same Nix that realised the outputs, the
  # edge's declared input, not whichever `nix` is first on `PATH`.
  let text = formatNixReceipt(nixReceiptEntries(outPaths,
    newNixStoreIdentities(nix = nix)))
  createDir(parentDir(receipt))
  # Written whole, then renamed: a reader never sees half a receipt.
  let staging = receipt & ".tmp-" & $getCurrentProcessId()
  try:
    writeFile(staging, text)
    moveFile(staging, receipt)
  except CatchableError:
    discard tryRemoveFile(staging)
    raise
  0

proc registerNixEvaluationProvisioners*() =
  ## Install the `"nix-eval"` and `"nix-flake-archive"` executors on this
  ## thread, as `registerTarballProvisioner` does for its own.
  registerForeignProvisionExecutor(NixEvalProvisionerName, executeNixEvalEdge)
  registerForeignProvisionExecutor(NixFlakeArchiveProvisionerName,
    executeNixFlakeArchiveEdge)

registerNixEvaluationProvisioners()

proc nixEvalEdges*(expressionFile, storeRoot: string;
                   nix = hostNixExecutable()): NixEvalEdges =
  ## The edges that evaluate `expressionFile`'s `drvPath`, with their outputs
  ## under `storeRoot`'s provisioning state. Raises `OSError` when the host
  ## has no Nix.
  if nix.len == 0:
    raise newException(OSError,
      "tool-resolution failed: a nixPackage expressionFile is evaluated by " &
      "the host's Nix, and there is no nix on PATH (or " &
      "REPRO_FOREIGN_ENV_NIX): " & expressionFile)
  var plan = nixEvalPlan(expressionFile)
  let system = nixHostSystem()
  let identity = digestHex(weakFingerprintFromText(NixEvalEdgeSchema &
    ".identity\0" & plan.expressionFile & "\0" & system))
  let stem = safeIdSegment(lastPathPart(parentDir(plan.expressionFile))) &
    "." & identity[0 .. 11]
  let store = os.normalizedPath(absolutePath(storeRoot))
  let state = provisioningStateRoot(store)
  # A tool store inside the flake would make the flake's own tree hold the
  # engine's cache of this edge: its membership would change after every run,
  # and Nix would copy the store into itself. Such a flake is re-evaluated.
  # Compared after resolving links, so no spelling of either gets past it.
  proc resolved(path: string): string =
    var probe = path
    var tail = ""
    while probe.len > 1 and not dirExists(probe):
      tail = lastPathPart(probe) / tail
      probe = parentDir(probe)
    let base = try: expandFilename(probe) except OSError: probe
    os.normalizedPath(if tail.len > 0: base / tail else: base)
  let resolvedStore = resolved(store)
  let resolvedFlake = resolved(plan.flakeDir)
  if plan.mode == nemPureFlake and (resolvedStore == resolvedFlake or
      resolvedStore.startsWith(resolvedFlake & "/")):
    plan = NixEvalPlan(mode: nemReEvaluated,
      expressionFile: plan.expressionFile,
      reason: "the tool store " & store & " is inside the flake " &
        plan.flakeDir & ", so it is re-evaluated on every build")
  # A pure evaluation runs with no network, so that a hash-locked fetch in an
  # expression either arrives through the daemon by its hash or fails. A host
  # that cannot isolate it re-evaluates every build.
  var isolator = ""
  if plan.mode == nemPureFlake:
    let probe = hostNixEvalIsolator(nix)
    if probe.executable.len == 0:
      plan = NixEvalPlan(mode: nemReEvaluated,
        expressionFile: plan.expressionFile,
        reason: probe.reason & ", so it is re-evaluated on every build")
    else:
      isolator = probe.executable
  # A pure locked flake that stays in mode 1 is evaluated by the host's Nix
  # by its store path, or not at all: the engine refuses the edge at grading
  # otherwise (`isNixPureFlakeEvalEdge`), after everything before it was
  # built. Refused here, when this tool's edges are planned, before any of
  # them exists, and only after the fallbacks to mode 2 that §5.3 specifies
  # (above: a tool store inside the flake, a host that cannot isolate). A Nix
  # outside the store is not one. A caller that plans a command's own tools
  # ends there; the collectors that gather tool edges into a larger graph
  # (`bootstrapToolGraphEdges`, `bootstrapCompilerGraphEdges`) leave this
  # tool out and go on, and may run other tools' edges first.
  if plan.mode == nemPureFlake:
    let refusal = nixPureFlakeEvalNixRefusal(nix, plan.expressionFile)
    if refusal.len > 0:
      raise newException(OSError, refusal)
  result.mode = plan.mode
  let evalId = "nix-eval." & stem
  result.drvPathFile = state / "nix-eval" / (evalId & ".drvpath")
  # Each edge's own empty data directory, emptied before every run: the
  # process edge's is a scratch directory, and the built-ins recreate theirs.
  let dataHome = state / "nix-eval" / (evalId & ".data-home")
  # The system configuration, bound by content: `nix.conf` and every file it
  # includes. The files it names that do not exist are bound by name, in the
  # weak fingerprint, with the configuration directory and the store
  # directory (a different store directory is a different `drvPath`).
  let confDir = nixConfDir()
  let conf =
    try: nixConfigFiles(confDir)
    except IOError, OSError:
      raise newException(OSError, "tool-resolution failed: cannot read " &
        "the Nix configuration under " & confDir & " (" &
        getCurrentExceptionMsg() & "), which every evaluation of " &
        plan.expressionFile & " reads")
  var common = @[nix] & conf.present
  let environment = nixEdgeEnvironment(confDir, dataHome)
  let hostFacts = "\0" & system & "\0" & confDir & "\0" &
    conf.absent.join("\n") & "\0" & nixStoreDir()
  case plan.mode
  of nemPureFlake:
    let lock = plan.flakeDir / "flake.lock"
    let archiveId = "nix-flake-archive." & stem
    let receipt = state / "nix-eval" / (archiveId & ".inputs")
    let archiveArgv = nixFlakeArchiveArgv(nix, plan.flakeDir,
      hostNixBuiltinIsolator())
    var archive = builtinAction(bakForeignProvision, archiveId,
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      cwd = store,
      inputs = common & @[lock],
      outputs = [receipt],
      commandStatsId = "repro nix flake archive edge",
      cacheable = true,
      weakFingerprint = weakFingerprintFromText(NixEvalEdgeSchema &
        "\0archive\0" & plan.flakeDir & hostFacts & "\0" &
        archiveArgv.join("\0")),
      actionCachePolicy = ffpChecksum,
      text = $(%*{"schema": NixEvalEdgeSchema, "nix": nix,
        "flakeDir": plan.flakeDir, "confDir": confDir,
        "dataHome": state / "nix-eval" / (archiveId & ".data-home")}),
      networkMode = netFetch,
      netDestinations = ["nix://path:" & plan.flakeDir])
    archive.argv = @[NixFlakeArchiveProvisionerName, "path:" & plan.flakeDir]
    # Monitored where a monitor is wired (Edge-Derived-Identities.md §5.3,
    # the amendment "the built-in Nix edges, monitored"); unmonitored it
    # keeps its record on its declared inputs, as before, because its
    # receipt lists the inputs `flake.lock` locks.
    archive.provisionArgv = archiveArgv
    # The overlay its process runs with, keyed as it runs.
    archive.env = nixEdgeEnvironment(confDir,
      state / "nix-eval" / (archiveId & ".data-home"))
    # Operator decision, 2026-12-06, scoped to this edge and the `nix` image
    # (the amendment "the built-in Nix edges, monitored", item 6).
    archive.entropyBlessedImages = @[EntropyBlessedTool(image: "nix",
      spec: "Edge-Derived-Identities.md §5.3",
      justification: NixBuiltinEntropyJustification)]
    archive.dependencyPolicy = DependencyGatheringPolicy(
      kind: dgAutomaticMonitor, ignoredInputPrefixes: nixOwnReadRoots())
    var eval = action(evalId,
      nixPureFlakeEvalArgv(nix, plan.flakeDir, result.drvPathFile, isolator,
        system),
      cwd = store,
      inputs = common & @[isolator, lock, receipt],
      outputs = [result.drvPathFile],
      commandStatsId = "repro nix eval edge",
      cacheable = true,
      # The tree's `lastModified` and executable bits, which the evaluation
      # can see and its tree evidence (contents, names) does not carry.
      weakFingerprint = weakFingerprintFromText(NixEvalEdgeSchema &
        "\0pure-flake\0" & plan.installable & hostFacts & "\0" &
        nixPureFlakeTreeStamp(plan.flakeDir)),
      # Operator decision, 2026-11-29, scoped to
      # this edge and to the `nix` image: Nix's own randomness does not reach
      # the derivation path a pure evaluation computes. The isolator execs
      # Nix in its own pid, so a monitor's capture names `nix` for the pid
      # that draws.
      entropyBlessedImages = [EntropyBlessedTool(image: "nix",
        spec: "Edge-Derived-Identities.md §5.3",
        justification: NixPureEvalEntropyJustification)],
      actionCachePolicy = ffpChecksum,
      dependencyPolicy = DependencyGatheringPolicy(
        kind: dgRecognizedFormatValidatedByMonitor,
        completeness: decComplete,
        recognizedReports: @[RecognizedDependencyReportSpec(
          formatName: DependencyFormatName(NixPureFlakeFormatName),
          outputs: @[ExpectedDependencyFile(logicalName: "flake",
            path: plan.flakeDir, required: true)],
          completeness: decComplete)],
        ignoredInputPrefixes: nixOwnReadRoots()),
      env = environment,
      governingLockIdentity = lockIdentityOutsideSolvedGraph())
    eval.networkEscapeHatch = NixDaemonNetworkEscapeHatch
    # `--write-to` refuses a path that exists, so the previous run's output
    # is removed before this one.
    var evalEdge = eval
    evalEdge.removeBeforeRun = @[result.drvPathFile]
    # Emptied by the engine before every run, and never evidence.
    evalEdge.scratchDirs = @[dataHome]
    result.actions = @[archive, evalEdge]
  of nemReEvaluated:
    let cacheHome = state / "nix-eval" / (evalId & ".cache-home")
    let evalArgv = nixExpressionEvalArgv(nix, plan.expressionFile,
      result.drvPathFile, hostNixBuiltinIsolator())
    var eval = builtinAction(bakForeignProvision, evalId,
      governingLockIdentity = lockIdentityOutsideSolvedGraph(),
      cwd = store,
      inputs = common & @[plan.expressionFile],
      outputs = [result.drvPathFile],
      commandStatsId = "repro nix eval edge",
      # Cacheable only from a monitored run (Edge-Derived-Identities.md §5.3,
      # the amendment "the built-in Nix edges, monitored", item 7): what the
      # monitor saw it read is its key. Unmonitored, no record is kept.
      cacheable = true,
      weakFingerprint = weakFingerprintFromText(NixEvalEdgeSchema &
        "\0re-evaluated\0" & plan.expressionFile & hostFacts & "\0" &
        evalArgv.join("\0")),
      actionCachePolicy = ffpChecksum,
      text = $(%*{"schema": NixEvalEdgeSchema, "nix": nix,
        "expressionFile": plan.expressionFile, "confDir": confDir,
        "dataHome": dataHome, "cacheHome": cacheHome}),
      networkMode = netFetch,
      netDestinations = ["nix://" & plan.expressionFile])
    eval.argv = @[NixEvalProvisionerName, plan.expressionFile]
    eval.provisionArgv = evalArgv
    # The overlay its process runs with, keyed as it runs: the edge's own
    # empty data and fetcher-cache homes (item 3).
    eval.env = nixEdgeEnvironment(confDir, dataHome) &
      @["XDG_CACHE_HOME=" & cacheHome]
    eval.provisionMonitorRequired = true
    # Operator decision, 2026-12-06, scoped to this edge and the `nix` image
    # (the amendment "the built-in Nix edges, monitored", item 6).
    eval.entropyBlessedImages = @[EntropyBlessedTool(image: "nix",
      spec: "Edge-Derived-Identities.md §5.3",
      justification: NixBuiltinEntropyJustification)]
    eval.dependencyPolicy = DependencyGatheringPolicy(
      kind: dgAutomaticMonitor,
      ignoredInputPrefixes: nixExpressionOwnReadRoots(cacheHome))
    # Emptied before every run, and never evidence.
    eval.scratchDirs = @[dataHome, cacheHome]
    result.actions = @[eval]
  # Every edge here reads Nix's system configuration, and declares it as
  # the `nix-config` root (Edge-Derived-Identities.md §3.2, the amendment
  # "configuration roots", item 3): its files are keyed by content under
  # that name, wherever this host keeps them.
  for edge in result.actions.mitems:
    edge.configurationRoots = nixConfigurationRoots(confDir)

proc nixSelectorEvalEdges*(selector, workspaceRoot, storeRoot: string;
                           nix = hostNixExecutable()): NixEvalEdges =
  ## The `nix-eval` edge of a flake selector (Edge-Derived-Identities.md
  ## §5.1): it writes the selector's derivation path, which the
  ## `nix-realise` edge is keyed by, and the outputs that realisation takes.
  ## One built-in, `executeNixEvalEdge`'s selector half, run from
  ## `workspaceRoot`, the directory the selector is resolved against.
  ## Raises `OSError` when the host has no Nix.
  ##
  ## NEVER CACHED (§5.3 mode 2). What a selector evaluates is not in any key
  ## this edge could have: the registry an indirect reference resolves
  ## through, a branch tip, the flake's own unlocked inputs, the user's Nix
  ## configuration. A `narHash` on the reference fixes only the flake's own
  ## tree. So the evaluation runs on every build, and the realisation is
  ## served whenever the derivation is unchanged. It is cheap: Nix's
  ## evaluation cache, keyed by the locked flake, answers an unchanged flake
  ## (`NixSelectorEvalPinnedOptions`).
  if nix.len == 0:
    raise newException(OSError,
      "tool-resolution failed: a nixPackage selector is evaluated by the " &
      "host's Nix, and there is no nix on PATH (or REPRO_FOREIGN_ENV_NIX): " &
      selector)
  let installable = nixSelectorInstallable(selector)
  # The selector's own output specification (`^bin`, `^*`), or "" for the
  # outputs `nix build` would choose, which the evaluation reports.
  let outputsSpec = nixSelectorOutputsSpec(selector)
  if outputsSpec.len > 0 and not isNixOutputsSpec(outputsSpec):
    raise newException(ValueError, "tool-resolution failed: the selector " &
      selector & " names its outputs as " & outputsSpec & ", which is not " &
      "`*` or output names separated by commas")
  let system = nixHostSystem()
  # Identified with the workspace the selector is resolved against (`.#…`
  # names that workspace's flake), and with the outputs it asks for, which
  # are part of what this edge writes.
  let identity = digestHex(weakFingerprintFromText(NixEvalEdgeSchema &
    ".selector.identity\0" & installable & "\0" & outputsSpec & "\0" &
    workspaceRoot & "\0" & system))
  let stem = "selector." & identity[0 .. 11]
  let store = os.normalizedPath(absolutePath(storeRoot))
  let state = provisioningStateRoot(store)
  let evalId = "nix-eval." & stem
  result.mode = nemReEvaluated
  result.drvPathFile = state / "nix-eval" / (evalId & ".drvpath")
  result.outputsFile = state / "nix-eval" / (evalId & ".outputs")
  let dataHome = state / "nix-eval" / (evalId & ".data-home")
  var eval = builtinAction(bakForeignProvision, evalId,
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = store,
    inputs = @[nix],
    outputs = [result.drvPathFile, result.outputsFile],
    commandStatsId = "repro nix eval edge",
    cacheable = false,
    weakFingerprint = weakFingerprintFromText(NixEvalEdgeSchema &
      "\0selector\0" & installable & "\0" & outputsSpec & "\0" &
      workspaceRoot & "\0" & system & "\0" & nixStoreDir()),
    actionCachePolicy = ffpChecksum,
    text = $(%*{"schema": NixEvalEdgeSchema, "nix": nix,
      "selector": installable, "outputs": outputsSpec,
      "workspaceRoot": workspaceRoot, "dataHome": dataHome}),
    networkMode = netFetch,
    netDestinations = ["nix://" & installable])
  eval.argv = @[NixEvalProvisionerName, installable]
  # Monitored, never cached (Edge-Derived-Identities.md §5.3, the amendment
  # "the built-in Nix edges, monitored", item 7).
  eval.provisionArgv = nixSelectorEvalArgv(nix, installable,
    hostNixBuiltinIsolator())
  eval.env = @["NIX_DATA_HOME=" & dataHome]
  eval.dependencyPolicy = DependencyGatheringPolicy(
    kind: dgAutomaticMonitor, ignoredInputPrefixes: nixOwnReadRoots())
  result.actions = @[eval]

const NixToolProvisionEdgeSchema = "reprobuild.nix-tool-provision.v3"
  ## v2: the receipt carries each output's NAR hash (`repro_core/nix_receipt`).
  ## A v1 record's receipt names paths only, so it is not served.
  ## v3: the receipt names only the derivation's outputs (`runNixRealise`
  ## reads `nix build --json`). A v2 record realised on a store that had to
  ## fetch the closure names every fetched path, and its first path can be
  ## the unwrapped compiler, so it is not served.

proc nixToolProvisionEdgeId(useDef: InterfaceToolUse;
                            plan: NixAcquisitionPlan): string =
  ## Distinct from ``addNixProvisionEdge``'s ``nix-provision.`` ids: an
  ## extractor edge resolves its selector from the tool store, this edge from
  ## the project's working directory, and the two must not share a receipt.
  let identity = provisionEdgeIdentity(NixProvisionerName,
    useDef.packageSelector, plan.declaredExecutablePath)
  "nix-tool-provision." & safeIdSegment(useDef.packageSelector) & "." &
    identity[0 .. 11]

proc nixToolProvisionReceipt(useDef: InterfaceToolUse;
                             storeRoot: string): string =
  ## The receipt path of ``useDef``'s Nix provisioning edge in ``storeRoot``,
  ## or "" when there is no store (see ``resolveNixTool``).
  if storeRoot.len == 0:
    return ""
  let plan = nixAcquisitionPlan(useDef)
  provisioningStateRoot(absolutePath(storeRoot)) / "receipts" /
    (nixToolProvisionEdgeId(useDef, plan) & ".receipt")

proc nixToolProvisioningEdges*(useDef: InterfaceToolUse; storeRoot: string;
                               workspaceRoot = getCurrentDir();
                               allOutputs = false;
                               realiseSetting = none(NixRealiseSetting);
                               receiptPath = ""):
    ProvisioningEdges =
  ## The provisioning subgraph that realizes ``useDef`` from its
  ## ``nixPackage`` pin (Edge-Derived-Identities.md §5.1): its ``nix-eval``
  ## edges, which write the derivation path (``nixEvalEdges`` for an
  ## ``expressionFile``, ``nixSelectorEvalEdges`` for a selector), then the
  ## ``"nix"`` edge, the ``nix-realise`` of that ``drvPath``, last.
  ## ``workspaceRoot`` is the directory the selector is resolved against.
  ## A selector's realisation takes the outputs its evaluation reports: the
  ## selector's own ``^…``, else the ones ``nix build`` would realise.
  ## ``allOutputs`` asks for every output (``^*``), for a package whose
  ## executable is not in its default outputs. An expression file's
  ## realisation takes every output (``<drvPath>^*``). Raises the plan's own
  ## errors (no ``nixPackage`` metadata, an incomplete one) before any edge
  ## exists.
  ##
  ## ``realiseSetting`` is the store's sandbox setting the realisation is
  ## keyed by: ``hostNixRealiseSetting()`` when none is given (tests pass
  ## one).
  ##
  ## ``receiptPath`` is where the realisation writes its receipt, the edge's
  ## one output; by default the tool's receipt under ``storeRoot``. A caller
  ## that keeps its receipts elsewhere (the dev-env activation) passes it
  ## here: the realisation is a process that writes the receipt its argv
  ## names, so declaring another output afterwards would leave that output
  ## unwritten and the edge's argv unlike the one the engine trusts. The
  ## edge's id does not depend on it: a caller that passes one gives the
  ## edge an id of its own, as the dev-env does.
  let plan = nixAcquisitionPlan(useDef)
  let id = nixToolProvisionEdgeId(useDef, plan)
  let receipt =
    if receiptPath.len > 0: receiptPath
    else: provisioningStateRoot(storeRoot) / "receipts" / (id & ".receipt")
  let selector =
    if allOutputs and '^' notin plan.nixSelector: plan.nixSelector & "^*"
    else: plan.nixSelector
  # Read by the engine's ``"nix"`` executor (``builtinText``). The selector is
  # resolved against ``workspaceRoot``; the edge's ``cwd`` is the tool store,
  # so the engine's run ledger -- which keys an action's GC-root manifest by
  # its id and ``cwd`` -- keeps one manifest per tool request in this store,
  # and a re-pin replaces it and lets the superseded realization's root go
  # (as ``rootNixRealization`` does for its own root). A ``cwd`` per project
  # directory would keep every directory's last realization rooted.
  # An expression file is evaluated by its own `nix-eval` edges, never by the
  # helper (Edge-Derived-Identities.md §5.3, the amendment "the `nix-eval`
  # edge as built", item 5). This edge realises the `drvPath` they write.
  #
  # A SELECTOR TOO (campaign M19 deliverable 5a, §5.4; M7 open item (vii)).
  # Its text does not say what it names: an unlocked one resolves through the
  # flake registry and the flake it reaches. It used to be realised by this
  # edge alone, keyed on that text, so a registry pointed elsewhere or an
  # edited flake was served the previous realisation. Its own `nix-eval`
  # edge (`nixSelectorEvalEdges`) now writes its `drvPath`, and this edge
  # realises that.
  var evaluation: NixEvalEdges
  var inputs: seq[string]
  if plan.nixExpressionFile.len > 0:
    let expression =
      if isAbsolute(plan.nixExpressionFile): plan.nixExpressionFile
      else: workspaceRoot / plan.nixExpressionFile
    evaluation = nixEvalEdges(expression, storeRoot)
  else:
    evaluation = nixSelectorEvalEdges(selector, workspaceRoot, storeRoot)
  block:
    # THE `nix-realise` EDGE (Edge-Derived-Identities.md §5.2). A derivation
    # is addressed by the content of all its build inputs, so what it
    # realises is a function of its `drvPath`, which the evaluation writes
    # to this file: the file is the edge's key, and the expression is not
    # (the evaluation reads it, and its `drvPath` moves when anything the
    # evaluation read moves). The host's `nix` is declared by content; the
    # shared helper runs the `nix` on its own `PATH`, which on the same host
    # is normally the same one, and either way does not move an output path.
    # The building store's version and sandbox setting are in the weak
    # fingerprint below.
    inputs.add(evaluation.drvPathFile)
    # A selector's realisation takes the outputs its evaluation reported:
    # its own `^…`, else the ones `nix build` would realise. Never every
    # output of a multi-output package: a `-dev` or `-doc` output would join
    # the tool's realisation and feed its consumers' search paths.
    if evaluation.outputsFile.len > 0:
      inputs.add(evaluation.outputsFile)
    let nix = hostNixExecutable()
    if nix.len > 0:
      inputs.add(nix)
  let setting =
    if realiseSetting.isSome: realiseSetting.get()
    else: hostNixRealiseSetting()
  let realise = nixRealisePolicy(setting)
  let realiseKey = nixRealiseKeyText(setting)
  let text = $(%*{
    "schema": NixToolProvisionEdgeSchema,
    "workspaceRoot": workspaceRoot,
    "drvPathFile": evaluation.drvPathFile,
    "outputsFile": evaluation.outputsFile,
    # The output that holds it goes first in the receipt. The helper knows a
    # package's executable only by its selector, and a `<drvPath>^*` request
    # names none.
    "executable": plan.declaredExecutablePath})
  # The realisation asks for `<drvPath>^*` and reads no flake file: what
  # the selector or the expression read is the evaluation's, and it moves
  # the `drvPath`. Not the materialization key either: an unlocked tool's is
  # a nonce before the realisation, and after it the key binds what this
  # edge wrote.
  #
  # WHICH evaluation's files it reads is in the key too. A record is found by
  # this fingerprint and then judged on the input paths IT lists, so a key
  # without them answered a second evaluation (the same `.#…` resolved from
  # another workspace, which writes another `drvPath` file) with the first
  # one's realisation, judged on the first file, unchanged.
  let weakText = NixToolProvisionEdgeSchema & "\0nix-realise\0" & realiseKey &
    "\0" & plan.declaredExecutablePath & "\0" & evaluation.drvPathFile &
    "\0" & evaluation.outputsFile
  # A MONITORED PROCESS (campaign M19 deliverable 5b; Edge-Derived-
  # Identities.md §5.4, the amendment "5b", approved by the operator on
  # 2026-12-02). The graph helper image's `internal nix-realise` runs
  # `nix build` for the derivation and writes the receipt
  # (`runNixRealise`), under the monitor like any process edge. Its
  # connection to the Nix daemon is trusted, under its own §Class 3 branch,
  # exactly when this edge keeps a record (`nixRealiseEndpoints` in the
  # engine). Before 5b it was a built-in that asked the `"nix"` helper over a
  # socket, and nothing it did was observed.
  # The helper beside the engine that is running. Mapped here, not required:
  # a caller that only builds the graph (a key, a plan, a test of the shape)
  # needs no helper, and one that runs the edge without it fails at launch,
  # naming this path. The helper is never run in the engine instead.
  let helper = graphHelperImagePath(publicCliImagePath())
  let nixExe = hostNixExecutable()
  if nixExe.len == 0:
    raise newException(OSError, "tool-resolution failed: a Nix tool is " &
      "realised by the host's Nix, and there is no nix on PATH (or " &
      "REPRO_FOREIGN_ENV_NIX): " & selector)
  # The one spelling the engine also checks before it trusts the edge's
  # daemon connection (`nixRealiseArgv`).
  let argv = nixRealiseArgv(helper, evaluation.drvPathFile,
    evaluation.outputsFile, plan.declaredExecutablePath, receipt, nixExe)
  if helper.len > 0 and fileExists(extendedPath(helper)):
    inputs.add(helper)
  # Nix's configuration, bound by content (Edge-Derived-Identities.md §3.2,
  # the amendment "configuration roots", approved by the operator on
  # 2026-12-04): the system files (`nix.conf` in `confDir` and what it
  # includes) and the user files that exist on this host, in Nix's order
  # (`nixUserConfigFiles`), with what they include. Each is a declared
  # input, and each directory Nix reads them from is a configuration root
  # of this edge (`nixConfigurationRoots`), so a record names them
  # `nix-config:nix.conf`, `nix-user-config.0:nix.conf`, ..., by content,
  # and another host with the same bytes is served it. The monitor below
  # ignores what Nix reads for itself on every run (`nixOwnReadRoots`,
  # which names the default system file too), so the declaration is what
  # binds those files. It captures the other reads beneath the roots, such
  # as a file `NIX_CONFIG` includes, and an absent included file as a probe.
  let confDir = nixConfDir()
  let userFiles = nixUserConfigFiles()
  let closedLaunch = not nixClientBuildsItself(setting)
  let conf =
    try: nixConfigFileClosure(@[confDir / "nix.conf"] & userFiles)
    except IOError, OSError:
      raise newException(OSError, "tool-resolution failed: cannot read " &
        "the Nix configuration under " & confDir & " or the user's (" &
        getCurrentExceptionMsg() & "), which every realisation of " &
        selector & " reads")
  for file in conf.present:
    if file notin inputs:
      inputs.add(file)
  var realisation = action(id, argv,
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = storeRoot,
    inputs = inputs,
    outputs = [receipt],
    commandStatsId = "repro nix tool provision edge",
    # A `nix-realise` edge is cacheable as its store's sandbox setting allows
    # (`nixRealisePolicy`): a realisation under `sandbox = true` is a
    # function of its `drvPath`; under `false` the builder sees the host, so
    # the record stays on this host (below); under `relaxed`, or with impure
    # derivations enabled, an output need not be a function of its `drvPath`
    # at all and no record is kept. The owner decision of 2026-10-14
    # (Edge-Derived-Identities.md §7 rider), that a mutable local selector is
    # never served from a cache, is kept by its evaluation: that edge runs on
    # every build, and this one is served only for the same `drvPath`.
    cacheable = realise.cacheable,
    weakFingerprint = weakFingerprintFromText(weakText),
    # Operator decision, 2026-12-02, scoped to this edge and to the `nix`
    # image: the Nix client's randomness cannot reach what this edge
    # records. The daemon builds the outputs, and the receipt names only
    # store facts. (A capture names `nix` for the pid that draws: `nix
    # build`, and `nix path-info` for the NAR hashes.)
    entropyBlessedImages = [EntropyBlessedTool(image: "nix",
      spec: "Edge-Derived-Identities.md §5.4, the 5b amendment",
      justification: NixRealiseEntropyJustification)],
    # What Nix reads for itself on every run, whatever the derivation: its
    # store and database, its caches, its system configuration (declared
    # above, by content), TLS roots and kernel interfaces. The same set the
    # evaluation edge ignores. A capture that kept them would name host
    # files outside every root, and no record of a realisation could be
    # portable.
    dependencyPolicy = DependencyGatheringPolicy(kind: dgAutomaticMonitor,
      ignoredInputPrefixes: nixOwnReadRoots()),
    actionCachePolicy = ffpChecksum,
    # A closed launch (the configuration-roots amendment, item 10): a record
    # crosses hosts only from an edge with a closed environment
    # (`environmentPublicationRefusal`). The engine pins the account, home,
    # locale and temporary directory (decision 24), so Nix reads no file
    # under the user's home that the key does not name. Nix's configuration
    # is handed over explicitly: the system directory and the user files
    # this host has, each logicalized in the key by its root. `NIX_CONFIG`
    # is a passthrough, bound by value in a published record, with the
    # variables that choose the store and the TLS roots a client that
    # substitutes for itself uses. Nix refuses to start without a cache
    # directory it can create, and nothing it keeps there is an input: a
    # scratch directory of the edge's own.
    #
    # Only where a daemon builds. A client that builds itself (root, a
    # single-user install: `nixClientBuildsItself`) runs the builder's
    # `post-build-hook`, its remote builders over `ssh` and its substitutions
    # in this process's environment, which a closed launch would take away
    # (`PATH`, `~/.ssh`). There the launch inherits the build's environment,
    # as before, and the record stays on this host
    # (`environmentPublicationRefusal`).
    isolateHostEnvironment = closedLaunch,
    env = (if closedLaunch: @["NIX_CONF_DIR=" & confDir,
      "NIX_USER_CONF_FILES=" & userFiles.join(":")] else: @[]),
    envPassthrough = (if closedLaunch: @NixRealisePassthroughEnv else: @[]),
    scratchEnv = (if closedLaunch: @["XDG_CACHE_HOME"] else: @[]),
    configurationRoots = nixConfigurationRoots(confDir, userFiles))
  # What the receipt's consumers and the engine's receipt checks read: which
  # derivation this edge realises, and the executable it puts first.
  realisation.builtinText = text
  realisation.networkEscapeHatch = NixDaemonNetworkEscapeHatch
  if realise.hostBound:
    # Kept and served on this host, and never published to or substituted
    # from another (Edge-Determinism-And-Soft-Rebuild.md §1.4): what an
    # unsandboxed builder read of this host is in no key.
    realisation.determinism = some(edHostBound)
  result.actions = evaluation.actions
  result.actions.add(realisation)
  result.rootId = id
  result.rootReceipt = receipt

proc nixToolEdgesFor(useDef: InterfaceToolUse;
                     storeRoot, workspaceRoot: string): ProvisioningEdges =
  nixToolProvisioningEdges(useDef, storeRoot, workspaceRoot)

proc raiseNixProvisioningFailure(run: BuildRunResult) =
  ## The engine's ``"nix"`` executor reports a failure as the message it
  ## raised ("Failed to connect or spawn reprobuild-nix-daemon at …",
  ## "Daemon resolution error: …"); it is re-raised as the ``OSError`` this
  ## resolver has always raised, with the message unchanged.
  for item in run.results:
    if item.status == asFailed:
      raise newException(OSError, item.stderr)
  for item in run.results:
    if item.status == asBlocked:
      raise newException(OSError,
        "tool-resolution failed: provisioning edge " & item.id &
        " was blocked by " & item.blockedBy)

proc realizeNixToolPaths(useDef: InterfaceToolUse;
                         storeRoot, workspaceRoot: string;
                         allOutputs: bool):
    tuple[paths: seq[string]; receipt: string; receiptText: string] =
  ## Run ``useDef``'s Nix provisioning edge and return the store paths its
  ## receipt names, the receipt (``""`` with no store), and the receipt's
  ## text as this run read it. The paths are parsed from that text: a key
  ## or check over the receipt uses the text, read once, never the file
  ## again, which another resolution sharing the store (another pin of the
  ## tool, another worktree) can rewrite in between.
  if storeRoot.len == 0:
    # No tool store: execute the same edge once against a scratch receipt
    # and discard it (see ``resolveNixTool`` for why there is no receipt).
    let scratch = createTempDir("repro-nix-tool-", "")
    defer: removeDir(scratch)
    let edges = nixToolProvisioningEdges(useDef, scratch, workspaceRoot,
      allOutputs)
    # The whole subgraph: an expression file's `nix-eval` edges come first.
    raiseNixProvisioningFailure(runProvisioningEdges(edges, scratch))
    result.paths = readNixReceiptPaths(edges.rootReceipt)
  else:
    let stateStore = absolutePath(storeRoot)
    let edges = nixToolProvisioningEdges(useDef, stateStore, workspaceRoot,
      allOutputs)
    result.receipt = edges.rootReceipt
    # The command's bootstrap tool graph ran these very edges already: read
    # what it wrote. Only when a store path it names is gone does the
    # private run below execute the edge again.
    #
    # Never for every output: the graph realised the default ones, and the
    # receipt it left names those. That realisation is not this command's
    # once it needs every output, so it stops counting for the key binding
    # too, which then realises again as before.
    if allOutputs:
      forgetCommandGraphReceipt(edges.rootReceipt)
    elif isCommandGraphReceipt(edges.rootReceipt):
      result.receiptText = commandGraphReceiptText(edges.rootReceipt)
      for entry in parseNixReceipt(result.receiptText):
        result.paths.add(entry.storePath)
      if result.paths.len > 0 and
          result.paths.allIt(dirExists(extendedPath(it))):
        return
      result.paths = @[]
    for attempt in 0 .. 1:
      # The action cache can keep a receipt whose store paths were collected
      # since (``nix-store --gc``, a dropped root); the second attempt forces
      # the edge to execute, and the helper realizes them again.
      let run = runProvisioningEdges(edges, stateStore,
        forceRebuild = attempt > 0)
      raiseNixProvisioningFailure(run)
      result.receiptText =
        try: readFile(extendedPath(edges.rootReceipt))
        except IOError, OSError: ""
      result.paths = @[]
      for entry in parseNixReceipt(result.receiptText):
        result.paths.add(entry.storePath)
      if result.paths.len > 0 and
          result.paths.allIt(dirExists(extendedPath(it))):
        break
  if result.paths.len == 0:
    raise newException(OSError,
      "Daemon returned no materialized paths for selector: " &
      nixAcquisitionPlan(useDef).nixSelector)

# ---------------------------------------------------------------------------
# MR5 -- Bootstrap toolchain resolution for the interface-extract step.
#
# The engine's `repro-interface-extract` step compiles the project's
# `repro.nim` recipe into a provider binary using `nim c` -> gcc. That
# step runs BEFORE the project's `uses:` declarations are visible (the
# manifest of "what tools the project uses" is INSIDE the recipe that
# we are trying to compile), so the engine cannot read the project's
# toolUses to learn which nim/gcc to use. Left to itself it would take
# whatever `nim` and `gcc` `$PATH` offers (in a clean Windows shell,
# none, or FPC's 1999-era i386 gcc, which fails with `nimbase.h:
# Invalid argument`).
#
# To stay self-contained without baking a dev-shell path into the
# binary, we synthesize hardcoded `InterfaceToolUse` records for nim
# and gcc, drive them through the same resolvers that recipe-declared
# tools use (`bootstrapNimRoute` / `bootstrapCRoute` pick the channel
# per host), and expose the resolved exe paths via `$REPRO_NIM_COMPILER`
# and `$REPRO_BOOTSTRAP_CC` — the env vars `extractInterfaceFromModule`
# already honours. A route that fails stops the command. The
# tarball metadata (URL, sha256, executablePath) MUST stay in sync
# with the entries in `repro_dsl_stdlib/packages/{nim,gcc}.nim`.
# A future change can deduplicate by harvesting at compile time, but
# the hardcoded copy here keeps the engine's bootstrap free of any
# dependency on the project's recipe.
# ---------------------------------------------------------------------------

const
  BootstrapNimVersion* = "2.2.10"
    ## The Nim release every bootstrap archive below is. The URLs and
    ## digests are measured for this release, so changing it means
    ## re-measuring them. Package ids, lock identities and the version the
    ## records carry (which the ``uses`` range check reads) are spelled from
    ## it, so they cannot disagree with one another.
  # The unexplicit Linux/Nix default is the SAME declared Nim release as
  # the archive/source routes. This is a deliberate bootstrap-only source
  # exception: the catalog and bootstrap C compiler keep their canonical pin.
  # Upstream eec3 also fixes the actual source-bootstrap phase; overriding
  # the old recipe's version alone retains an incompatible mangling patch.
  BootstrapNimNixpkgsRev* = "eec3e392d1862d49969beb75dd07a729002b6800"
  BootstrapNimNixpkgsNarHash* =
    "sha256-Wp5g3mKC+QIjiO39yuiXkSMxzvH4PO4TAuEjCvyWvcI="
  BootstrapNimPackageId = "nim@" & BootstrapNimVersion
  BootstrapNimSourcePackageId = "nim-source@" & BootstrapNimVersion
  # The Windows maintenance prefix, the same archive `packages/nim.nim`
  # declares. It carries `--compilerArgsFile`, which the provider and
  # interface compiles need once their argv exceeds the 32,767-unit Windows
  # command line (qualification run 41815608798).
  BootstrapNimTarballUrl =
    "https://github.com/metacraft-labs/nim/releases/download/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633/nim-2.2.10-vccexe-8910b50d2d21ca1a3e982fe8b8b9bf0d8832e633-windows-x64.zip"
  BootstrapNimTarballSha256 =
    "e6eaf87df71f83629a8877ac496bcd8cdb7755f9e860b982bb0b886e38eac1c3"
  # windows-aarch64's bootstrap Nim: the same 2.2.10 vccexe maintenance
  # source, ``8910b50d``, built natively for aarch64 by the
  # metacraft-labs/nim factory with llvm-mingw and published under the tag
  # ``producer/nim-windows-arm64-prefixes/build-1`` (run 45596049314). The
  # factory qualified ``--compilerArgsFile`` on it like on the x64 prefix. The
  # same archive as ``packages/nim.nim``'s windows/aarch64 row. It is not the
  # cold start's ``NIM_WIN_ARM64_*`` pin, which is ``NIM_VERSION``'s prefix.
  BootstrapNimTarballWindowsArm64Url* =
    "https://github.com/metacraft-labs/nim/releases/download/producer/nim-windows-arm64-prefixes/build-1/nim-2.2.10-vccexe-8910b50d-8910b50d2d21-windows-arm64.zip"
  BootstrapNimTarballWindowsArm64Sha256* =
    "fc43b26b2bffff4a154f9c974deb509367789a459d18e42bb489e075127acb5e"
  # macOS: the official darwin archives. Their ``bin/nim`` is a dynamically
  # linked Mach-O (arm64: ad-hoc linker signature, no hardened runtime;
  # x86_64: unsigned), so the monitor shim loads into it like into any other
  # non-SIP binary. Digests measured by downloading the archives on
  # 2026-09-30; they match nim-lang.org's published ``.sha256`` files, and
  # the nightlies release ``packages/nim.nim`` names serves the same bytes
  # (also downloaded and hashed), so it is the mirror.
  BootstrapNimMacosMirrorBase =
    "https://github.com/nim-lang/nightlies/releases/download/" &
    "2026-04-24-version-2-2-bfeb3146d1638b39f69007a4ae5a23e23ae4e5ef/"
  BootstrapNimTarballMacosArm64Url* =
    "https://nim-lang.org/download/nim-2.2.10-macosx_arm64.tar.xz"
  BootstrapNimTarballMacosArm64Sha256* =
    "9a3b012d0680d11d6163dd2f145470b090c1045f5e634f42daf119bea1cb2b5e"
  BootstrapNimTarballMacosX64Url* =
    "https://nim-lang.org/download/nim-2.2.10-macosx_x64.tar.xz"
  BootstrapNimTarballMacosX64Sha256* =
    "35df59b9bbe9f5dfcdf40a82b41037e6ac499e2ec0be6688cd3dd0e55c8bc851"
  # Linux (and other POSIX hosts) without Nix: the official SOURCE archive,
  # built once into the tool store with the bootstrap C compiler. It is not
  # the vendor ``linux_x64`` binary archive on purpose: that archive's
  # ``bin/nim`` is a STATIC ELF (``file`` says "statically linked"), which a
  # preload monitor cannot enter, so every interface extraction it ran would
  # be uncacheable. Building the same release from its own C sources gives a
  # dynamically linked compiler the monitor observes, on every CPU the
  # archive's ``build.sh`` knows (x86_64 and aarch64 included). Digest
  # measured by downloading it on 2026-09-30; matches the published
  # ``.sha256``.
  BootstrapNimSourceTarballUrl* =
    "https://nim-lang.org/download/nim-2.2.10.tar.xz"
  BootstrapNimSourceTarballSha256* =
    "7957b7ed004206bcf10bcc4f3b4744153878e62f2431552a9a8e9d3f40e8d5d5"
  BootstrapGccWindowsTarballUrl =
    "https://github.com/brechtsanders/winlibs_mingw/releases/download/16.1.0posix-14.0.0-ucrt-r2/winlibs-x86_64-posix-seh-gcc-16.1.0-mingw-w64ucrt-14.0.0-r2.7z"
  BootstrapGccWindowsTarballSha256 =
    "62fb8588d2deee7d662dbcbd386702adbf19643764c971c38aa4839472eee232"
  # windows-aarch64's C compiler (reprobuild-pm Distribution-And-Packaging.md
  # §7.1, W1): WinLibs publishes no aarch64 build and no maintained
  # Windows-on-Arm-hosted GCC exists, so the arm64 engine compiles recipes with
  # llvm-mingw, aarch64-hosted, UCRT -- the same archive as the catalog's
  # ``llvm-mingw`` windows/aarch64 row and ``LLVM_MINGW_WIN_ARM64_*`` in
  # ``windows/toolchain-versions.env``. It is recorded under its own identity;
  # its ``gcc.exe`` is the clang target wrapper llvm-mingw ships under that
  # name, which is the driver Nim's ``--cc:gcc`` invokes.
  BootstrapLlvmMingwWindowsArm64Release* = "20261104"
  BootstrapLlvmMingwWindowsArm64TarballUrl* =
    "https://github.com/mstorsjo/llvm-mingw/releases/download/20261104/llvm-mingw-20261104-ucrt-aarch64.zip"
  BootstrapLlvmMingwWindowsArm64TarballSha256* =
    "7d7f8387a8706639b0b47a629d6e23f8b3ef9acce67e9832b8cd4c5bb2816eab"

proc windowsBootstrapNimTarballProvisioning*(cpu: string):
    seq[InterfaceTarballProvisioning] =
  ## The bootstrap Nim archive a Windows engine built for ``cpu`` (Nim's
  ## ``hostCPU``) provisions: the 2.2.10 vccexe maintenance prefix built for
  ## that cpu. A pure function of ``cpu`` so either answer can be tested on
  ## any host, like ``windowsBootstrapCToolUse``. A CPU with no prefix pinned
  ## gets no realization, which acquisition refuses by name -- never another
  ## CPU's compiler.
  var record: InterfaceTarballProvisioning
  case cpu
  of "amd64":
    record = InterfaceTarballProvisioning(
      packageName: "nim",
      url: BootstrapNimTarballUrl,
      sha256: BootstrapNimTarballSha256,
      archiveType: "zip",
      executablePath: "bin/nim.exe",
      stripComponents: 1,
      packageId: BootstrapNimPackageId,
      lockIdentity: "tarball:" & BootstrapNimPackageId & ":sha256:" &
        BootstrapNimTarballSha256,
      cpu: "x86_64",
      os: "windows")
  of "arm64":
    record = InterfaceTarballProvisioning(
      packageName: "nim",
      url: BootstrapNimTarballWindowsArm64Url,
      sha256: BootstrapNimTarballWindowsArm64Sha256,
      archiveType: "zip",
      executablePath: "bin/nim.exe",
      stripComponents: 1,
      packageId: BootstrapNimPackageId,
      lockIdentity: "tarball:" & BootstrapNimPackageId &
        ":windows-aarch64:sha256:" & BootstrapNimTarballWindowsArm64Sha256,
      cpu: "aarch64",
      os: "windows")
  else:
    return @[]
  # See the note at the end of ``bootstrapNimToolUse``: acquisition holds the
  # request to its ``uses`` range, so the record must carry its version.
  record.detail.version = BootstrapNimVersion
  @[record]

proc bootstrapNimToolUse*(): InterfaceToolUse =
  result = InterfaceToolUse(
    rawConstraint: "nim >=2.2 <3.0",
    packageSelector: BootstrapNimPackageId,
    executableName: "nim")
  when defined(windows):
    result.tarballProvisioning = windowsBootstrapNimTarballProvisioning(hostCPU)
  elif defined(macosx):
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "nim",
        url: BootstrapNimTarballMacosArm64Url,
        mirrors: @[BootstrapNimMacosMirrorBase &
          "nim-2.2.10-macosx_arm64.tar.xz"],
        sha256: BootstrapNimTarballMacosArm64Sha256,
        archiveType: "tar.xz",
        executablePath: "bin/nim",
        stripComponents: 1,
        packageId: BootstrapNimPackageId,
        lockIdentity: "tarball:" & BootstrapNimPackageId &
          ":macos-aarch64:sha256:" &
          BootstrapNimTarballMacosArm64Sha256,
        cpu: "aarch64",
        os: "macos"),
      InterfaceTarballProvisioning(
        packageName: "nim",
        url: BootstrapNimTarballMacosX64Url,
        mirrors: @[BootstrapNimMacosMirrorBase &
          "nim-2.2.10-macosx_x64.tar.xz"],
        sha256: BootstrapNimTarballMacosX64Sha256,
        archiveType: "tar.xz",
        executablePath: "bin/nim",
        stripComponents: 1,
        packageId: BootstrapNimPackageId,
        lockIdentity: "tarball:" & BootstrapNimPackageId &
          ":macos-x86_64:sha256:" &
          BootstrapNimTarballMacosX64Sha256,
        cpu: "x86_64",
        os: "macos")]
  else:
    # Two channels, chosen per host by ``bootstrapNimRoute``: the pinned
    # nixpkgs Nim where the host has Nix (Linux only), otherwise the source
    # archive, whose declared executable is its ``build.sh`` --
    # ``provisionBootstrapNim`` runs it and publishes the ``bin/nim`` it
    # builds. Neither is the vendor Linux binary archive; see
    # ``BootstrapNimSourceTarballUrl`` for why.
    when defined(linux):
      # The selector the Nix channel has always resolved under; the source
      # channel names its own (``nim-source@2.2.10``) when it is used.
      result.packageSelector = "nim"
      let nixpkgsRef = "github:NixOS/nixpkgs/" & BootstrapNimNixpkgsRev
      result.nixProvisioning = @[
        InterfaceNixProvisioning(
          packageName: "nim",
          selector: "nixpkgs#nim",
          executablePath: "bin/nim",
          nixpkgsRef: nixpkgsRef,
          nixpkgsRev: BootstrapNimNixpkgsRev,
          nixpkgsNarHash: BootstrapNimNixpkgsNarHash,
          packageId: "nixpkgs#nim",
          lockIdentity: nixpkgsRef & "?narHash=" &
            BootstrapNimNixpkgsNarHash & "#nim")]
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "nim",
        url: BootstrapNimSourceTarballUrl,
        sha256: BootstrapNimSourceTarballSha256,
        archiveType: "tar.xz",
        executablePath: "build.sh",
        stripComponents: 1,
        packageId: BootstrapNimSourcePackageId,
        lockIdentity: "tarball:" & BootstrapNimSourcePackageId & ":sha256:" &
          BootstrapNimSourceTarballSha256)]
  # Every record above is the ``BootstrapNimVersion`` release, and says so --
  # from the constant its package ids are spelled from, so the two cannot
  # drift apart. Acquisition holds a request to its ``uses`` range
  # (``selectTarballRecord``'s ``versionRange``) and admits an unversioned
  # record only for an unversioned request, so these records -- built here
  # rather than by the ``tarball`` DSL statement, which records ``version``
  # -- must carry it, or this host's only route refuses the bootstrap's own
  # ``nim >=2.2 <3.0``.
  for record in result.tarballProvisioning.mitems:
    record.detail.version = BootstrapNimVersion

proc windowsBootstrapCToolUse*(cpu: string): InterfaceToolUse =
  ## The recipe-compile C compiler a Windows engine built for ``cpu`` (Nim's
  ## ``hostCPU``) provisions: WinLibs GCC on ``amd64``, llvm-mingw on
  ## ``arm64``. A pure function of ``cpu`` so either answer can be tested on
  ## any host. A CPU with no Windows C toolchain pinned gets a use with no
  ## realization, which acquisition refuses by name -- never another CPU's
  ## compiler.
  case cpu
  of "amd64":
    result = InterfaceToolUse(
      rawConstraint: "gcc",
      packageSelector: "gcc-winlibs@16.1.0",
      executableName: "gcc")
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "gcc",
        url: BootstrapGccWindowsTarballUrl,
        sha256: BootstrapGccWindowsTarballSha256,
        archiveType: "7z",
        executablePath: "bin/gcc.exe",
        stripComponents: 1,
        packageId: "gcc-winlibs@16.1.0",
        lockIdentity: "tarball:gcc-winlibs@16.1.0:sha256:" &
          BootstrapGccWindowsTarballSha256,
        cpu: "x86_64",
        os: "windows")]
  of "arm64":
    const packageId = "llvm-mingw@" & BootstrapLlvmMingwWindowsArm64Release
    result = InterfaceToolUse(
      rawConstraint: "llvm-mingw",
      packageSelector: packageId,
      executableName: "gcc")
    result.tarballProvisioning = @[
      InterfaceTarballProvisioning(
        packageName: "llvm-mingw",
        url: BootstrapLlvmMingwWindowsArm64TarballUrl,
        sha256: BootstrapLlvmMingwWindowsArm64TarballSha256,
        archiveType: "zip",
        executablePath: "bin/gcc.exe",
        stripComponents: 1,
        packageId: packageId,
        lockIdentity: "tarball:" & packageId & ":sha256:" &
          BootstrapLlvmMingwWindowsArm64TarballSha256,
        cpu: "aarch64",
        os: "windows")]
  else:
    result = InterfaceToolUse(
      rawConstraint: "gcc",
      packageSelector: "gcc",
      executableName: "gcc")

proc bootstrapGccToolUse*(): InterfaceToolUse =
  ## The recipe-compile C compiler for this host. The name is historical: on
  ## windows-aarch64 it is llvm-mingw (``windowsBootstrapCToolUse``).
  result = InterfaceToolUse(
    rawConstraint: "gcc",
    packageSelector: "gcc",
    executableName: "gcc")
  when defined(windows):
    result = windowsBootstrapCToolUse(hostCPU)
  elif defined(linux):
    let nixpkgsRef = "github:NixOS/nixpkgs/" & CanonicalNixpkgsRev
    result.nixProvisioning = @[
      InterfaceNixProvisioning(
        packageName: "gcc",
        selector: "nixpkgs#gcc",
        executablePath: "bin/gcc",
        nixpkgsRef: nixpkgsRef,
        nixpkgsRev: CanonicalNixpkgsRev,
        nixpkgsNarHash: CanonicalNixpkgsNarHash,
        packageId: "nixpkgs#gcc",
        lockIdentity: nixpkgsRef & "?narHash=" &
          CanonicalNixpkgsNarHash & "#gcc")]

proc findEditBin(): string =
  ## Locate `editbin.exe`, the MSVC PE-header editor. The build-shell
  ## adds the MSVC toolchain bin to PATH so it normally resolves there;
  ## fall back to `$VCToolsInstallDir/bin/Hostx64/x64/editbin.exe` when
  ## not on PATH (e.g. CI hosts that source the toolchain via
  ## `vcvarsall.bat` without prepending the bin dir).
  when defined(windows):
    let direct = findExe("editbin")
    if direct.len > 0:
      return direct
    let vcTools = getEnv("VCToolsInstallDir")
    if vcTools.len > 0:
      let candidate = vcTools / "bin" / "Hostx64" / "x64" / "editbin.exe"
      if fileExists(extendedPath(candidate)):
        return candidate
  return ""

proc bumpWindowsNimStack*(nimExePath: string) =
  ## MR5 — Windows-only post-extract hook for the bootstrap-provisioned
  ## `nim.exe`. The upstream Nim Windows distribution ships nim.exe
  ## with the linker's default 2 MB stack reserve. The reprobuild
  ## ``package`` macro is deeply recursive when expanded against the
  ## full ``repro_dsl_stdlib`` umbrella that recorder ``repro.nim``
  ## recipes import; on Windows the compiler crashes with
  ## STATUS_STACK_OVERFLOW (-1073741571 / 0xC00000FD) during interface
  ## extraction. `editbin /STACK:33554432` rewrites the PE header in
  ## place to a 32 MB stack reserve, matching what
  ## ``windows/ensure-nim.ps1`` does at env.ps1 install time. Idempotent (running it twice produces the same
  ## bytes) and silent on failure: if editbin isn't available the
  ## extract step still attempts the compile with the smaller stack
  ## and surfaces the original error to the user.
  when defined(windows):
    if nimExePath.len == 0 or not fileExists(extendedPath(nimExePath)):
      return
    # Cheap version check: skip if the file already has a >= 16 MB stack
    # reserve. `dumpbin /headers` would let us read it cleanly but is
    # a heavier optional tool; we instead rely on idempotency of
    # `editbin /STACK:` and the marker file written next to the binary.
    let marker = nimExePath & ".reprobuild-stack-bump.marker"
    if fileExists(extendedPath(marker)):
      return
    let editbin = findEditBin()
    if editbin.len == 0:
      return
    try:
      let res = execCmdEx(quoteShell(editbin) &
        " /STACK:33554432 " & quoteShell(nimExePath))
      if res.exitCode == 0:
        try:
          writeFile(extendedPath(marker), "ok\n")
        except CatchableError:
          discard
    except CatchableError, OSError:
      discard

proc compilerPathForShellEnvironment*(path: string;
                                      windowsHost: bool): string =
  ## Render an executable path for conventional compiler environment
  ## variables such as ``CC``. Autotools copies these values into generated
  ## make recipes, where an MSYS shell treats Windows backslashes as escape
  ## characters. Native Windows programs accept forward slashes, so this form
  ## works for both the configure probes and the generated recipes.
  if windowsHost:
    path.replace('\\', '/')
  else:
    path

proc publishBootstrapCompilerEnv*(compilerPath: string;
                                  windowsHost: bool) =
  ## Keep the compiler used for recipe/provider compilation separate from
  ## package build actions. Windows also needs the conventional ``CC`` value;
  ## POSIX package actions must remain free to select their declared compiler.
  if compilerPath.len == 0:
    return
  putEnv("REPRO_BOOTSTRAP_CC", compilerPath)
  if windowsHost and getEnv("CC").len == 0:
    putEnv("CC", compilerPathForShellEnvironment(compilerPath, true))

type
  BootstrapToolchainEnvSnapshot* = object
    ## The values the bootstrap toolchain publishes into this process's
    ## environment, as they were BEFORE it did. See
    ## ``snapshotBootstrapToolchainEnv``.
    entries: seq[tuple[name: string; present: bool; value: string]]

const bootstrapToolchainEnvNames = ["CC", "REPRO_BOOTSTRAP_CC",
  "REPRO_NIM_COMPILER", "REPRO_BOOTSTRAP_SDKROOT",
  # Which release the installed-prefix route chose (N3), read by the
  # recipe's `uses: nim` check; reprobuild's own, like the compiler.
  "REPRO_INSTALLED_PREFIX_NIM"]

proc snapshotBootstrapToolchainEnv*(): BootstrapToolchainEnvSnapshot =
  ## Capture ``CC``, ``REPRO_BOOTSTRAP_CC``, ``REPRO_NIM_COMPILER`` and (macOS)
  ## ``REPRO_BOOTSTRAP_SDKROOT`` before
  ## ``ensureBootstrapToolchainEnv`` publishes the provider-compile toolchain.
  ##
  ## That toolchain is reprobuild's OWN, for compiling a recipe. It is
  ## published through the process environment because the provider compile
  ## runs as a child action that inherits it -- and so, unless it is taken
  ## back, does the user's command. ``repro exec -- cargo build`` then ran
  ## with ``CC`` pointing at the tool-store MinGW gcc, which cc-rs honours
  ## for an MSVC target. The activation surfaces take a snapshot on entry
  ## and ``restoreBootstrapToolchainEnv`` it before they start the user's
  ## command, so the command sees the environment the user gave it plus the
  ## dev-env, and nothing reprobuild used for itself.
  for name in bootstrapToolchainEnvNames:
    result.entries.add((name: name, present: existsEnv(name),
      value: getEnv(name)))

proc restoreBootstrapToolchainEnv*(snapshot: BootstrapToolchainEnvSnapshot) =
  ## Undo whatever the bootstrap toolchain published since ``snapshot``.
  for entry in snapshot.entries:
    if entry.present:
      putEnv(entry.name, entry.value)
    elif existsEnv(entry.name):
      delEnv(entry.name)

type
  BootstrapNimError* = object of CatchableError
    ## The Nim compiler that compiles a recipe could not be provisioned. The
    ## message names the package, the route, the tool store, the failure and
    ## the remedy. Raised instead of falling back to a ``nim`` on ``PATH``.

  BootstrapToolchainError* = object of CCompilerUnusableError
    ## The recipe-compile C compiler could not be provisioned, or the
    ## compiler named by ``REPRO_BOOTSTRAP_CC`` is unusable.

  BootstrapNimRoute* = enum
    ## How the bootstrap obtains the Nim compiler for a recipe compile.
    bnrArchive
      ## The official binary archive for this host, pinned by URL and sha256
      ## (Windows zip; macOS arm64 / x86_64 tar.xz).
    bnrNix
      ## The pinned nixpkgs Nim (Linux hosts that have Nix).
    bnrSource
      ## The official source archive, pinned by URL and sha256, built once
      ## into the tool store with the bootstrap C compiler (Linux hosts
      ## without Nix, and other POSIX hosts).

  BootstrapCRoute* = enum
    ## How the bootstrap obtains the C compiler for a recipe compile.
    bcrArchive
      ## The pinned archive (Windows, which has no system C compiler):
      ## winlibs gcc on x64, llvm-mingw on arm64 (``windowsBootstrapCToolUse``).
    bcrNix
      ## The pinned nixpkgs gcc (Linux hosts that have Nix).
    bcrSystem
      ## The host's system C compiler at its fixed location
      ## (``bootstrapSystemCCompilers``; Linux without Nix, other POSIX),
      ## else the C compiler this ``repro`` was built with
      ## (``BuiltCCompilerPath``) when it exists.
    bcrXcode
      ## The Xcode Command Line Tools clang, at the path ``xcrun -f clang``
      ## names, with the SDK ``xcrun --show-sdk-path`` names (macOS).

  BootstrapCCompiler* = object
    path*: string
    sdkRoot*: string
      ## macOS: the SDK the compiler is given as ``-isysroot``. Empty
      ## elsewhere, and when ``SDKROOT`` is already set.

const
  bootstrapSystemCCompilers* = ["/usr/bin/cc", "/usr/bin/gcc",
    "/usr/bin/clang"]
    ## The fixed locations ``bcrSystem`` looks at, in order. Not a ``PATH``
    ## search: this is the host's own C toolchain where the OS installs it.
  bootstrapNimCompilerEnv* = "REPRO_NIM_COMPILER"
    ## The caller's explicit choice of recipe-compile Nim. Any non-empty value
    ## is honoured as given, and skips provisioning: an absolute path, or a
    ## bare ``nim`` for a caller that wants the one on ``PATH`` on purpose.

proc bootstrapHostHasNix*(): bool =
  ## Whether this host has a Nix installation the Nix routes can use: a
  ## ``/nix/store`` and a ``nix`` executable. The route follows from the host,
  ## not from whether a Nix attempt happens to succeed, so a broken Nix is
  ## reported as a broken Nix rather than quietly swapped for another route.
  when defined(windows):
    false
  else:
    if not dirExists("/nix/store"):
      return false
    for candidate in ["/nix/var/nix/profiles/default/bin/nix",
                      "/run/current-system/sw/bin/nix",
                      getHomeDir() / ".nix-profile" / "bin" / "nix"]:
      if fileExists(candidate):
        return true
    uncontrolledFindExe("nix").len > 0

proc bootstrapNimRoute*(): BootstrapNimRoute =
  ## The Nim route for this host.
  when defined(windows) or defined(macosx):
    bnrArchive
  elif defined(linux):
    if bootstrapHostHasNix(): bnrNix else: bnrSource
  else:
    bnrSource

proc bootstrapCRoute*(): BootstrapCRoute =
  ## The C compiler route for this host.
  ##
  ## macOS uses the Xcode Command Line Tools clang: it is the platform's own C
  ## toolchain, the one the SDK's headers and frameworks are written for, and
  ## what Nim itself defaults to on darwin. A nixpkgs compiler is a different
  ## toolchain; nixpkgs ``gcc`` in particular cannot reach the SDK frameworks
  ## at all (``Security/SecRandom.h``, recorded in reprobuild-specs
  ## ``issues/2026-09-29-recipe-compile-picks-nixpkgs-gcc-on-macos-...``). The
  ## real clang under the developer directory is outside every SIP prefix and
  ## carries no hardened runtime, so the monitor follows it (io-mon
  ## ``resolveAppleToolchainTool`` measures exactly that).
  when defined(windows):
    bcrArchive
  elif defined(macosx):
    bcrXcode
  elif defined(linux):
    if bootstrapHostHasNix(): bcrNix else: bcrSystem
  else:
    bcrSystem

proc describeBootstrapNimRoute*(route: BootstrapNimRoute): string =
  case route
  of bnrArchive:
    try:
      let plan = tarballAcquisitionPlan(bootstrapNimToolUse())
      "the official archive " & plan.url & " (sha256 " & plan.sha256 & ")"
    except CatchableError as err:
      "the official archive for this host, of which there is none: " & err.msg
  of bnrNix:
    "the declared Nim " & BootstrapNimVersion &
      " (nixpkgs#nim at " & BootstrapNimNixpkgsRev &
      "), because this host has Nix"
  of bnrSource:
    "the official source archive " & BootstrapNimSourceTarballUrl &
      " (sha256 " & BootstrapNimSourceTarballSha256 & "), built with the " &
      "bootstrap C compiler" &
      (when defined(linux): ", because this host has no Nix" else: "")

proc describeBootstrapCRoute*(route: BootstrapCRoute;
                              systemCandidates: openArray[string];
                              builtCompiler = BuiltCCompilerPath): string =
  case route
  of bcrArchive:
    let useDef = bootstrapGccToolUse()
    if useDef.tarballProvisioning.len > 0:
      "the pinned " & useDef.packageSelector & " archive " &
        useDef.tarballProvisioning[0].url & " (sha256 " &
        useDef.tarballProvisioning[0].sha256 & ")"
    else:
      "a pinned C compiler archive, of which this host has none"
  of bcrNix:
    "the pinned nixpkgs gcc (nixpkgs#gcc at " & CanonicalNixpkgsRev &
      "), because this host has Nix"
  of bcrSystem:
    "the host's system C compiler (the first of " &
      systemCandidates.join(", ") & ")" &
      (if builtCompiler.len > 0:
         ", else the C compiler this repro was built with (" &
           builtCompiler & ")"
       else: "") &
      (when defined(linux): ", because this host has no Nix" else: "")
  of bcrXcode:
    "the Xcode Command Line Tools clang (`xcrun -f clang`), the " &
      "platform's own C toolchain"

proc bootstrapCUnsetSelects*(route: BootstrapCRoute): string =
  ## What an unset ``REPRO_BOOTSTRAP_CC`` selects on ``route``, for the
  ## "or unset it to use ..." half of a remedy. Only the archive and Nix
  ## routes provision a compiler into the tool store; the Xcode and system
  ## routes take the host's own toolchain, and saying otherwise sent a
  ## Nix-less Linux host without ``/usr/bin/cc`` looking for a tool-store
  ## compiler its route never tries.
  case route
  of bcrArchive, bcrNix:
    "the pinned bootstrap compiler reprobuild provisions into its tool store"
  of bcrXcode:
    "the Xcode Command Line Tools clang"
  of bcrSystem:
    # The route's own description, so the remedy names exactly the
    # candidates it tries, the build compiler included.
    describeBootstrapCRoute(bcrSystem, bootstrapSystemCCompilers)

proc bootstrapCRemedy*(route: BootstrapCRoute;
                       systemCandidates: openArray[string] =
                         bootstrapSystemCCompilers): string =
  ## The remedy for a C compiler that ``route`` could not provision.
  ##
  ## ``bcrSystem`` provisions nothing: on a Linux host without Nix (and on
  ## other POSIX hosts) the system C compiler and its C library headers are
  ## a precondition, as the deb and rpm packages state with their ``gcc`` /
  ## ``libc6-dev`` and ``gcc`` / ``glibc-devel`` dependencies. So the remedy
  ## says to install them, or to name a compiler explicitly; offering to
  ## unset ``REPRO_BOOTSTRAP_CC`` would point at nothing, since the failure
  ## is what an unset override reaches. Every other route keeps the override
  ## remedy, with its own account of what an unset override selects.
  case route
  of bcrSystem:
    "Install the host's C compiler and C library headers, so that one of " &
      systemCandidates.join(", ") & " exists and compiles (Debian and " &
      "Ubuntu: " &
      "`apt-get install gcc libc6-dev`; Fedora: `dnf install gcc " &
      "glibc-devel`; Alpine: `apk add build-base`). Or name one " &
      "explicitly: " & cCompilerOverrideInstruction() & ". " &
      (when defined(linux):
         "On a Linux host without Nix reprobuild does not provision a C " &
           "compiler of its own: the system compiler is a precondition."
       else:
         "On this host reprobuild does not provision a C compiler of its " &
           "own: the system compiler is a precondition.")
  of bcrArchive, bcrNix, bcrXcode:
    cCompilerOverrideRemedy(bootstrapCUnsetSelects(route))

proc bootstrapNimRemedy(): string =
  "Set " & bootstrapNimCompilerEnv & " to the Nim 2.2 compiler to use " &
    "instead (an absolute path, or a bare `nim` to use the one on PATH on " &
    "purpose). reprobuild does not fall back to PATH by itself: without a " &
    "lock pin, the compiler that compiles a recipe is one it provisions " &
    "(reprobuild-specs Distribution-And-Packaging.milestones.org, M5, rule 2)."

proc indentDetail(text: string): string =
  text.strip().replace("\n", "\n    ")

when defined(macosx):
  proc lastOutputLine(output: string): string =
    for line in output.splitLines():
      if line.strip().len > 0:
        result = line.strip()

  proc resolveXcodeClang(): tuple[cc, sdk: string] =
    ## The real clang of the active developer directory, and the SDK to give
    ## it when ``SDKROOT`` is unset. ``/usr/bin/xcrun`` is run by its fixed
    ## path; it only answers the question, it does not compile anything.
    let found = uncontrolledExecCmdEx("/usr/bin/xcrun -f clang",
      options = {poStdErrToStdOut})
    let cc = lastOutputLine(found.output)
    if found.exitCode != 0 or cc.len == 0:
      raise newException(OSError, "`/usr/bin/xcrun -f clang` exited " &
        $found.exitCode & (if cc.len > 0: ": " & cc else: "") &
        ". Install the Xcode Command Line Tools with `xcode-select --install`.")
    if not cc.isAbsolute or not fileExists(extendedPath(cc)):
      raise newException(OSError, "`/usr/bin/xcrun -f clang` answered " & cc &
        ", which is not an existing absolute path")
    for prefix in ["/bin/", "/sbin/", "/usr/bin/", "/usr/sbin/"]:
      if cc.startsWith(prefix):
        raise newException(OSError, "`/usr/bin/xcrun -f clang` answered " &
          cc & ", a SIP-protected path the build monitor cannot follow")
    result.cc = cc
    if not cc.startsWith("/nix/store/"):
      let envSdk = getEnv("SDKROOT")
      if envSdk.len > 0 and dirExists(extendedPath(envSdk)):
        result.sdk = envSdk
      else:
        let sdk = uncontrolledExecCmdEx("/usr/bin/xcrun --show-sdk-path",
          options = {poStdErrToStdOut})
        let path = lastOutputLine(sdk.output)
        if sdk.exitCode != 0 or path.len == 0 or
            not dirExists(extendedPath(path)):
          raise newException(OSError, "`/usr/bin/xcrun --show-sdk-path` " &
            "exited " & $sdk.exitCode & (if path.len > 0: ": " & path else: "") &
            ". Install the Xcode Command Line Tools with " &
            "`xcode-select --install`, or set SDKROOT.")
        result.sdk = path
else:
  proc resolveXcodeClang(): tuple[cc, sdk: string] =
    raise newException(OSError, "the Xcode route exists only on macOS")

proc provisionBootstrapCCompiler*(storeRoot: string;
    route = bootstrapCRoute();
    systemCandidates: seq[string] = @bootstrapSystemCCompilers;
    builtCompiler = BuiltCCompilerPath):
    BootstrapCCompiler =
  ## Provision the recipe-compile C compiler by ``route`` and probe it, or
  ## raise saying which route failed and why. Never looks at ``PATH``.
  ##
  ## ``bcrSystem`` takes the first existing ``systemCandidates`` entry, else
  ## ``builtCompiler`` -- by default ``BuiltCCompilerPath``, the C compiler
  ## this ``repro`` was built with -- when that file exists. That is the arm
  ## an installed Nix package reaches where there is neither a ``nix``
  ## executable nor a ``/usr/bin/cc``: the Nix build sandbox, which is where
  ## a consumer's import-from-derivation runs ``repro home export`` and where
  ## the package's own ``packaged-runtime-compile`` check builds a recipe
  ## cold. The package embeds that path, so its closure carries the compiler
  ## (Gradual-Nix-To-Reprobuild-Migration GM1l chose it as the profile
  ## compile's fallback for the same reason); the package does not have to
  ## pin one through its wrapper, which would oblige every native package to
  ## ship a C compiler too. It is a fixed path chosen at build time, not a
  ## ``PATH`` search, and it comes after the system compiler so a host with
  ## one keeps using it. A build whose compiler is gone (a portable bundle
  ## moved off the machine that built it) fails as before.
  ##
  ## Successful probes are cached under ``<storeRoot>/compiler-probes``, so
  ## the steady-state cost is a file-existence check.
  ##
  ## Both refusals -- nothing found, or a compiler that fails the probe (a
  ## system ``gcc`` without the C library headers, say) -- carry
  ## ``bootstrapCRemedy(route)``, which names only what this route can
  ## reach.
  let origin = describeBootstrapCRoute(route, systemCandidates, builtCompiler)
  var cc = ""
  var sdk = ""
  try:
    case route
    of bcrArchive:
      cc = resolveTarballTool(bootstrapGccToolUse(), storeRoot).
        resolvedExecutablePath
    of bcrNix:
      cc = resolveNixTool(bootstrapGccToolUse(), storeRoot).
        resolvedExecutablePath
    of bcrSystem:
      for candidate in systemCandidates:
        if fileExists(extendedPath(candidate)):
          cc = candidate
          break
      if cc.len == 0 and builtCompiler.len > 0 and
          fileExists(extendedPath(builtCompiler)):
        cc = builtCompiler
      if cc.len == 0:
        raise newException(OSError, "none of " & systemCandidates.join(", ") &
          " exists" &
          (if builtCompiler.len > 0:
             ", nor does the C compiler this repro was built with (" &
               builtCompiler & ")"
           else: ""))
    of bcrXcode:
      (cc, sdk) = resolveXcodeClang()
    if cc.len == 0:
      raise newException(OSError, "the route resolved no executable")
  except CatchableError as err:
    raise newException(BootstrapToolchainError,
      "could not provision the C compiler that compiles the recipe" &
      "\n  route: " & origin &
      "\n  tool store: " & storeRoot &
      "\n  failure: " & indentDetail(err.msg) &
      "\n  remedy: " & bootstrapCRemedy(route, systemCandidates))
  let sysroot = if sdk.len > 0: @["-isysroot", sdk] else: @[]
  requireUsableCCompiler(cc, origin, storeRoot / "compiler-probes", sysroot,
    bootstrapCRemedy(route, systemCandidates))
  BootstrapCCompiler(path: cc, sdkRoot: sdk)

const
  NimSourceBuildContract = "nim-source-build-v1"
    ## What the source build does: run the archive's own ``build.sh`` with
    ## ``CC`` (and ``SDKROOT``) set, keep ``bin/``, ``lib/`` and ``config/``,
    ## drop ``c_code/``. A change to that is a new version, because it
    ## changes the bytes a built tree holds.

proc nimSourceBuildDest(storeRoot, version, sha256: string): string =
  storeRoot / "bootstrap-nim" /
    ("nim-" & version & "-" & sha256[0 .. 15] & "-" & hostCpuToken())

proc nimSourceBuildCacheIdentity*(version, sha256, cc,
                                  sdkRoot: string): CacheEntryIdentity =
  ## The shared-cache identity of a Nim tree built from its source archive:
  ## the version, the archive's digest, the build contract, and the complete
  ## identity of the C compiler it was built with. A compiler found on the
  ## host (rather than realized into a content-keyed prefix or the Nix
  ## store) has no complete identity, and neither has a macOS SDK named by
  ## path, so such a build's identity is incomplete: it is used on this host
  ## but neither substituted nor published.
  let localPlatform = detectLocalPlatform("")
  let platform = bcTypes.PlatformTriple(cpu: localPlatform.cpu,
    os: localPlatform.os, abi: "", libcVariant: "", microarch: "")
  result = newCacheEntryIdentity("nim", version, platform,
    bcTypes.ToolchainIdentity(name: "nim-source-build"),
    "repro-tool-profiles-v1")
  result.addOption("sourceSha256", sha256.toLowerAscii)
  result.addOption("sourceBuild", NimSourceBuildContract)
  result.addOption("normalisation", DefaultNormalisationContract)
  var incomplete: seq[string]
  # The compiler's key is an option, not a ``depClosure`` reference: the
  # built tree does not need the compiler at run time (see
  # ``toolCacheIdentity``).
  let compiler = realizedInputIdentity("the C compiler", cc)
  result.addOption("buildInputs", buildInputKeys([compiler]))
  if compiler.keyHex.len == 0:
    incomplete.add(compiler.incomplete)
  if sdkRoot.len > 0:
    incomplete.add("the SDK at " & sdkRoot & " is named by path, not by " &
      "content")
  if incomplete.len > 0:
    result.addOption(PendingCacheIdentityOptionKey,
      "the source build ran with inputs whose identity is incomplete: " &
      incomplete.join("; "))

proc buildNimFromSource(sourcePrefix, storeRoot, cc, sdkRoot, version,
                        url, sha256: string): string =
  ## Build ``bin/nim`` from the extracted source archive of Nim ``version``
  ## at ``sourcePrefix``, once per tool store, and return its path. The build
  ## runs the archive's own ``build.sh`` (upstream's documented way to build
  ## its C sources) with ``CC`` set to the bootstrap compiler (and, on macOS,
  ## ``SDKROOT`` to the SDK it was given), in a scratch copy holding only what
  ## the build and the compiler need, and is moved into place whole, so a
  ## concurrent or interrupted build never leaves a half-built compiler where
  ## the next run would find it.
  ##
  ## The result is a Nim distribution tree: ``bin/nim``, ``lib/``,
  ## ``config/``. Used by the bootstrap's own source route and by a pinned
  ## Nim whose lock entry names a source archive.
  let dest = nimSourceBuildDest(storeRoot, version, sha256)
  let nimExe = dest / "bin" / "nim"
  let marker = dest / ".repro-built"
  if fileExists(extendedPath(marker)) and fileExists(extendedPath(nimExe)):
    return nimExe
  # Derived only when a build is due, so a warm call pays nothing for it.
  let identity = nimSourceBuildCacheIdentity(version, sha256, cc, sdkRoot)
  createDir(extendedPath(dest.parentDir))
  let work = dest & ".build-" & $getCurrentProcessId()
  if dirExists(extendedPath(work)):
    removeDir(extendedPath(work))
  createDir(extendedPath(work))
  try:
    for entry in ["build.sh", "copying.txt"]:
      if fileExists(extendedPath(sourcePrefix / entry)):
        copyFile(extendedPath(sourcePrefix / entry), extendedPath(work / entry))
    if not fileExists(extendedPath(work / "build.sh")):
      raise newException(OSError, "the Nim " & version & " source archive " &
        "has no build.sh at its top level (" & sourcePrefix & ")")
    for dir in ["c_code", "lib", "config"]:
      if not dirExists(extendedPath(sourcePrefix / dir)):
        raise newException(OSError, "the Nim " & version & " source " &
          "archive has no " & dir & "/ at its top level (" & sourcePrefix &
          ")")
      copyDir(extendedPath(sourcePrefix / dir), extendedPath(work / dir))
    createDir(extendedPath(work / "bin"))
    let env = newStringTable(modeCaseSensitive)
    for key, value in envPairs():
      env[key] = value
    env["CC"] = cc
    if sdkRoot.len > 0:
      env["SDKROOT"] = sdkRoot
    try:
      stderr.writeLine("repro: building Nim " & version & " from its " &
        "source archive with " & cc & " (once per tool store)")
      flushFile(stderr)
    except IOError, OSError:
      discard
    let res = uncontrolledExecCmdEx(quoteShell("/bin/sh") & " build.sh",
      options = {poStdErrToStdOut}, env = env, workingDir = work)
    let logPath = dest & ".build.log"
    try:
      writeFile(extendedPath(logPath), res.output)
    except IOError, OSError:
      discard
    if res.exitCode != 0 or not fileExists(extendedPath(work / "bin" / "nim")):
      var tail = res.output.strip().splitLines()
      if tail.len > 30:
        tail = tail[^30 .. ^1]
      raise newException(OSError, "`sh build.sh` in the Nim " & version &
        " source archive exited " & $res.exitCode & " (full log: " &
        logPath & "):\n" & tail.join("\n"))
    removeDir(extendedPath(work / "c_code"))
    # The marker records the compiler by its identity, not its path: the
    # tree may be published, and a path names only this host's layout.
    let compiler = realizedInputIdentity("the C compiler", cc)
    writeFile(extendedPath(work / ".repro-built"),
      "source " & url & "\nsha256 " & sha256 & "\ncc " &
      (if compiler.keyHex.len > 0: "key:" & compiler.keyHex
       else: "unidentified") & "\n")
    sealPrefixIdentity(identity, work)
    # The build ran in ``work``; a tree that names it works only there.
    refuseStagingPathLeaks(work, "nim@" & version & " (source build)")
    if dirExists(extendedPath(dest)) and not fileExists(extendedPath(marker)):
      removeDir(extendedPath(dest))
    var moved = false
    try:
      moveDir(extendedPath(work), extendedPath(dest))
      moved = true
    except OSError:
      if not fileExists(extendedPath(marker)):
        raise
    if moved:
      publishPrefixToCache(identity, "nim@" & version & " (source build)",
        dest)
  finally:
    if dirExists(extendedPath(work)):
      try: removeDir(extendedPath(work))
      except OSError: discard
  if not fileExists(extendedPath(nimExe)):
    raise newException(OSError, "the source build left no " & nimExe)
  nimExe

# ---------------------------------------------------------------------------
# The Nim source-build provisioning edge.
#
# A Nim realized from its SOURCE archive is two edges, not a side path:
#
#   tarball-provision.nim-source@V.*   the pinned source archive, downloaded,
#                                      verified against its SHA-256 and
#                                      extracted (the ordinary tarball edge,
#                                      with its extractor edges);
#   nim-source-build.nim@V.*           ``build.sh`` run over that tree with
#                                      the bootstrap C compiler.
#
# The build edge depends on the tarball edge and reads its receipt, which is a
# declared input, exactly as a tarball edge reads its extractor's
# (Dependency-Provisioning-In-Build-Graph.md sections 2 and 4). Its pin --
# version, source digest, compiler, SDK -- is its weak fingerprint, so a
# repeat is an action-cache hit and a changed compiler re-builds. Both the
# bootstrap's no-Nix Linux route and a pinned Nim whose lock entry names a
# source archive (Linux, other POSIX, a macOS version with no darwin archive)
# realize through it.
# ---------------------------------------------------------------------------

const
  NimSourceBuildProvisionerName* = "nim-source-build"
  NimSourceBuildEdgeSchema = "reprobuild.nim-source-build.v1"

proc nimSourceToolUse*(version, url, sha256: string): InterfaceToolUse =
  ## The tarball package of Nim ``version``'s pinned source archive. Its
  ## declared executable is ``build.sh``: what the tarball edge must find in
  ## the extracted tree for the build edge to run.
  result = InterfaceToolUse(
    rawConstraint: "nim ==" & version,
    packageSelector: "nim-source@" & version,
    executableName: "nim",
    tarballProvisioning: @[InterfaceTarballProvisioning(
      packageName: "nim",
      url: url,
      sha256: sha256,
      archiveType: "tar.xz",
      executablePath: "build.sh",
      stripComponents: 1,
      packageId: "nim-source@" & version,
      lockIdentity: "tarball:nim-source@" & version & ":sha256:" & sha256)])
  # The record is ``version``'s archive; without the version the range check
  # refuses the ``nim ==<version>`` this use asks for.
  result.tarballProvisioning[0].detail.version = version

proc nimSourceBuildEdges*(version, url, sha256, storeRoot, cc,
                          sdkRoot: string): ProvisioningEdges =
  ## The provisioning subgraph that builds Nim ``version`` from its pinned
  ## source archive: the tarball edge (and its extractors), then the build.
  result = tarballProvisioningEdges(nimSourceToolUse(version, url, sha256),
    storeRoot)
  let source = result.rootReceipt
  let identity = provisionEdgeIdentity(NimSourceBuildProvisionerName,
    "nim@" & version, "bin/nim")
  let id = "nim-source-build.nim@" & safeIdSegment(version) & "." &
    identity[0 .. 11]
  let receipt = provisioningStateRoot(storeRoot) / "receipts" /
    (id & ".receipt")
  let text = $(%*{
    "schema": NimSourceBuildEdgeSchema,
    "storeRoot": storeRoot,
    "version": version,
    "url": url,
    "sha256": sha256,
    "cc": cc,
    "sdkRoot": sdkRoot,
    "sourceReceipt": source})
  var action = builtinAction(bakForeignProvision, id,
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = storeRoot,
    deps = [result.rootId],
    inputs = [source],
    outputs = [receipt],
    commandStatsId = "repro nim source build edge",
    cacheable = true,
    weakFingerprint = weakFingerprintFromText(NimSourceBuildEdgeSchema &
      "\0" & storeRoot & "\0" & version & "\0" & sha256 & "\0" & cc &
      "\0" & sdkRoot),
    text = text)
  action.argv = @[NimSourceBuildProvisionerName, "nim@" & version]
  result.actions.add(action)
  result.rootId = id
  result.rootReceipt = receipt

proc executeNimSourceBuildEdge*(action: BuildAction): ActionResult {.gcsafe.} =
  ## The ``"nim-source-build"`` provisioner's executor: build the tree the
  ## source tarball edge's receipt names, and write a receipt naming the
  ## built ``bin/nim``.
  result = ActionResult(id: action.id, launched: true,
    runQuotaBackend: "provision-nim-source-build",
    dependencyPolicyKind: action.dependencyPolicy.kind)
  {.cast(gcsafe).}:
    try:
      let spec = parseJson(action.builtinText)
      if spec{"schema"}.getStr() != NimSourceBuildEdgeSchema:
        raise newException(ValueError,
          "nim source-build edge carries an unknown schema: " & action.id)
      let sourceReceipt = spec{"sourceReceipt"}.getStr()
      if not fileExists(extendedPath(sourceReceipt)):
        raise newException(OSError, "the Nim source archive edge left no " &
          "receipt at " & sourceReceipt)
      let source = readTarballProvisionReceipt(sourceReceipt)
      let nimExe = buildNimFromSource(source.prefix,
        spec{"storeRoot"}.getStr(), spec{"cc"}.getStr(),
        spec{"sdkRoot"}.getStr(), spec{"version"}.getStr(),
        spec{"url"}.getStr(), spec{"sha256"}.getStr())
      let receipt = action.outputs[0]
      createDir(extendedPath(parentDir(receipt)))
      publishBuiltinFileOutput(receipt, $(%*{
        "schema": NimSourceBuildEdgeSchema,
        "packageSelector": "nim@" & spec{"version"}.getStr(),
        "planIndex": 0,
        "prefix": nimExe.parentDir.parentDir,
        "executable": nimExe,
        "selectedUrl": source.selectedUrl}) & "\n")
      result.status = asSucceeded
      result.exitCode = 0
      result.evidence = PathSetEvidence(declaredInputs: action.inputs,
        declaredOutputs: action.outputs)
    except CatchableError as err:
      lastProvisionError = err
      result.status = asFailed
      result.exitCode = 1
      result.stderr = err.msg

proc registerNimSourceBuildProvisioner*() =
  registerForeignProvisionExecutor(NimSourceBuildProvisionerName,
    executeNimSourceBuildEdge)

registerNimSourceBuildProvisioner()

proc buildNimFromSourceThroughEdges*(version, url, sha256, storeRoot, cc,
                                     sdkRoot: string): string =
  ## Run ``nimSourceBuildEdges`` and return the built ``bin/nim``. A receipt
  ## the action cache kept after the built tree was removed is re-executed,
  ## as ``resolveTarballTool`` does for a tarball prefix.
  let root = absolutePath(storeRoot)
  # Substitute before anything is downloaded: a trusted cache entry for this
  # exact build (source digest, contract, compiler identity) replaces both
  # the source archive's download and the compile.
  let dest = nimSourceBuildDest(root, version, sha256)
  let builtNim = dest / "bin" / "nim"
  if not (fileExists(extendedPath(dest / ".repro-built")) and
      fileExists(extendedPath(builtNim))):
    if dirExists(extendedPath(dest)):
      removeDir(extendedPath(dest))
    let verify = proc(staging: string): bool =
      fileExists(extendedPath(staging / "bin" / "nim")) and
        fileExists(extendedPath(staging / ".repro-built"))
    if substitutePrefixFromCache(nimSourceBuildCacheIdentity(version, sha256,
        cc, sdkRoot), "nim@" & version & " (source build)", dest, root,
        verify):
      return builtNim
  let edges = nimSourceBuildEdges(version, url, sha256, root, cc, sdkRoot)
  for attempt in 0 .. 1:
    registerNimSourceBuildProvisioner()
    let run = runProvisioningEdges(edges, root, forceRebuild = attempt > 0)
    raiseProvisioningFailure(run)
    let receipt = readTarballProvisionReceipt(edges.rootReceipt)
    if receipt.executable.len > 0 and
        fileExists(extendedPath(receipt.executable)):
      return receipt.executable
  raise newException(OSError, "the Nim " & version & " source build " &
    "edge's receipt " & edges.rootReceipt & " names no existing bin/nim")

proc installedPrefixNim*(prefixes: openArray[string];
                         rawConstraint = "nim >=2.2 <3.0"): string =
  ## The provider compiler an installed prefix ships, or "" when none of
  ## `prefixes` (the running image's, `runningImagePrefixCandidates`) ships
  ## `nim/bin/nim` (reprobuild-pm Distribution-And-Packaging.md §5.3,
  ## amendment N3, approved by Zahary Karadjov, 2026-11-04: this route runs
  ## before the per-host routes of the provider-toolchain rule 2). The check
  ## is `repro_core/installed_prefix_nim.findInstalledPrefixNim`, shared with
  ## the profile compile; a refusal is a `BootstrapNimError`.
  try:
    findInstalledPrefixNim(prefixes, rawConstraint).exe
  except InstalledPrefixNimError as err:
    raise newException(BootstrapNimError, err.msg)

proc requireProjectNimAdmitsInstalledPrefixNim*(
    toolUses: openArray[InterfaceToolUse]) =
  ## `repro_core/installed_prefix_nim.requireUsesAdmitInstalledPrefixNim` over
  ## an extracted interface's `uses:`, raising `BootstrapNimError`.
  try:
    requireUsesAdmitInstalledPrefixNim(toolUses.mapIt(it.rawConstraint))
  except InstalledPrefixNimError as err:
    raise newException(BootstrapNimError, err.msg)

proc provisionBootstrapNim*(storeRoot: string; route = bootstrapNimRoute();
                            cc = ""): string =
  ## Provision the recipe-compile Nim by ``route`` and return its path, or
  ## raise ``BootstrapNimError`` saying what, by which route, why, and what to
  ## do. Never looks at ``PATH``. ``cc`` is the bootstrap C compiler, which
  ## the ``bnrSource`` route builds Nim with.
  try:
    case route
    of bnrArchive:
      result = resolveTarballTool(bootstrapNimToolUse(), storeRoot).
        resolvedExecutablePath
    of bnrNix:
      result = resolveNixTool(bootstrapNimToolUse(), storeRoot).
        resolvedExecutablePath
    of bnrSource:
      if cc.len == 0:
        raise newException(OSError, "there is no bootstrap C compiler to " &
          "build it with")
      result = buildNimFromSourceThroughEdges(BootstrapNimVersion,
        BootstrapNimSourceTarballUrl, BootstrapNimSourceTarballSha256,
        storeRoot, cc, "")
    if result.len == 0:
      raise newException(OSError, "the route resolved no executable")
  except CatchableError as err:
    raise newException(BootstrapNimError,
      "could not provision the Nim compiler that compiles the recipe" &
      "\n  package: nim " & BootstrapNimVersion &
      "\n  route: " & describeBootstrapNimRoute(route) &
      "\n  tool store: " & storeRoot &
      "\n  failure: " & indentDetail(err.msg) &
      "\n  remedy: " & bootstrapNimRemedy())

proc bootstrapToolchainProvisioned*(mode: ToolProvisioningMode): bool =
  ## Whether ``ensureBootstrapToolchainEnv`` provisions the provider-compile
  ## toolchain under ``mode``: always, on every host.
  ##
  ## The toolchain that compiles a recipe's provider is the BOOTSTRAP's, not
  ## the recipe's: the recipe's ``defaultToolProvisioning`` can only be read
  ## after that compile. Gating the bootstrap on the mode therefore made it
  ## depend on something only ``REPRO_TOOL_PROVISIONING`` or a flag could say
  ## in advance, and a plain ``repro shell`` compiled the recipe with whatever
  ## ``nim`` and ``gcc`` were on ``PATH`` -- on a Windows host without the DIY
  ## ``env.ps1``, none (measured 2026-09-23). Absent a lock pin, the bootstrap
  ## provisions Nim as a regular package whatever the mode
  ## (reprobuild-specs/Distribution-And-Packaging.milestones.org, M5,
  ## "pin the provider-compile toolchain", rule 2). ``path`` mode is no
  ## exception: it says how a recipe's ``uses:`` tools resolve, and the
  ## recipe has not been read yet. A caller that wants a particular compiler
  ## says so with ``REPRO_NIM_COMPILER`` / ``REPRO_BOOTSTRAP_CC``.
  ##
  ## Linux and macOS used to keep the old gate (provision only under
  ## ``tarball`` / ``from-source``) because they had no route that worked in
  ## every mode: Linux resolved through Nix only, macOS had no arm at all.
  ## ``bootstrapNimRoute`` and ``bootstrapCRoute`` are those routes.
  discard mode
  true

proc ensureBootstrapToolchainEnv*(mode: ToolProvisioningMode;
                                  storeRoot: string) =
  ## MR5 — before the engine's interface-extract step shells out to
  ## `nim c`, publish `$REPRO_NIM_COMPILER` and `$REPRO_BOOTSTRAP_CC` (and,
  ## on Windows, `$CC`) naming a toolchain reprobuild chose on purpose, or
  ## STOP THE COMMAND saying why it could not.
  ##
  ## * A caller's `$REPRO_BOOTSTRAP_CC` is its explicit choice: it must name
  ##   an existing file by absolute path and pass the probe, or this raises.
  ##   Otherwise the C compiler comes from ``bootstrapCRoute`` via
  ##   ``provisionBootstrapCCompiler``.
  ## * A caller's `$REPRO_NIM_COMPILER` is its explicit choice and is kept as
  ##   given. Otherwise Nim comes from ``bootstrapNimRoute`` via
  ##   ``provisionBootstrapNim``.
  ##
  ## A provisioning failure raises (``BootstrapNimError``,
  ## ``BootstrapToolchainError`` / ``CCompilerUnusableError``). It used to be
  ## swallowed, after which ``nimCompilerPath()`` and ``hostCCompilerPath()``
  ## took whatever `nim` / `gcc` `PATH` offered, without a word -- the silent
  ## fallback M5 rule 2 rules out. The user decided (2026-09-30) that a
  ## bootstrap provisioning failure is a hard failure.
  ##
  ## The C compiler is resolved first because the ``bnrSource`` route builds
  ## Nim with it.
  ##
  ## MR9 — `$REPRO_BOOTSTRAP_CC` is the channel, not `$CC`:
  ## `hostCCompilerPath()` in `repro_interface_artifacts` consults it FIRST
  ## so the nim invocation gets `--gcc.exe:<bootstrap>` regardless of
  ## whether a (possibly bare / PATH-relative) `$CC` was inherited from
  ## env.ps1 or a parent shell. POSIX package actions stay free to select
  ## their declared compiler, so `$CC` is published only on Windows.
  if not bootstrapToolchainProvisioned(mode):
    return
  let effectiveStoreRoot =
    if storeRoot.len > 0: storeRoot
    else: getCurrentDir() / ".repro" / "tool-store"
  let probeCache = effectiveStoreRoot / "compiler-probes"
  var cc = getEnv(bootstrapCCompilerEnv)
  if cc.len > 0:
    if not cc.isAbsolute or not fileExists(extendedPath(cc)):
      raise newException(BootstrapToolchainError,
        bootstrapCCompilerEnv & "=" & cc & " does not name an " &
        "existing file by absolute path. " &
        cCompilerOverrideRemedy(bootstrapCUnsetSelects(bootstrapCRoute())))
    requireUsableCCompiler(cc, bootstrapCCompilerEnv &
      " (set in the environment)", probeCache, bootstrapSysrootArgs(),
      cCompilerOverrideRemedy(bootstrapCUnsetSelects(bootstrapCRoute())))
  else:
    let provisioned = provisionBootstrapCCompiler(effectiveStoreRoot)
    cc = provisioned.path
    if provisioned.sdkRoot.len > 0:
      putEnv(bootstrapSdkRootEnv, provisioned.sdkRoot)
  if getEnv(bootstrapNimCompilerEnv).len == 0:
    # The installed-prefix route first (§5.3 amendment N3): the Nim the
    # running image's prefix ships, then the per-host routes.
    let shipped =
      try:
        findInstalledPrefixNim(runningImagePrefixCandidates(),
          bootstrapNimToolUse().rawConstraint)
      except InstalledPrefixNimError as err:
        raise newException(BootstrapNimError, err.msg)
    if shipped.exe.len > 0:
      putEnv(InstalledPrefixNimEnvVar, shipped.version)
    else:
      delEnv(InstalledPrefixNimEnvVar)
    let nim =
      if shipped.exe.len > 0: shipped.exe
      else: provisionBootstrapNim(effectiveStoreRoot, cc = cc)
    bumpWindowsNimStack(nim)
    putEnv(bootstrapNimCompilerEnv, nim)
  publishBootstrapCompilerEnv(cc, defined(windows))

# ---------------------------------------------------------------------------
# M5 "pin the provider-compile toolchain": realizing a PINNED Nim.
#
# A project that pins its provider compiler (``packageSource "nim", "store"``
# and ``uses: "nim ==V"``) gets, from ``repro lock refresh``, a lock entry
# naming the official release archive for the lock's platform and its SHA-256
# (``repro_lock.LockedArchive``; ``repro_lock_gen/upstream_archives`` says
# which archive per platform and why). This realizes that pin through the
# same provisioning edges as everything else: a binary archive is one tarball
# edge, verified against the pinned digest; a source archive is the tarball
# edge plus the Nim source-build edge above, built with the bootstrap C
# compiler. Any failure raises, naming what failed; nothing here substitutes
# another Nim.
# ---------------------------------------------------------------------------

const
  PinnedNimArchiveBinary* = "binary"
  PinnedNimArchiveSource* = "source"
    ## Spelled as ``repro_lock.LockedArchiveBinary`` / ``LockedArchiveSource``;
    ## repeated rather than imported so this module does not depend on the
    ## lock reader.

proc pinnedNimArchiveToolUse*(version, url, sha256,
                              archiveType: string): InterfaceToolUse =
  ## The tarball package of a pinned BINARY Nim archive. For the
  ## bootstrap's own Windows Nim this is the same selector, URL, digest and
  ## lock identity as ``bootstrapNimToolUse``, so the two share one
  ## tool-store prefix.
  result = InterfaceToolUse(
    rawConstraint: "nim ==" & version,
    packageSelector: "nim@" & version,
    executableName: "nim",
    tarballProvisioning: @[InterfaceTarballProvisioning(
      packageName: "nim",
      url: url,
      sha256: sha256,
      archiveType: archiveType,
      executablePath: "bin/" & addFileExt("nim", ExeExt),
      stripComponents: 1,
      packageId: "nim@" & version,
      lockIdentity: "tarball:nim@" & version & ":sha256:" & sha256)])
  # The record is ``version``'s archive; without the version the range check
  # refuses the ``nim ==<version>`` this use asks for (as in
  # ``nimSourceToolUse``).
  result.tarballProvisioning[0].detail.version = version

type
  PinnedNimRealization* = object
    tree*: string
      ## The Nim distribution directory: ``bin/nim``, ``lib/``, ``config/``.
    executable*: string
    route*: string
      ## How it was realized, for diagnostics and narration.

proc provisionPinnedNim*(storeRoot, version, url, sha256, archiveType,
                         build: string): PinnedNimRealization =
  ## Realize the pinned Nim ``version`` from its lock-pinned archive into
  ## the tool store at ``storeRoot`` and return the distribution tree.
  ## Raises on any failure, including a download whose SHA-256 is not
  ## ``sha256``.
  if url.len == 0 or sha256.len != 64:
    raise newException(ValueError, "the pin for nim " & version &
      " names no archive URL and SHA-256 to realize it from")
  case build
  of PinnedNimArchiveBinary:
    let profile = resolveTarballTool(
      pinnedNimArchiveToolUse(version, url, sha256, archiveType), storeRoot)
    bumpWindowsNimStack(profile.resolvedExecutablePath)
    result = PinnedNimRealization(tree: profile.selectedStorePath,
      executable: profile.resolvedExecutablePath,
      route: "the official archive " & url & " (sha256 " & sha256 & ")")
  of PinnedNimArchiveSource:
    # Verify and unpack the pinned source archive FIRST (the same tarball
    # edge the build edge depends on, so the build below finds it cached):
    # bytes that do not match the pin are refused before a C compiler is
    # provisioned for a build that must not happen.
    discard resolveTarballTool(nimSourceToolUse(version, url, sha256),
      storeRoot)
    let cc = provisionBootstrapCCompiler(storeRoot)
    let exe = buildNimFromSourceThroughEdges(version, url, sha256, storeRoot,
      cc.path, cc.sdkRoot)
    result = PinnedNimRealization(tree: exe.parentDir.parentDir,
      executable: exe,
      route: "the official source archive " & url & " (sha256 " & sha256 &
        "), built with " & cc.path)
  else:
    raise newException(ValueError, "the pin for nim " & version &
      " names an archive of unknown kind \"" & build & "\" (expected " &
      PinnedNimArchiveBinary & " or " & PinnedNimArchiveSource & ")")

proc blake3HexBytes*(bytes: openArray[byte]): string =
  blake3.toHex(blake3.digest(bytes))

proc blake3HexText*(value: string): string =
  blake3.toHex(blake3.digest(value))

proc blake3HexFile*(path: string): string =
  blake3.toHex(blake3.digest(readFile(extendedPath(path))))

proc normalizeScoopVersionTag(value: string): string =
  result = value.strip()
  if result.startsWith("v") and result.len > 1 and result[1].isDigit():
    result = result[1 .. ^1]

proc parsePreferredVersionConstraint(spec: string):
    tuple[minInclusive, minExclusive, maxInclusive, maxExclusive, equality:
      string] =
  for raw in spec.split(','):
    var token = raw.strip()
    if token.len == 0:
      continue
    if token.startsWith(">="):
      result.minInclusive = token[2 .. ^1].strip()
    elif token.startsWith(">"):
      result.minExclusive = token[1 .. ^1].strip()
    elif token.startsWith("<="):
      result.maxInclusive = token[2 .. ^1].strip()
    elif token.startsWith("<"):
      result.maxExclusive = token[1 .. ^1].strip()
    elif token.startsWith("=="):
      result.equality = token[2 .. ^1].strip()
    elif token.startsWith("="):
      result.equality = token[1 .. ^1].strip()
    else:
      result.equality = token

proc parseVersionTokens(value: string): seq[int] =
  for chunk in value.split({'.', '-', '+'}):
    if chunk.len == 0:
      continue
    var n = 0
    var ok = true
    for ch in chunk:
      if not ch.isDigit():
        ok = false
        break
      n = n * 10 + (ord(ch) - ord('0'))
    if ok:
      result.add(n)

proc compareVersions(a, b: string): int =
  let ta = parseVersionTokens(a)
  let tb = parseVersionTokens(b)
  let n = max(ta.len, tb.len)
  for i in 0 ..< n:
    let va = if i < ta.len: ta[i] else: 0
    let vb = if i < tb.len: tb[i] else: 0
    if va < vb: return -1
    if va > vb: return 1
  cmp(a, b)

proc versionSatisfiesRange(version, constraint: string): bool =
  if constraint.len == 0:
    return true
  let parts = parsePreferredVersionConstraint(constraint)
  if parts.equality.len > 0:
    return compareVersions(version, parts.equality) == 0
  if parts.minInclusive.len > 0 and compareVersions(version,
      parts.minInclusive) < 0:
    return false
  if parts.minExclusive.len > 0 and compareVersions(version,
      parts.minExclusive) <= 0:
    return false
  if parts.maxInclusive.len > 0 and compareVersions(version,
      parts.maxInclusive) > 0:
    return false
  if parts.maxExclusive.len > 0 and compareVersions(version,
      parts.maxExclusive) >= 0:
    return false
  true

proc installedVersionSatisfies*(installedVersions: openArray[string];
                                pinnedVersion, preferredVersion: string):
    tuple[satisfied: bool; version: string] =
  ## M80 shared predicate: given the set of Scoop versions already
  ## installed on disk for an app (the exact-version directory leaves
  ## under `apps/<app>/`, `current` excluded), decide whether an
  ## already-installed version satisfies the package's version
  ## reference — independent of the current bucket head.
  ##
  ## This is the SINGLE decision both the apply-time adapter
  ## (`resolveScoopTool`, M77) and the plan-time package classifier
  ## (`repro_home_apply/package_catalog.resolveProfilePackage`, M80/GM4b)
  ## consult,
  ## so the dry-run plan and the real apply can never disagree on
  ## whether an installed package is a cache-hit.
  ##
  ## Semantics — mirrors M77's `resolveScoopTool`:
  ##   * pinned (`pinnedVersion` non-empty): satisfied iff that exact
  ##     version is installed. `resolveScoopTool` treats the pinned
  ##     version's on-disk install tree as a cache-hit and performs no
  ##     install, so the bucket head is irrelevant.
  ##   * ranged (`preferredVersion` non-empty): satisfied iff some
  ##     installed version satisfies the range; the highest such
  ##     version is returned (matching `resolveScoopTool`'s
  ##     `installedSatisfying` pick).
  ##   * bare reference (both empty — the shape a `home.nim` package
  ##     reference always has): satisfied by ANY installed version.
  ##
  ## A NOT-installed reference is never satisfied here — the caller
  ## then classifies it as a genuine install/`realize`.
  let pinned = normalizeScoopVersionTag(pinnedVersion)
  if pinned.len > 0:
    for installed in installedVersions:
      if normalizeScoopVersionTag(installed) == pinned:
        return (true, installed)
    return (false, "")
  var best = ""
  for installed in installedVersions:
    let norm = normalizeScoopVersionTag(installed)
    if preferredVersion.len == 0 or versionSatisfiesRange(norm,
        preferredVersion):
      if best.len == 0 or compareVersions(norm,
          normalizeScoopVersionTag(best)) > 0:
        best = installed
  (best.len > 0, best)

proc scoopExecutableName(): string =
  when defined(windows):
    "scoop.cmd"
  else:
    "scoop"

proc resolveScoopExecutable(scoopOverride: string): string =
  if scoopOverride.len > 0 and fileExists(extendedPath(scoopOverride)):
    return scoopOverride
  let envOverride = getEnv("REPROBUILD_SCOOP_BINARY")
  if envOverride.len > 0 and fileExists(extendedPath(envOverride)):
    return envOverride
  # scoop.exe is just a CLI launcher around the PowerShell entry point,
  # but on Windows hosts the typical install ships scoop.cmd / scoop.ps1
  # under <scoopRoot>/shims. Walk PATH explicitly to surface
  # EScoopMissing when the user removed it.
  for candidate in @["scoop.cmd", "scoop.exe", "scoop.ps1", "scoop"]:
    let resolved = findExe(candidate)
    if resolved.len > 0:
      return resolved
  ""

proc selectScoopProvisioning*(useDef: InterfaceToolUse;
                              target = hostRealizationTarget()):
    InterfaceScoopProvisioning =
  ## The ``uses:`` scoop selection — ``realization_selection.
  ## selectScoopRecord``, the selection a home profile makes for the same
  ## package (Provisioning-Contributions.md §"Profile Package References") —
  ## under the resolver's provisioning pin (``contributorPin``), as for nix,
  ## and filtered by the ``uses:`` version range as it is unpinned.
  # Selection step 1: a package declared for other platforms is refused by
  # reason before any record of this kind is looked at.
  refuseUnavailableForUse(useDef, target)
  let pin = contributorPin(useDef)
  let locked = lockedCandidates(useDef, useDef.scoopProvisioning)
  let versionRange = requestedUsesVersionRange(useDef)
  if locked.records.len == 0:
    refuseLockedRealizationMissing(useDef, "scoop", "")
  let choice = selectScoopRecord(locked.records, target, "", pin,
    versionRange = versionRange)
  if choice.status != kcSelected:
    raise selectionFailure(useDef, rkScoop, choice,
      selectScoopRecord(useDef.scoopProvisioning, target, "", none(string),
        versionRange = versionRange),
      pin, target)
  useDef.scoopProvisioning[locked.positions[choice.index]]

proc scoopAcquisitionPlan*(useDef: InterfaceToolUse;
                           target = hostRealizationTarget()):
    ScoopAcquisitionPlan =
  # Before "declares no records of this kind": a package unavailable on the
  # target is refused by that reason, whatever its records.
  refuseUnavailableForUse(useDef, target)
  if useDef.scoopProvisioning.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: package \"" & useDef.packageSelector &
      "\" requested by uses \"" & useDef.rawConstraint &
      "\" does not declare provisioning: scoopApp metadata" &
      noProvisioningAtAllHint(useDef))
  let selected = selectScoopProvisioning(useDef, target)
  if selected.bucket.len == 0 or selected.app.len == 0 or
      selected.executablePath.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: incomplete scoopApp metadata for package \"" &
      useDef.packageSelector & "\"")
  if selected.version.len == 0 and selected.preferredVersion.len == 0:
    raise newException(ValueError,
      "tool-resolution failed: scoopApp for \"" & useDef.packageSelector &
      "\" must declare version or preferredVersion")
  let packageId =
    if selected.packageId.len > 0:
      selected.packageId
    else:
      selected.bucket & "/" & selected.app
  let lockIdentity = scoopRealizationLockIdentity(selected)
  ScoopAcquisitionPlan(
    packageSelector: useDef.packageSelector,
    packageId: packageId,
    bucket: selected.bucket,
    app: selected.app,
    version: selected.version,
    preferredVersion: selected.preferredVersion,
    manifestChecksum: selected.manifestChecksum,
    manifestUrl: selected.manifestUrl,
    declaredExecutablePath: selected.executablePath,
    requiresExecutionProfileChecksum:
      selected.requiresExecutionProfileChecksum,
    lockIdentity: contributorLockIdentity(selected.contributor,
      useDef.provisioningPin, lockIdentity))

proc resolveScoopRoot(scoopOverride: string): string =
  let explicit = getEnv("SCOOP")
  if explicit.len > 0:
    return explicit
  if scoopOverride.len > 0:
    let parent = scoopOverride.parentDir.parentDir
    if dirExists(extendedPath(parent / "apps")):
      return parent
  let home = getEnv("USERPROFILE", getEnv("HOME"))
  if home.len > 0:
    return home / "scoop"
  ""

proc readScoopManifest(scoopRoot, bucket, app: string): tuple[
    raw: string; version: string; checksum: string; path: string] =
  let manifestPath = scoopRoot / "buckets" / bucket / "bucket" / (app & ".json")
  if not fileExists(extendedPath(manifestPath)):
    raise newException(EScoopBucketMissing,
      "EScoopBucketMissing: bucket manifest not present at " & manifestPath)
  var raw: string
  try:
    raw = readFile(extendedPath(manifestPath))
  except CatchableError as err:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": " & err.msg)
  var parsed: JsonNode
  try:
    parsed = parseJson(raw)
  except CatchableError as err:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": " & err.msg)
  if parsed.kind != JObject:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": top-level JSON is not an object")
  if not parsed.hasKey("version"):
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": missing version field")
  let version = parsed["version"].getStr()
  if version.len == 0:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": empty version field")
  result = (raw: raw, version: version, checksum: blake3HexText(raw),
    path: manifestPath)

# ---------------------------------------------------------------------------
# M74: Scoop manifest `bin`-field parser.
#
# A Scoop app's manifest declares which executables it exposes via the
# `bin` field. The authoritative on-disk executable layout VARIES per
# app — `gh` keeps its executable at `<versionDir>/bin/gh.exe`, others
# place it at the version root — so the adapter MUST resolve executable
# paths from the manifest rather than assume a fixed `bin/` layout.
#
# `bin` takes these forms (all handled here):
#   * a single string:   "bin": "gh.exe"  /  "bin": "bin\\gh.exe"
#   * an array of strings: "bin": ["a.exe", "sub\\b.exe"]
#   * an array whose entries may themselves be [path, alias, args]
#     arrays: "bin": [["bin\\app.exe", "app", "--flag"]] — the FIRST
#     element is the executable path (the 2nd/3rd are shim alias/args).
#   * mixed arrays (some entries strings, some arrays) are allowed.
# Every path is relative to the app's version directory and may use
# `\` or `/`; both are normalized to the host `DirSep`.
#
# A manifest with NO `bin` field is valid — some apps are libraries or
# `env_add_path`-only. The parser returns an empty seq in that case;
# the realize step treats that as "no executable, no launcher" and
# does NOT raise.
proc normalizeScoopBinPath(raw: string): string =
  ## Normalize a manifest `bin` path: trim, collapse separators to the
  ## host `DirSep`. The path stays relative to the version directory.
  raw.strip().replace('/', DirSep).replace('\\', DirSep)

proc parseScoopManifestBin*(manifestNode: JsonNode; manifestPath: string):
    seq[string] =
  ## Parse the `bin` field of an already-parsed Scoop manifest JSON node
  ## into a list of executable paths relative to the version directory.
  ## Handles the string / array-of-strings / array-of-`[path,alias,args]`
  ## forms (and mixtures). Returns an empty seq when there is no `bin`
  ## field. Raises `EScoopManifestUnreadable` for a structurally invalid
  ## `bin` field (e.g. a number, or an array entry that is neither a
  ## string nor a non-empty array whose first element is a string).
  if manifestNode.isNil or manifestNode.kind != JObject:
    return @[]
  let binNode = manifestNode{"bin"}
  if binNode.isNil:
    return @[]
  case binNode.kind
  of JString:
    let p = normalizeScoopBinPath(binNode.getStr(""))
    if p.len > 0:
      result.add(p)
  of JArray:
    for entry in binNode:
      case entry.kind
      of JString:
        let p = normalizeScoopBinPath(entry.getStr(""))
        if p.len > 0:
          result.add(p)
      of JArray:
        # `[path, alias, args]` — only the first element is the path.
        if entry.len == 0 or entry[0].kind != JString:
          raise newException(EScoopManifestUnreadable,
            "EScoopManifestUnreadable: " & manifestPath &
            ": bin array entry is not a [path, ...] array with a " &
            "string first element")
        let p = normalizeScoopBinPath(entry[0].getStr(""))
        if p.len > 0:
          result.add(p)
      else:
        raise newException(EScoopManifestUnreadable,
          "EScoopManifestUnreadable: " & manifestPath &
          ": bin array entry is neither a string nor a [path, ...] array")
  else:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath &
      ": bin field is neither a string nor an array")

proc manifestDeclaresShortcuts*(manifestNode: JsonNode): bool =
  ## M75: a Scoop manifest's `shortcuts` field is the reliable signal
  ## that the app is a GUI application with a Start Menu entry. Its mere
  ## PRESENCE (as a non-empty JSON array) is what matters — Reprobuild
  ## never creates the shortcut, it only reads the field to decide that
  ## the app must NOT be exec-probed (a GUI app launched with
  ## `--version` opens the full application and never exits).
  if manifestNode.isNil or manifestNode.kind != JObject:
    return false
  let node = manifestNode{"shortcuts"}
  if node.isNil:
    return false
  # Scoop's `shortcuts` is an array of `[target, name, ...]` entries.
  result = node.kind == JArray and node.len > 0

proc readInstalledManifestBin*(versionDir: string):
    tuple[binPaths: seq[string]; manifestPath: string; present: bool;
          hasShortcuts: bool] =
  ## Read the installed app's `manifest.json` (Scoop copies the bucket
  ## manifest into `<versionDir>/manifest.json` on install) and parse
  ## its `bin` field. `present` is false when no `manifest.json` exists
  ## in the version directory — the caller decides whether that is an
  ## error (it is not for M74: the realize step then has no manifest
  ## `bin` to honor and falls back to the package-declared path).
  ## M75: `hasShortcuts` reports whether the manifest declares a
  ## `shortcuts` field — the GUI-app signal that suppresses exec-probing.
  let manifestPath = versionDir / "manifest.json"
  result.manifestPath = manifestPath
  if not fileExists(extendedPath(manifestPath)):
    result.present = false
    return
  result.present = true
  var parsed: JsonNode
  try:
    parsed = parseJson(readFile(extendedPath(manifestPath)))
  except CatchableError as err:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath & ": " & err.msg)
  if parsed.kind != JObject:
    raise newException(EScoopManifestUnreadable,
      "EScoopManifestUnreadable: " & manifestPath &
      ": installed manifest top-level JSON is not an object")
  result.binPaths = parseScoopManifestBin(parsed, manifestPath)
  result.hasShortcuts = manifestDeclaresShortcuts(parsed)

proc selectPrimaryScoopExecutable*(binPaths: seq[string];
                                   preferredLeaf, appName: string): string =
  ## Pick the primary executable from the manifest-declared `bin` paths.
  ## The home-apply launcher model exports ONE command per package, so
  ## the adapter records one primary executable. Selection order:
  ##   1. the `bin` entry whose leaf name matches `preferredLeaf` (the
  ##      package-declared executable path's leaf — e.g. `gh.exe`);
  ##   2. the `bin` entry whose leaf matches `<appName>.exe` / `appName`;
  ##   3. the first declared `bin` entry.
  ## Returns "" when `binPaths` is empty (a manifest with no `bin`).
  if binPaths.len == 0:
    return ""
  let wantLeaf = extractFilename(preferredLeaf).toLowerAscii()
  if wantLeaf.len > 0:
    for p in binPaths:
      if extractFilename(p).toLowerAscii() == wantLeaf:
        return p
  let appLeafExe = (appName & ".exe").toLowerAscii()
  let appLeaf = appName.toLowerAscii()
  for p in binPaths:
    let leaf = extractFilename(p).toLowerAscii()
    if leaf == appLeafExe or leaf == appLeaf:
      return p
  binPaths[0]

# ---------------------------------------------------------------------------
# M75: GUI-application detection — PE subsystem inspection.
#
# The second GUI signal (after the manifest `shortcuts` field) is the
# primary executable's PE subsystem. A Windows PE Optional header
# carries a `Subsystem` field:
#   * IMAGE_SUBSYSTEM_WINDOWS_GUI (2) — a windowed GUI application; an
#     `--version` exec-probe launches the full app, which never exits.
#   * IMAGE_SUBSYSTEM_WINDOWS_CUI (3) — a console application; an
#     `--version` probe prints and exits — safe (and useful) to probe.
#
# PE layout walked here (all offsets bounds-checked):
#   offset 0x00  : DOS header — must start with the `MZ` magic.
#   offset 0x3C  : `e_lfanew`, a uint32 LE pointing at the PE header.
#   <pe>+0x00    : the 4-byte PE signature `PE\0\0`.
#   <pe>+0x04    : the 20-byte COFF file header.
#   <pe>+0x18    : the Optional header begins (PE-sig 4 + COFF 20).
#   <opt>+0x44   : the `Subsystem` field, a uint16 LE — i.e. at
#                  `<pe> + 4 + 20 + 0x44` = `<pe> + 0x5C` from the PE
#                  signature start.
# A file too small, not a PE, or otherwise malformed yields the
# `unknown` result and the caller falls back to the `shortcuts` signal.
type
  PeSubsystem* = enum
    pssUnknown   ## not a PE / too small / malformed — undetermined
    pssConsole   ## IMAGE_SUBSYSTEM_WINDOWS_CUI (3)
    pssGui       ## IMAGE_SUBSYSTEM_WINDOWS_GUI (2)

const
  imageSubsystemWindowsGui = 2'u16
  imageSubsystemWindowsCui = 3'u16

proc readU16LeAt(data: openArray[byte]; offset: int): tuple[ok: bool;
    value: uint16] =
  ## Bounds-checked little-endian uint16 read.
  if offset < 0 or offset + 1 >= data.len:
    return (ok: false, value: 0'u16)
  (ok: true, value: uint16(data[offset]) or
    (uint16(data[offset + 1]) shl 8))

proc readU32LeAt(data: openArray[byte]; offset: int): tuple[ok: bool;
    value: uint32] =
  ## Bounds-checked little-endian uint32 read.
  if offset < 0 or offset + 3 >= data.len:
    return (ok: false, value: 0'u32)
  (ok: true, value: uint32(data[offset]) or
    (uint32(data[offset + 1]) shl 8) or
    (uint32(data[offset + 2]) shl 16) or
    (uint32(data[offset + 3]) shl 24))

proc peExecutableSubsystem*(path: string): PeSubsystem =
  ## Inspect the PE Optional header `Subsystem` field of the executable
  ## at `path`. Returns `pssUnknown` for anything that is not a
  ## well-formed PE — including a `.cmd`/`.bat`/`.ps1` script, which is
  ## a console script and is handled by the caller as console.
  ##
  ## Every offset is bounds-checked; a truncated or malformed file
  ## degrades gracefully to `pssUnknown` rather than reading OOB.
  let ext = path.splitFile.ext.toLowerAscii()
  if ext in [".cmd", ".bat", ".ps1"]:
    # A script "executable" — not a PE; the caller treats it as console.
    return pssUnknown
  if not fileExists(extendedPath(path)):
    return pssUnknown
  var data: string
  try:
    data = readFile(extendedPath(path))
  except CatchableError:
    return pssUnknown
  let bytes = cast[seq[byte]](data)
  # DOS header: `MZ` magic at offset 0.
  if bytes.len < 0x40 or bytes[0] != byte('M') or bytes[1] != byte('Z'):
    return pssUnknown
  # `e_lfanew` (uint32 LE) at offset 0x3C points at the PE header.
  let lfanew = readU32LeAt(bytes, 0x3C)
  if not lfanew.ok:
    return pssUnknown
  let peOffset = int(lfanew.value)
  # PE signature `PE\0\0` (4 bytes) at peOffset.
  if peOffset < 0 or peOffset + 4 > bytes.len:
    return pssUnknown
  if bytes[peOffset] != byte('P') or bytes[peOffset + 1] != byte('E') or
     bytes[peOffset + 2] != 0'u8 or bytes[peOffset + 3] != 0'u8:
    return pssUnknown
  # Optional header `Subsystem` (uint16 LE) at PE-sig(4) + COFF(20) +
  # 0x44 = peOffset + 0x5C.
  let subsystem = readU16LeAt(bytes, peOffset + 0x5C)
  if not subsystem.ok:
    return pssUnknown
  case subsystem.value
  of imageSubsystemWindowsGui: pssGui
  of imageSubsystemWindowsCui: pssConsole
  else: pssUnknown

proc scoopAppIsGuiApplication*(manifestHasShortcuts: bool;
                               primaryExecutablePath: string): bool =
  ## M75 GUI-application decision. A realized Scoop app is treated as a
  ## GUI / non-exec-probeable app when EITHER:
  ##   * its installed manifest declares a `shortcuts` field (the
  ##     reliable Scoop GUI signal), OR
  ##   * its primary executable's PE subsystem is the GUI subsystem.
  ## A `.cmd`/`.bat`/`.ps1` script, or any non-PE / undetermined file,
  ## is NOT GUI on the PE signal — it falls through to the `shortcuts`
  ## result. For a GUI app the post-realize verification is
  ## presence-on-disk only and the binary is never executed.
  if manifestHasShortcuts:
    return true
  if primaryExecutablePath.len > 0:
    return peExecutableSubsystem(primaryExecutablePath) == pssGui
  false

proc deleteJunctionDir(target: string) =
  if not dirExists(extendedPath(target)):
    return
  when defined(windows):
    # Use cmd's rmdir which removes the junction reparse point without
    # following into the target directory.
    let res = execCmdEx("cmd /c rmdir " & quoteShell(target))
    if res.exitCode != 0 and dirExists(extendedPath(target)):
      removeDir(extendedPath(target))
  else:
    removeDir(extendedPath(target))

proc createScoopJunction(target, source: string) =
  ## Creates an NTFS junction (or symlink on POSIX) from `target` to `source`.
  if not dirExists(extendedPath(source)):
    raise newException(EScoopJunctionFailed,
      "EScoopJunctionFailed: junction source missing: " & source)
  createDir(extendedPath(target.parentDir))
  deleteJunctionDir(target)
  when defined(windows):
    let res = execCmdEx("cmd /c mklink /J " & quoteShell(target) & " " &
      quoteShell(source))
    if res.exitCode != 0 or not dirExists(extendedPath(target)):
      raise newException(EScoopJunctionFailed,
        "EScoopJunctionFailed: mklink /J " & target & " -> " & source &
        " exited " & $res.exitCode & "\n" & res.output)
  else:
    try:
      createSymlink(extendedPath(source), extendedPath(target))
    except OSError as err:
      raise newException(EScoopJunctionFailed,
        "EScoopJunctionFailed: createSymlink " & target & " -> " &
        source & ": " & err.msg)

proc readJunctionTarget*(junctionPath: string): string =
  ## The target a junction/symlink names, or "" if it cannot be read. Read
  ## from the reparse point itself (`repro_core/link_target`); this used to
  ## scrape `cmd /c dir /AL` of the parent directory, which matched the
  ## first junction whose line merely CONTAINED the leaf name.
  try:
    readSymlinkTarget(extendedPath(junctionPath))
  except OSError:
    ""

proc fileTreeListing(root: string): seq[string] =
  if not dirExists(extendedPath(root)):
    return
  # TODO(win-longpath): walk results escape; needs review
  for path in walkDirRec(root, yieldFilter = {pcFile, pcLinkToFile},
      relative = true):
    result.add(path.replace('\\', '/'))
  result.sort()

proc executionProfilePayload*(prefix: string;
                              relativeExecutablePath: string): string =
  ## Deterministic serialization of the post-install file tree at `prefix`,
  ## anchored on the declared executable. The serialization is:
  ##   reprobuild.scoop.executionProfile.v1\n
  ##   exe:<relative-path>\n
  ##   blake3:<hex of declared executable bytes>\n
  ##   files:<count>\n
  ##   <relative-path>\t<size>\t<blake3>\n  (sorted by path)
  ## A user-installed antivirus or a `scoop update` that rewrites any byte
  ## in the install tree will change this serialization, and therefore the
  ## stored execution-profile checksum.
  let normalizedExe = relativeExecutablePath.replace('\\', '/')
  result.add("reprobuild.scoop.executionProfile.v1\n")
  result.add("exe:" & normalizedExe & "\n")
  let executable = prefix / relativeExecutablePath
  if fileExists(extendedPath(executable)):
    result.add("blake3:" & blake3HexFile(executable) & "\n")
  else:
    result.add("blake3:missing\n")
  let entries = fileTreeListing(prefix)
  result.add("files:" & $entries.len & "\n")
  for entry in entries:
    let absolute = prefix / entry
    if fileExists(extendedPath(absolute)):
      let size = getFileSize(extendedPath(absolute))
      let digest = blake3HexFile(absolute)
      result.add(entry & "\t" & $size & "\t" & digest & "\n")
    else:
      result.add(entry & "\t0\tmissing\n")

proc executionProfileChecksum*(prefix: string;
                               relativeExecutablePath: string): string =
  ## Stable BLAKE3-256 over the deterministic execution-profile serialization
  ## from `executionProfilePayload`.
  blake3HexText(executionProfilePayload(prefix, relativeExecutablePath))

proc scoopReceiptPath(prefix: string): string =
  prefix / ".repro-receipt.json"

proc writeScoopReceipt(prefix: string; plan: ScoopAcquisitionPlan;
                       resolvedVersion, manifestChecksum,
                       executionProfileChecksum, scoopRoot, junctionTarget,
                       resolvedExecutablePath: string;
                       practicalHardening: PracticalHardening;
                       relativeExecutablePath: string;
                       manifestBinPaths: seq[string]) =
  ## M74: `relativeExecutablePath` is the manifest-resolved primary
  ## executable path relative to the version dir (the junction target);
  ## it is written as `declaredExecutablePath` so the launch-time
  ## `verifyScoopExecutionProfile` recomputes the execution profile
  ## against the SAME path the realize step used. `manifestBinPaths`
  ## records every manifest-declared `bin` entry for provenance.
  let binPathsJson = newJArray()
  for p in manifestBinPaths:
    binPathsJson.add(newJString(p))
  let receipt = %*{
    "adapter": "scoop",
    "adapterStrength": "weak",
    "practicalHardening": practicalHardeningName(practicalHardening),
    "packageSelector": plan.packageSelector,
    "packageId": plan.packageId,
    "bucket": plan.bucket,
    "app": plan.app,
    "pinnedVersion": plan.version,
    "preferredVersion": plan.preferredVersion,
    "resolvedVersion": resolvedVersion,
    "manifestChecksum": manifestChecksum,
    "declaredManifestChecksum": plan.manifestChecksum,
    "executionProfileChecksum": executionProfileChecksum,
    "requiresExecutionProfileChecksum":
      plan.requiresExecutionProfileChecksum,
    "scoopRoot": scoopRoot,
    "junctionTarget": junctionTarget,
    "declaredExecutablePath":
      (if relativeExecutablePath.len > 0: relativeExecutablePath
       else: plan.declaredExecutablePath),
    "packageDeclaredExecutablePath": plan.declaredExecutablePath,
    "manifestBin": binPathsJson,
    "resolvedExecutablePath": resolvedExecutablePath,
    "lockIdentity": plan.lockIdentity,
    "realizationBoundary": prefix
  }
  createDir(extendedPath(prefix))
  writeFile(extendedPath(scoopReceiptPath(prefix)), receipt.pretty())

proc safeScoopSegment(value, fallback: string): string =
  for ch in value:
    if ch in {'a' .. 'z'} or ch in {'A' .. 'Z'} or ch in {'0' .. '9'} or
        ch in {'-', '_', '.'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = fallback

proc scoopAppsDir(scoopRoot, app: string): string =
  scoopRoot / "apps" / app

proc runScoopInstall(scoopExecutable, scoopRoot, bucket, app: string;
                     version: string) =
  var args: seq[string] = @[]
  let isPowerShell = scoopExecutable.endsWith(".ps1")
  let appRef = bucket & "/" & app &
    (if version.len > 0: "@" & version else: "")
  # `--no-update-scoop` skips Scoop's "is_scoop_outdated → scoop-update"
  # branch. We don't want unrelated upstream bucket updates running as
  # a side effect of acquisition; the package author already pinned
  # what we resolve against (the bucket head + manifestChecksum).
  let invocation: seq[string] =
    if isPowerShell:
      @["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
        scoopExecutable, "install", "--no-update-scoop", appRef]
    else:
      @[scoopExecutable, "install", "--no-update-scoop", appRef]
  let command = invocation.mapIt(quoteShell(it)).join(" ")
  putEnv("SCOOP", scoopRoot)
  let res = execCmdEx(command)
  if res.exitCode != 0:
    raise newException(EScoopInstallFailed,
      "EScoopInstallFailed: scoop install " & appRef &
      " (root=" & scoopRoot & ") exited " & $res.exitCode & "\n" & res.output)

proc parseScoopProvenance*(provenance: string): tuple[
    ok: bool, bucket, app, version: string] =
  ## Parse a recorded Scoop provenance string `"scoop:<bucket>/<app>@<version>"`
  ## (or `"scoop:<bucket>/<app>"`).
  if not provenance.startsWith("scoop:"):
    return (false, "", "", "")
  let body = provenance["scoop:".len .. ^1]
  let slash = body.find('/')
  if slash <= 0 or slash + 1 >= body.len:
    return (false, "", "", "")
  let bucket = body[0 ..< slash]
  let rest = body[slash + 1 .. ^1]
  let at = rest.find('@')
  if at < 0:
    return (true, bucket, rest, "")
  if at == 0:
    return (false, "", "", "")
  let app = rest[0 ..< at]
  let version = if at + 1 < rest.len: rest[at + 1 .. ^1] else: ""
  result = (true, bucket, app, version)

proc resolveScoopRootFor*(scoopOverride = ""): string =
  ## The Scoop root a removal plan is computed against: the same root
  ## `uninstallScoopApp` would act on.
  resolveScoopRoot(resolveScoopExecutable(scoopOverride))

proc uninstallScoopApp*(app: string; scoopOverride = "") =
  ## Uninstall a whole Scoop application (`scoop uninstall <app>`, which
  ## removes EVERY version) and ensure `<scoopRoot>/apps/<app>` is gone.
  ## Called only for an `sraUninstallApp` removal plan
  ## (`scoop_removal.planScoopAppRemoval`): the transition was given
  ## `--uninstall-from-scoop`, every installed version is one Reprobuild
  ## installed, and no root other than the transitioning state directory's
  ## own `profile` roots holds any prefix of the app
  ## (Scoop-Catalog-Adapter.md § Opt-In Cleanup Governed by Store GC Roots).
  if app.len == 0:
    return
  let scoopExe = resolveScoopExecutable(scoopOverride)
  let scoopRoot = resolveScoopRoot(scoopExe)
  if scoopRoot.len == 0:
    return
  let appsDir = scoopAppsDir(scoopRoot, app)
  if not dirExists(extendedPath(appsDir)):
    return
  if scoopExe.len > 0:
    let isPowerShell = scoopExe.endsWith(".ps1")
    let invocation: seq[string] =
      if isPowerShell:
        @["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File",
          scoopExe, "uninstall", app]
      else:
        @[scoopExe, "uninstall", app]
    let command = invocation.mapIt(quoteShell(it)).join(" ")
    putEnv("SCOOP", scoopRoot)
    discard execCmdEx(command)
  if dirExists(extendedPath(appsDir)):
    # `scoop uninstall` was unavailable or left the tree behind. Remove it
    # junction-aware: a version directory links `<scoopRoot>/persist/<app>`
    # by junction, and `os.removeDir` would follow it into the user's
    # persisted data.
    removeJunctionAware(appsDir)

proc determinePracticalHardening(plan: ScoopAcquisitionPlan;
                                 executionProfileCaptured: bool):
    PracticalHardening =
  let pinned = plan.version.len > 0
  if pinned:
    if executionProfileCaptured: phPinnedAndProfileVerified else: phPinned
  else:
    if executionProfileCaptured: phRangedAndProfileVerified else: phRanged

proc realizeScoopTool(useDef: InterfaceToolUse; storeRoot: string;
                      scoopOverride = ""): PathOnlyToolProfile =
  ## The Scoop realization itself: install (or reuse) the app, junction it
  ## into the tool store, verify it, and return its profile. Run only by the
  ## `"scoop"` provisioning edge's executor; `resolveScoopTool` is the entry
  ## point.
  let plan = scoopAcquisitionPlan(useDef)
  let scoopExe = resolveScoopExecutable(scoopOverride)
  if scoopExe.len == 0:
    raise newException(EScoopMissing,
      "EScoopMissing: scoop is not installed or not on PATH. " &
      "Install Scoop from https://scoop.sh/ before running --tool-provisioning=scoop.")

  let scoopRoot = resolveScoopRoot(scoopExe)
  if scoopRoot.len == 0:
    raise newException(EScoopMissing,
      "EScoopMissing: could not determine Scoop root (SCOOP env var unset and " &
      "no USERPROFILE/HOME available)")

  if not dirExists(extendedPath(scoopRoot / "buckets" / plan.bucket)):
    raise newException(EScoopBucketMissing,
      "EScoopBucketMissing: bucket directory not present at " &
      (scoopRoot / "buckets" / plan.bucket) &
      ". The test fixture or operator must run `scoop bucket add " &
      plan.bucket & " <url>` before --tool-provisioning=scoop.")

  let manifest = readScoopManifest(scoopRoot, plan.bucket, plan.app)
  let manifestVersion = normalizeScoopVersionTag(manifest.version)
  let manifestChecksum = manifest.checksum
  if plan.manifestChecksum.len > 0 and
      manifestChecksum != plan.manifestChecksum:
    raise newException(EScoopManifestChecksumMismatch,
      "EScoopManifestChecksumMismatch: bucket manifest " & manifest.path &
      " has blake3 " & manifestChecksum & " but the package declared " &
      plan.manifestChecksum)

  let appsDir = scoopAppsDir(scoopRoot, plan.app)

  # M77: the bucket-head equality check (pinned path) and the
  # `preferredVersion` range check (unpinned path) only matter when an
  # install FROM THE BUCKET is actually required. When the wanted
  # version is already installed under `appsDir`, `resolveScoopTool`
  # uses the on-disk version directory as a cache-hit and performs no
  # `scoop install`, so the current bucket head is irrelevant — a
  # `scoop update` that moved the bucket head past the installed
  # version must not fail a non-destructive home realization. The
  # checks are kept verbatim for the genuine install-required case (the
  # bucket cannot supply a version it does not currently publish).
  proc installedScoopVersions(): seq[string] =
    ## The exact-version directories present under `appsDir` (Scoop's
    ## per-app install tree). `current` is a junction, not a version.
    if not dirExists(extendedPath(appsDir)):
      return @[]
    # TODO(win-longpath): walk results escape; needs review
    for kind, path in walkDir(appsDir, relative = true):
      if kind in {pcDir, pcLinkToDir}:
        let leaf = path.extractFilename
        if leaf.len > 0 and leaf != "current":
          result.add(leaf)

  # M80: the installed-version cache-hit decision is the shared
  # `installedVersionSatisfies` predicate — the SAME predicate the
  # plan-time package classifier (`repro_home_apply/package_catalog.
  # resolveProfilePackage`) consults, so a `repro home apply --plan` dry run
  # and the real `repro home apply` can never disagree on whether an
  # installed-but-bucket-drifted package is a cache-hit.
  let installedHit = installedVersionSatisfies(installedScoopVersions(),
    plan.version, plan.preferredVersion)
  let resolvedVersion =
    if plan.version.len > 0:
      let pinned = normalizeScoopVersionTag(plan.version)
      # Cache-hit: the pinned version's install tree is already on disk.
      # No install is performed, so the bucket head does not matter.
      if installedHit.satisfied:
        normalizeScoopVersionTag(installedHit.version)
      elif manifestVersion != pinned:
        # An install is required and the bucket cannot supply `pinned`.
        raise newException(EScoopVersionMismatch,
          "EScoopVersionMismatch: package pinned " & pinned &
          " but bucket head is " & manifestVersion &
          " (manifest=" & manifest.path & ")")
      else:
        pinned
    else:
      # Unpinned: when the bucket head satisfies the range, resolve to
      # it exactly as before (the M55 contract — a ranged plan follows
      # the bucket head, and if that version is already installed it is
      # reused below, otherwise it is installed). M77 relaxes ONLY the
      # failure case: when the bucket head does NOT satisfy the range,
      # an already-installed version that DOES satisfy it is resolved as
      # a cache-hit instead of raising — because no install from the
      # bucket is performed and the bucket head is then irrelevant.
      if versionSatisfiesRange(manifestVersion, plan.preferredVersion):
        manifestVersion
      elif installedHit.satisfied:
        installedHit.version
      else:
        # Nothing satisfying is installed and the bucket head cannot
        # supply the range — an install is required and unsatisfiable.
        raise newException(EScoopVersionMismatch,
          "EScoopVersionMismatch: bucket head " & manifestVersion &
          " does not satisfy preferredVersion " & plan.preferredVersion &
          " (manifest=" & manifest.path & ")")

  let versionDir = appsDir / resolvedVersion
  if not dirExists(extendedPath(versionDir)):
    runScoopInstall(scoopExe, scoopRoot, plan.bucket, plan.app,
      resolvedVersion)
    if not dirExists(extendedPath(versionDir)):
      raise newException(EScoopInstallFailed,
        "EScoopInstallFailed: post-install directory missing: " & versionDir)
    # Install provenance (Scoop-Catalog-Adapter.md § Install Provenance):
    # only a version Reprobuild installed may later be removed by
    # `--uninstall-from-scoop`. A version found already on disk (the
    # cache-hit branch above) is adopted and never recorded here.
    recordScoopInstall(storeRoot, scoopRoot, plan.bucket, plan.app,
      resolvedVersion)

  # Compute the canonical M56 prefix path. The realization hash is
  # derived from (bucket, app, resolvedVersion, manifestChecksum), in the
  # spirit of the legacy `realizationKey`, while the prefix now lives in
  # the standard `prefixes/<package>/<version>-<hash>/` shape (the first
  # 40 hex of the hash; `unifiedPrefixPath`).
  let scoopPackageName = safeStoreSegment("scoop." & plan.bucket & "." &
    plan.app, "scoop-app")
  let unified = unifiedPrefixPath(storeRoot, scoopPackageName,
    resolvedVersion, "scoop", plan.lockIdentity,
    plan.declaredExecutablePath, "scoop://" & plan.bucket & "/" &
    plan.app & "@" & resolvedVersion, manifestChecksum,
    [plan.bucket, plan.app])
  let prefix = unified.absolutePath
  # The store prefix junctions the WHOLE Scoop app version directory at
  # `<prefix>/bin` (the junction target is the version ROOT, not an
  # assumed `bin/` subdir). The manifest-declared `bin` paths are then
  # resolved RELATIVE to this junction, so `<prefix>/bin/<bin-path>`
  # reaches the real executable wherever the app actually places it.
  let junctionTarget = prefix / "bin"

  if dirExists(extendedPath(prefix)):
    deleteJunctionDir(junctionTarget)
  else:
    createDir(extendedPath(prefix))
  createScoopJunction(junctionTarget, versionDir)

  # M74: resolve the executable(s) from the installed app's Scoop
  # manifest `bin` field rather than assuming a fixed on-disk layout.
  # Scoop copies the bucket manifest into `<versionDir>/manifest.json`
  # on install; we read that version-dir copy.
  let installedManifest = readInstalledManifestBin(versionDir)
  let manifestBinPaths = installedManifest.binPaths
  # `manifestHasBin` means the installed manifest authoritatively
  # declares one or more executables via its `bin` field. When true,
  # the manifest `bin` paths are the authoritative executable layout.
  let manifestHasBin = manifestBinPaths.len > 0
  # The package itself also declares an executable path — the
  # `executables:` `exportedExecutable(path = ...)` value carried in
  # `plan.declaredExecutablePath` (and, for a `home apply`, the
  # `#<exe>` of a Scoop binding). The normalized form:
  let packageDeclaredPath = normalizeScoopBinPath(plan.declaredExecutablePath)

  # Resolution policy:
  #   * manifest `bin` present  -> AUTHORITATIVE; pick the primary
  #     entry and presence-check EVERY declared entry strictly.
  #   * manifest `bin` absent   -> fall back to the package-declared
  #     path IF it resolves to a real file on disk under the junction
  #     (a library/`env_add_path` app such as `gnupg` ships its
  #     executables but declares no manifest `bin`; the package author
  #     still names the exported executable). If the package-declared
  #     path also does not resolve to a real file, the app genuinely
  #     exposes no executable — no executable, no launcher, NOT an
  #     error (M74 deliverable point 5).
  let relativeExecutablePath =
    if manifestHasBin:
      selectPrimaryScoopExecutable(manifestBinPaths,
        plan.declaredExecutablePath, plan.app)
    elif packageDeclaredPath.len > 0 and
        fileExists(extendedPath(junctionTarget / packageDeclaredPath)):
      packageDeclaredPath
    else:
      ""

  # M74: the post-install executable-presence check stays STRICT — it
  # is just now correct. When the manifest is authoritative, check
  # EVERY manifest-declared `bin` path at its real resolved location
  # under the junction. A genuinely absent declared executable still
  # raises the structured EScoopInstallFailed naming the expected path.
  if manifestHasBin:
    for binPath in manifestBinPaths:
      let resolved = junctionTarget / binPath
      if not fileExists(extendedPath(resolved)):
        raise newException(EScoopInstallFailed,
          "EScoopInstallFailed: executable not present after install: " &
          resolved & " (declared by " & installedManifest.manifestPath &
          " bin field)")
  # else: the manifest declares no `bin`. `relativeExecutablePath` was
  # only set above when the package-declared path already resolves to
  # a real file, so there is nothing further to presence-check; an
  # unresolvable package-declared path is a no-executable library, not
  # an error.

  let resolvedExecutable =
    if relativeExecutablePath.len > 0:
      junctionTarget / relativeExecutablePath
    else:
      ""

  var executionProfile = ""
  if plan.requiresExecutionProfileChecksum and relativeExecutablePath.len > 0:
    executionProfile = executionProfileChecksum(versionDir,
      relativeExecutablePath)

  let practicalHardening = determinePracticalHardening(plan,
    plan.requiresExecutionProfileChecksum)

  writeScoopReceipt(prefix, plan, resolvedVersion, manifestChecksum,
    executionProfile, scoopRoot, versionDir, resolvedExecutable,
    practicalHardening, relativeExecutablePath, manifestBinPaths)
  # Seal the unified M56 typed binary receipt and insert the SQLite
  # index row. The adapter-specific JSON receipt above remains for
  # tools that inspect Scoop provenance directly. M74: the exported
  # executable paths recorded in the index are the manifest-declared
  # `bin` paths (every declared executable) when the manifest is
  # authoritative; otherwise the package-declared path.
  let indexDeclaredExe =
    if relativeExecutablePath.len > 0: relativeExecutablePath
    else: plan.declaredExecutablePath
  let indexExportedExes =
    if manifestBinPaths.len > 0: manifestBinPaths
    elif relativeExecutablePath.len > 0: @[relativeExecutablePath]
    else: @[]
  discard registerInUnifiedStore(storeRoot, scoopPackageName,
    resolvedVersion, "scoop", plan.lockIdentity,
    indexDeclaredExe, "scoop://" & plan.bucket & "/" &
    plan.app & "@" & resolvedVersion, manifestChecksum, "junction",
    [plan.bucket, plan.app], prefix, indexExportedExes)

  let portability =
    if practicalHardening == phPinnedAndProfileVerified:
      cpPortable
    else:
      cpLocalOnly

  result = PathOnlyToolProfile(
    installMethod: "scoop",
    packageSelector: useDef.packageSelector,
    packageId: plan.packageId,
    # M74: the declared executable path is the manifest-resolved primary
    # `bin` path (relative to the version dir) when the installed
    # manifest is authoritative; the package-declared path otherwise;
    # "" for a manifest with no `bin` field.
    declaredExecutablePath:
      (if relativeExecutablePath.len > 0: relativeExecutablePath
       else: ""),
    realizedStorePaths: @[prefix],
    selectedStorePath: prefix,
    lockIdentity: plan.lockIdentity,
    realizationBoundary: prefix,
    executableName: useDef.executableName,
    pathSearchList:
      # The junction is named ``bin`` and maps to the whole scoop
      # app version dir. Some apps place their primary executable
      # at the junction root (e.g. rg.exe directly under bin/),
      # while others use a nested layout (e.g. rustup-msvc keeps
      # cargo.exe at ``.cargo/bin/cargo.exe`` via a persist
      # junction). Surface both: the junction root AND, when the
      # resolved executable lives in a deeper subdir, that subdir
      # too — so sibling binaries (cargo→rustc lookup, npm→node
      # lookup) can resolve via PATH at build time.
      block:
        var dirs = @[junctionTarget.parentDir / "bin"]
        if resolvedExecutable.len > 0:
          let exeDir = resolvedExecutable.parentDir
          if exeDir.len > 0 and exeDir notin dirs:
            dirs.add(exeDir)
        dirs,
    resolvedExecutablePath: resolvedExecutable,
    adapterStrength: asWeak,
    cachePortability: portability,
    practicalHardening: practicalHardening,
    scoopBucket: plan.bucket,
    scoopApp: plan.app,
    scoopPinnedVersion: plan.version,
    scoopPreferredVersion: plan.preferredVersion,
    scoopResolvedVersion: resolvedVersion,
    scoopManifestChecksum: manifestChecksum,
    scoopDeclaredManifestChecksum: plan.manifestChecksum,
    scoopExecutionProfileChecksum: executionProfile,
    scoopRequiresExecutionProfile: plan.requiresExecutionProfileChecksum,
    scoopRoot: scoopRoot,
    scoopJunctionTarget: versionDir)
  result.pathSearchList = @[junctionTarget]

  # M75: GUI-application probe suppression.
  #
  # A realized Scoop app is treated as a GUI / non-exec-probeable app
  # when EITHER its installed manifest declares a `shortcuts` field OR
  # its primary executable's PE subsystem is the GUI subsystem. For such
  # an app the post-realize verification checks executable PRESENCE ON
  # DISK only and does NOT execute the binary — exec-probing a GUI app
  # (`chrome.exe --version`, etc.) launches the full application, which
  # never exits and hangs `repro home apply` indefinitely.
  let isGuiApp =
    scoopAppIsGuiApplication(installedManifest.hasShortcuts,
                             resolvedExecutable)
  # M74: a manifest with no `bin` field exposes no executable, so there
  # is nothing to probe — `configuredProbes` is consulted only when an
  # executable was resolved.
  if resolvedExecutable.len > 0:
    if isGuiApp:
      # GUI app: presence-on-disk verification ONLY — never execute the
      # binary. The strict presence walk above already failed closed on
      # a genuinely absent manifest-declared executable; for a no-`bin`
      # app whose package-declared path was used, re-confirm presence
      # here so a GUI app still receives a real presence check.
      if not fileExists(extendedPath(resolvedExecutable)):
        raise newException(EScoopInstallFailed,
          "EScoopInstallFailed: GUI app executable not present after " &
          "install: " & resolvedExecutable & " (scoop " & plan.bucket &
          "/" & plan.app & ")")
    else:
      # Console app: keep exec-probing — but every probe is now bounded
      # by the M75 wall-clock timeout + process-tree kill, so even a
      # misclassified or misbehaving console binary cannot hang the
      # apply.
      for probe in configuredProbes(useDef.packageSelector,
          useDef.executableName):
        let probeResult = runProbe(resolvedExecutable, probe)
        if probeResult.timedOut:
          # A console tool that timed out is a STRUCTURED diagnostic —
          # the apply did not hang. The adapter's verification contract
          # still treats a non-passing probe as an install failure, but
          # via a clean error rather than an infinite block.
          raise newException(EScoopInstallFailed,
            "EScoopInstallFailed: probe " & probe.name & " for " &
            useDef.executableName & " (scoop " & plan.bucket & "/" &
            plan.app & ") timed out after " & $probeTimeoutSeconds &
            "s and its process tree was killed\n" & probeResult.output)
        if probeResult.exitCode != 0:
          raise newException(EScoopInstallFailed,
            "EScoopInstallFailed: probe " & probe.name & " for " &
            useDef.executableName & " (scoop " & plan.bucket & "/" &
            plan.app & ") exited " & $probeResult.exitCode & "\n" &
            probeResult.output)
        result.probes.add(probeResult)

  refreshProfileIdentity(result)


# ---------------------------------------------------------------------------
# Scoop realization as a build-graph edge.
#
# Dependency-Provisioning-In-Build-Graph.md sections 2-4, applied to Scoop the
# way the tarball section above applies them to archives. Realizing a
# Scoop-provisioned package is a `bakForeignProvision` edge whose provisioner
# (`argv[0]`) is `"scoop"`:
#
#   * IDENTITY: package selector, declared executable and host, not the pin
#     (`provisionEdgeIdentity`), so a re-pin is the same edge and the same
#     receipt path with new content;
#   * STATIC INPUTS: the selected scoopApp pin, the Scoop root and the Scoop
#     executable, in the edge's text and weak fingerprint; the bucket
#     manifest is a declared input, keyed by content (`ffpChecksum`), so an
#     in-place manifest edit or a bucket update re-runs the realization and
#     its checksum checks;
#   * OUTPUTS: a receipt naming the realization with store-relative paths
#     (what consumers declare as an input), and the realized profile, which
#     names host paths (the Scoop root, the version directory) and is read
#     back on a cache hit;
#   * a receipt whose realization has since gone (an uninstalled app, a
#     removed prefix) is re-executed rather than trusted.
#
# `scoop install` reaches the network through Scoop itself. The edge is
# `netFetch`, and its destinations are what the bucket manifest says Scoop
# will download (`url`, top-level and per architecture) plus the logical
# `scoop://<bucket>/<app>` source the pin names.
# ---------------------------------------------------------------------------

const
  ScoopProvisionerName* = "scoop"
  ScoopProvisionEdgeSchema = "reprobuild.scoop-provision.v1"

proc scoopProvisioningJson(provisioning: InterfaceScoopProvisioning): JsonNode =
  %*{
    "packageName": provisioning.packageName,
    "contributor": provisioning.contributor,
    "bucket": provisioning.bucket,
    "app": provisioning.app,
    "version": provisioning.version,
    "preferredVersion": provisioning.preferredVersion,
    "manifestChecksum": provisioning.manifestChecksum,
    "manifestUrl": provisioning.manifestUrl,
    "executablePath": provisioning.executablePath,
    "requiresExecutionProfileChecksum":
      provisioning.requiresExecutionProfileChecksum,
    "packageId": provisioning.packageId,
    "lockIdentity": provisioning.lockIdentity,
    "locationFile": provisioning.location.file,
    "locationLine": provisioning.location.line}

proc scoopProvisioningFromJson(node: JsonNode): InterfaceScoopProvisioning =
  InterfaceScoopProvisioning(
    packageName: node{"packageName"}.getStr(),
    contributor: node{"contributor"}.getStr(),
    bucket: node{"bucket"}.getStr(),
    app: node{"app"}.getStr(),
    version: node{"version"}.getStr(),
    preferredVersion: node{"preferredVersion"}.getStr(),
    manifestChecksum: node{"manifestChecksum"}.getStr(),
    manifestUrl: node{"manifestUrl"}.getStr(),
    executablePath: node{"executablePath"}.getStr(),
    requiresExecutionProfileChecksum:
      node{"requiresExecutionProfileChecksum"}.getBool(),
    packageId: node{"packageId"}.getStr(),
    lockIdentity: node{"lockIdentity"}.getStr(),
    location: SourceLocation(file: node{"locationFile"}.getStr(),
      line: node{"locationLine"}.getInt()))

proc scoopUseJson(useDef: InterfaceToolUse): JsonNode =
  ## The part of the tool use the Scoop realization reads.
  var provisioning = newJArray()
  for entry in useDef.scoopProvisioning:
    provisioning.add(scoopProvisioningJson(entry))
  %*{
    "rawConstraint": useDef.rawConstraint,
    "packageSelector": useDef.packageSelector,
    "executableName": useDef.executableName,
    "scoopProvisioning": provisioning}

proc scoopUseFromJson(node: JsonNode): InterfaceToolUse =
  result = InterfaceToolUse(
    rawConstraint: node{"rawConstraint"}.getStr(),
    packageSelector: node{"packageSelector"}.getStr(),
    executableName: node{"executableName"}.getStr())
  for entry in node{"scoopProvisioning"}:
    result.scoopProvisioning.add(scoopProvisioningFromJson(entry))

proc scoopManifestDownloadUrls(manifestPath: string): seq[string] =
  ## The download URLs a Scoop manifest declares: `url` (a string or an
  ## array) at the top level and under each `architecture` entry. A
  ## manifest that cannot be read contributes none; the realization reports
  ## that itself.
  proc addUrls(node: JsonNode; urls: var seq[string]) =
    if node == nil:
      return
    case node.kind
    of JString:
      let url = node.getStr().split('#')[0]
      if url.len > 0 and url notin urls:
        urls.add(url)
    of JArray:
      for item in node:
        addUrls(item, urls)
    else:
      discard
  try:
    let manifest = parseJson(readFile(extendedPath(manifestPath)))
    if manifest.kind != JObject:
      return
    addUrls(manifest{"url"}, result)
    let architectures = manifest{"architecture"}
    if architectures != nil and architectures.kind == JObject:
      for _, entry in architectures:
        if entry.kind == JObject:
          addUrls(entry{"url"}, result)
  except CatchableError:
    discard

proc scoopProvisioningStateRoot(storeRoot: string): string =
  ## Receipts and the action cache live under the tool store, like the
  ## tarball edge's. A caller that passed no store keeps its prefixes where
  ## `realizeScoopTool` always put them; only the edge's state needs a root.
  if storeRoot.len > 0: absolutePath(storeRoot)
  else: getCurrentDir() / ".repro" / "tool-store"

proc scoopProvisioningEdges*(useDef: InterfaceToolUse; storeRoot: string;
                             scoopOverride = ""): ProvisioningEdges =
  ## The provisioning subgraph that realizes `useDef` from its scoopApp pin:
  ## one `"scoop"` edge (Scoop needs no extractor edge; it extracts with its
  ## own tools). Raises the plan's own errors (no scoopApp metadata, an
  ## ambiguous contributor) and `EScoopMissing` before any edge exists.
  let plan = scoopAcquisitionPlan(useDef)
  let scoopExe = resolveScoopExecutable(scoopOverride)
  if scoopExe.len == 0:
    raise newException(EScoopMissing,
      "EScoopMissing: scoop is not installed or not on PATH. " &
      "Install Scoop from https://scoop.sh/ before running --tool-provisioning=scoop.")
  let scoopRoot = resolveScoopRoot(scoopExe)
  let stateStore = scoopProvisioningStateRoot(storeRoot)
  let identity = provisionEdgeIdentity(ScoopProvisionerName,
    useDef.packageSelector, plan.declaredExecutablePath)
  let id = "scoop-provision." & safeIdSegment(useDef.packageSelector) & "." &
    identity[0 .. 11]
  let receipt = provisioningStateRoot(stateStore) / "receipts" /
    (id & ".receipt")
  let profileOut = provisioningStateRoot(stateStore) / "receipts" /
    (id & ".profile")
  let planNode = %*{
    "packageId": plan.packageId,
    "bucket": plan.bucket,
    "app": plan.app,
    "version": plan.version,
    "preferredVersion": plan.preferredVersion,
    "manifestChecksum": plan.manifestChecksum,
    "manifestUrl": plan.manifestUrl,
    "declaredExecutablePath": plan.declaredExecutablePath,
    "requiresExecutionProfileChecksum":
      plan.requiresExecutionProfileChecksum,
    "lockIdentity": plan.lockIdentity}
  let text = $(%*{
    "schema": ScoopProvisionEdgeSchema,
    "storeRoot": storeRoot,
    "stateStore": stateStore,
    "scoopOverride": scoopOverride,
    "scoopExecutable": scoopExe,
    "scoopRoot": scoopRoot,
    "plan": planNode,
    "use": scoopUseJson(useDef)})
  var inputs: seq[string]
  var destinations = @["scoop://" & plan.bucket & "/" & plan.app]
  if scoopRoot.len > 0:
    let manifest = scoopRoot / "buckets" / plan.bucket / "bucket" /
      (plan.app & ".json")
    # A missing manifest is the realization's own error to report
    # (`EScoopBucketMissing`), so it is declared only when present.
    if fileExists(extendedPath(manifest)):
      inputs.add(manifest)
      for url in scoopManifestDownloadUrls(manifest):
        if url notin destinations:
          destinations.add(url)
  var action = builtinAction(bakForeignProvision, id,
    governingLockIdentity = lockIdentityOutsideSolvedGraph(),
    cwd = stateStore,
    inputs = inputs,
    outputs = [receipt, profileOut],
    commandStatsId = "repro scoop provision edge",
    cacheable = true,
    weakFingerprint = weakFingerprintFromText(text),
    actionCachePolicy = ffpChecksum,
    text = text,
    networkMode = netFetch,
    netDestinations = destinations)
  action.argv = @[ScoopProvisionerName, useDef.packageSelector]
  result.actions.add(action)
  result.rootId = id
  result.rootReceipt = receipt

proc scoopProfilePath(receipt: string): string =
  receipt.changeFileExt("profile")

proc readScoopProvisionProfile(receipt: string): PathOnlyToolProfile =
  let bytes = readFile(extendedPath(scoopProfilePath(receipt)))
  var raw = newSeq[byte](bytes.len)
  for i, ch in bytes:
    raw[i] = byte(ord(ch))
  var pos = 0
  result = readProfile(raw, pos, ArtifactVersion)
  if pos != raw.len:
    raise newException(ValueError,
      "scoop provision edge left a malformed profile at " &
      scoopProfilePath(receipt))

proc executeScoopProvisionEdge*(action: BuildAction): ActionResult {.gcsafe.} =
  ## The `"scoop"` provisioner's executor: realize the pinned Scoop app into
  ## the tool store and write the receipt and the realized profile.
  result = ActionResult(id: action.id, launched: true,
    runQuotaBackend: "provision-scoop",
    dependencyPolicyKind: action.dependencyPolicy.kind)
  {.cast(gcsafe).}:
    try:
      let spec = parseJson(action.builtinText)
      if spec{"schema"}.getStr() != ScoopProvisionEdgeSchema:
        raise newException(ValueError,
          "scoop provision edge carries an unknown schema: " & action.id)
      let useDef = scoopUseFromJson(spec{"use"})
      let profile = realizeScoopTool(useDef, spec{"storeRoot"}.getStr(),
        spec{"scoopOverride"}.getStr())
      let receipt = action.outputs[0]
      let stateStore = spec{"stateStore"}.getStr()
      createDir(extendedPath(parentDir(receipt)))
      var encoded: seq[byte]
      encoded.writeProfile(profile)
      var encodedText = newString(encoded.len)
      for i, b in encoded:
        encodedText[i] = char(b)
      publishBuiltinFileOutput(action.outputs[1], encodedText)
      # What a consumer declares: the realization, without the host's Scoop
      # root or version directory, so it reads the same on every host that
      # realizes the same pin.
      publishBuiltinFileOutput(receipt, $(%*{
        "schema": ScoopProvisionEdgeSchema,
        "packageSelector": profile.packageSelector,
        "bucket": profile.scoopBucket,
        "app": profile.scoopApp,
        "resolvedVersion": profile.scoopResolvedVersion,
        "manifestChecksum": profile.scoopManifestChecksum,
        "executionProfileChecksum": profile.scoopExecutionProfileChecksum,
        "practicalHardening":
          practicalHardeningName(profile.practicalHardening),
        "lockIdentity": profile.lockIdentity,
        "prefix": storeRelativePath(profile.selectedStorePath, stateStore),
        "executable":
          storeRelativePath(profile.resolvedExecutablePath, stateStore)}) &
        "\n")
      result.status = asSucceeded
      result.exitCode = 0
      result.evidence = PathSetEvidence(declaredInputs: action.inputs,
        declaredOutputs: action.outputs)
    except CatchableError as err:
      lastProvisionError = err
      result.status = asFailed
      result.exitCode = 1
      result.stderr = err.msg

proc registerScoopProvisioner*() =
  ## Install the `"scoop"` executor on this thread. `resolveScoopTool` calls
  ## it before every provisioning run.
  registerForeignProvisionExecutor(ScoopProvisionerName,
    executeScoopProvisionEdge)

registerScoopProvisioner()

proc scoopRealizationPresent(profile: PathOnlyToolProfile): bool =
  ## Whether what a (possibly cached) receipt describes is still on disk:
  ## the prefix's junction, the Scoop version directory it targets, and the
  ## executable, when the app exposes one.
  if profile.selectedStorePath.len == 0 or
      not dirExists(extendedPath(profile.selectedStorePath / "bin")):
    return false
  if profile.scoopJunctionTarget.len > 0 and
      not dirExists(extendedPath(profile.scoopJunctionTarget)):
    return false
  profile.resolvedExecutablePath.len == 0 or
    fileExists(extendedPath(profile.resolvedExecutablePath))

proc resolveScoopTool*(useDef: InterfaceToolUse; storeRoot: string;
                       scoopOverride = ""): PathOnlyToolProfile =
  ## Realize a Scoop-provisioned package THROUGH ITS PROVISIONING EDGE and
  ## return its profile. See the section comment above for the edge's shape.
  let edges = scoopProvisioningEdges(useDef, storeRoot, scoopOverride)
  let stateStore = scoopProvisioningStateRoot(storeRoot)
  registerScoopProvisioner()
  for attempt in 0 .. 1:
    # The action cache can keep a receipt whose realization was since
    # removed (`scoop uninstall`, a collected prefix); the second attempt
    # forces the edge to execute, which realizes it again.
    let run = runProvisioningEdges(edges, stateStore,
      forceRebuild = attempt > 0)
    raiseProvisioningFailure(run)
    result = readScoopProvisionProfile(edges.rootReceipt)
    if scoopRealizationPresent(result):
      break
    if attempt > 0:
      raise newException(EScoopInstallFailed,
        "EScoopInstallFailed: the scoop provisioning edge " & edges.rootId &
        " realized " & result.selectedStorePath &
        ", which is not present after realization")
  # Not part of the profile fingerprint (see the field).
  result.provisioningReceipt = edges.rootReceipt

proc verifyScoopExecutionProfile*(prefix: string) =
  ## Reads the receipt at `prefix` and recomputes the execution profile
  ## checksum against the live junction target. Raises
  ## `EScoopProfileChecksumMismatch` if the recorded checksum differs.
  let receiptPath = scoopReceiptPath(prefix)
  if not fileExists(extendedPath(receiptPath)):
    raise newException(EScoopProfileChecksumMismatch,
      "EScoopProfileChecksumMismatch: receipt not present at " & receiptPath)
  let receipt = parseFile(receiptPath)
  let requires = receipt{"requiresExecutionProfileChecksum"}.getBool(false)
  if not requires:
    return
  let recorded = receipt{"executionProfileChecksum"}.getStr("")
  let junctionTarget = receipt{"junctionTarget"}.getStr("")
  let declared = receipt{"declaredExecutablePath"}.getStr("")
  if declared.len == 0:
    # M74: a manifest with no `bin` field — a library / env_add_path-only
    # app. There is no executable to profile-verify, and no launcher
    # exists for it, so this is not an error.
    return
  if recorded.len == 0:
    raise newException(EScoopProfileChecksumMismatch,
      "EScoopProfileChecksumMismatch: receipt at " & receiptPath &
      " lacks executionProfileChecksum")
  let live = executionProfileChecksum(junctionTarget, declared)
  if live != recorded:
    raise newException(EScoopProfileChecksumMismatch,
      "EScoopProfileChecksumMismatch: prefix " & prefix &
      " recorded " & recorded & " but live profile is " & live)

proc launchScoopExecutable*(prefix: string; args: openArray[string]):
    tuple[exitCode: int; output: string] =
  ## Verifies the execution-profile checksum recorded in the prefix's
  ## receipt, then runs the resolved executable with the supplied args.
  verifyScoopExecutionProfile(prefix)
  let receipt = parseFile(scoopReceiptPath(prefix))
  let resolved = receipt{"resolvedExecutablePath"}.getStr("")
  if resolved.len == 0 or not fileExists(extendedPath(resolved)):
    raise newException(EScoopInstallFailed,
      "EScoopInstallFailed: resolved executable missing for " & prefix)
  let cmd = (@[resolved] & @args).mapIt(quoteShell(it)).join(" ")
  let res = execCmdEx(cmd)
  (exitCode: res.exitCode, output: res.output)

proc metadataFor(identity: ToolActionIdentity): DynamicValue =
  var pathValues: seq[DynamicValue] = @[]
  for path in identity.pathSearchList:
    pathValues.add(cborText(path))
  var probeValues: seq[DynamicValue] = @[]
  for probe in identity.probes:
    probeValues.add(cborMap([
      entry("kind", cborText($probe.spec.kind)),
      entry("name", cborText(probe.spec.name)),
      entry("exitCode", cborUInt(uint64(max(probe.exitCode, 0)))),
      entry("output", cborText(probe.output)),
      entry("timedOut", cborBool(probe.timedOut))
    ]))
  cborMap([
    entry("kind", cborText("pathOnlyToolAction")),
    entry("schema", cborUInt(1)),
    entry("installMethod", cborText(identity.installMethod)),
    entry("packageSelector", cborText(identity.packageSelector)),
    entry("packageId", cborText(identity.packageId)),
    entry("nixSelector", cborText(identity.nixSelector)),
    entry("tarballUrl", cborText(identity.tarballUrl)),
    entry("tarballSelectedUrl", cborText(identity.tarballSelectedUrl)),
    entry("tarballSha256", cborText(identity.tarballSha256)),
    entry("archiveType", cborText(identity.archiveType)),
    entry("stripComponents", cborUInt(uint64(max(identity.stripComponents, 0)))),
    entry("declaredExecutablePath", cborText(identity.declaredExecutablePath)),
    entry("nixExpressionFile", cborText(identity.nixExpressionFile)),
    entry("selectedStorePath", cborText(identity.selectedStorePath)),
    entry("lockIdentity", cborText(identity.lockIdentity)),
    entry("realizationBoundary", cborText(identity.realizationBoundary)),
    entry("executableName", cborText(identity.executableName)),
    entry("pathSearchList", cborArray(pathValues)),
    entry("resolvedExecutablePath", cborText(identity.resolvedExecutablePath)),
    entry("resolvedExecutableDigest",
      cborText(identity.resolvedExecutableDigest)),
    entry("probes", cborArray(probeValues)),
    entry("adapterStrength", cborText(strengthName(identity.adapterStrength))),
    entry("cachePortability", cborText(portabilityName(
        identity.cachePortability))),
    entry("practicalHardening", cborText(practicalHardeningName(
        identity.practicalHardening))),
    entry("scoopBucket", cborText(identity.scoopBucket)),
    entry("scoopApp", cborText(identity.scoopApp)),
    entry("scoopPinnedVersion", cborText(identity.scoopPinnedVersion)),
    entry("scoopPreferredVersion", cborText(identity.scoopPreferredVersion)),
    entry("scoopResolvedVersion", cborText(identity.scoopResolvedVersion)),
    entry("scoopManifestChecksum", cborText(identity.scoopManifestChecksum)),
    entry("scoopExecutionProfileChecksum",
      cborText(identity.scoopExecutionProfileChecksum)),
    entry("scoopRoot", cborText(identity.scoopRoot)),
    entry("scoopJunctionTarget", cborText(identity.scoopJunctionTarget)),
    entry("actionFingerprint", cborText(digestHex(identity.actionFingerprint)))
  ])

proc stableIdFromDigest(digest: ContentDigest): StableId =
  var raw: array[16, byte]
  for i in 0 ..< raw.len:
    raw[i] = digest.bytes[i]
  stableId(raw)

proc actionSpecFor*(identity: ToolActionIdentity): ActionSpec =
  var args: seq[string] = @[]
  ActionSpec(
    actionId: stableIdFromDigest(identity.actionFingerprint),
    process: directProcess(corepaths.normalizedPath(
        identity.resolvedExecutablePath),
      args, corepaths.normalizedPath(getCurrentDir())),
    dependencyPolicy: automaticMonitorGatheringPolicy(),
    metadata: metadataFor(identity))

# ---------------------------------------------------------------------------
# M9.Q — From-source provisioning.
#
# ``tpmFromSource`` maps a ``uses: "<name>"`` recipe declaration to a
# sibling from-source recipe at ``recipes/packages/source/<name>/``.
# That recipe's ``executable <name>:`` block (claimed by the
# ``from-source-custom`` / ``from-source-meson`` / ... conventions)
# materialises a binary at
# ``recipes/packages/source/<name>/.repro/output/<name>/<name>``
# (or ``<name>.exe`` on Windows) per ``from_source_custom.nim``'s
# stage-copy contract. The resolver consults that path; if the binary
# exists and is executable, the bin dir threads into ``pathSearchList``
# and the tool is "from-source provisioned".
#
# **v1 scope.** No auto-recurse. When the sibling recipe is missing OR
# the artefact is not present, the resolver raises ``OSError`` with a
# structured diagnostic naming the recipe path and the exact build
# command the operator would invoke. The M9.Q.1 follow-up adds the
# recursive sub-build (subprocess-invoking ``repro build
# recipes/packages/source/<name> --tool-provisioning=tarball
# --no-runquota`` for each missing tool); the v1 hard-fail keeps the
# principled mode while leaving the recursion design decoupled.
#
# **Workspace anchor.** ``REPRO_FROM_SOURCE_ROOT`` (env var) overrides
# the default ``getCurrentDir() / "recipes" / "packages" / "source"``
# anchor — used by the unit test to point at a synthetic recipe tree
# without touching the production checkout.
# ---------------------------------------------------------------------------

const FromSourceRootEnvVar* = "REPRO_FROM_SOURCE_ROOT"

var fromSourceCycleBrokenTools*: HashSet[string] = initHashSet[string]()
  ## DSL-port M9.R.10a — per-process set of tool ``executableName``s
  ## flagged by the auto-recurse dispatcher as part of a closing edge of
  ## a from-source build cycle. When ``toolProfileFor(tpmFromSource, ...)``
  ## resolves a tool whose name is in this set, the sibling-recipe probe
  ## is bypassed entirely and the resolver falls through directly to
  ## ``tryResolveStdlibProvisioning`` — same logic as the
  ## ``rrSiblingMissing`` branch. This breaks the cycle without disabling
  ## from-source semantics for the rest of the build graph: the *one*
  ## tool whose recursive build would close the cycle (e.g. ``gcc`` when
  ## the chain is ``expat → autoconf → make → gcc → binutils → gcc``)
  ## comes from stdlib provisioning (nix on Linux/macOS, scoop on
  ## Windows, tarball anywhere); the rest of the chain still builds from
  ## source. Exported for test introspection.

var fromSourceDryRunPlannedRecipes*: HashSet[string] = initHashSet[string]()
  ## DSL-port M9.R.9 dry-run bridge. During a top-level
  ## ``--tool-provisioning=from-source --dry-run`` build, the auto-recurse
  ## dispatcher dry-runs sibling recipes instead of materializing their
  ## install trees. The resolver still needs a profile so the parent can
  ## finish graph planning, so successfully dry-run-recursed recipe dirs are
  ## recorded here and ``toolProfileFor(tpmFromSource, ...)`` synthesizes a
  ## local-only profile for their expected artifact path. ``repro_cli_support``
  ## clears this set at top-level dry-run entry/exit so a later real build
  ## never treats a missing artifact as resolved.

const BootstrapCycleBreakTools* = @[
  ## M9.R.14c.2 / .8 — pre-seeded cycle-break taxonomy for the
  ## bootstrap tool chain. The dispatcher's reactive cycle break
  ## (M9.R.10a) only fires on the closing edge of a recursion cycle,
  ## so the ``gcc → binutils → gcc`` cycle adds ``gcc`` to the set but
  ## leaves ``binutils`` (and its sub-binaries) untouched. That left
  ## the binutils-from-source compile in the autotools smoke loop —
  ## ~15 minutes per iteration even when binutils is just an
  ## implementation detail of the bootstrap layer.
  ##
  ## The proactive seed treats the GNU bootstrap layer as a stdlib-
  ## provisioned floor: ``gcc``, ``make``, ``binutils`` (plus its 11
  ## sub-binaries), AND the autotools regen layer
  ## (``autoconf`` + ``automake`` + ``libtool`` + ``m4`` + ``perl``)
  ## come from nix on Linux/macOS, scoop on Windows, tarball anywhere.
  ## Application recipes (expat / libffi / wayland / glib2 / etc.)
  ## still build from source.
  ##
  ## Why the autotools regen layer is part of the floor (M9.R.14c.8):
  ## autoconf / automake / libtool are perl scripts whose execution
  ## requires sibling ``share/<tool>/`` and ``lib/<tool>/`` trees with
  ## perl modules. The autotools_package stage-copy convention
  ## (M9.R.14c.5) stages only the executable binary, dropping the
  ## sibling tree context, so a from-source-built autoconf can't find
  ## ``Autom4te/ChannelDefs.pm``. The stdlib nix provisioning ships
  ## the full install tree intact. The from-source build of these
  ## tools is correctly producing artifacts; the issue is the staging
  ## contract. M9.L's per-artifact install-glue will unblock genuine
  ## from-source autotools eventually.
  ##
  ## Binutils sub-binaries enumerated to match
  ## ``libs/repro_dsl_stdlib/src/repro_dsl_stdlib/packages/binutils.nim``
  ## (the stdlib package layout shipping 8 separate package blocks per
  ## the macro layer's "one executable per package" restriction). The
  ## remaining 3 binaries (``readelf`` / ``size`` / ``strings``) are
  ## listed here so the recipe corpus can cycle-break them when
  ## consumed even though the stdlib doesn't ship typed wrappers yet.
  "gcc", "g++", "cc", "c++",
  "make", "gmake",
  "binutils",
  "ld", "ar", "ranlib", "strip", "nm", "objdump", "objcopy", "as",
  "readelf", "size", "strings",
  # M9.R.14c.8 — autotools regen layer.
  "autoconf", "autoheader", "autom4te", "autoreconf", "autoscan",
  "autoupdate", "ifnames",
  "automake", "aclocal",
  "libtool", "libtoolize",
  "m4",
  "perl",
  # Python, Meson, Ninja, and CMake have source recipes that terminate on
  # the seeded toolchain and publish complete install mirrors. Do not skip
  # their construction merely because a bootstrap alternative exists.
  # Actual dependency cycles still use the reactive cycle breaker.
  "pkg-config", "pkgconf",
]
  ## Exported so tests + the dispatcher init code can audit + seed the
  ## list without re-declaring it.

proc seedBootstrapCycleBreakTools*() =
  ## M9.R.14c.2 — populate ``fromSourceCycleBrokenTools`` with the
  ## bootstrap tool chain. Idempotent: re-running is a no-op. The CLI
  ## calls this once during ``--tool-provisioning=from-source`` setup
  ## so the resolver short-circuits binutils + gcc + make to stdlib
  ## provisioning from the first probe pass on, instead of waiting for
  ## the dispatcher to discover the cycle reactively.
  for tool in BootstrapCycleBreakTools:
    fromSourceCycleBrokenTools.incl(tool)

proc fromSourceRecipeRoot*(workspaceRoot = ""): string =
  ## Resolve the from-source recipe anchor. Honours
  ## ``REPRO_FROM_SOURCE_ROOT`` first. The legacy in-tree catalog remains
  ## the first automatic candidate, followed by the federated sibling
  ## ``reprobuild-packages/packages/source`` checkout. ``workspaceRoot`` lets
  ## metadata-only callers such as ``repro lock refresh <path>`` resolve the
  ## catalog relative to the project being locked instead of the caller's cwd.
  let override = getEnv(FromSourceRootEnvVar)
  if override.len > 0:
    return override
  let root =
    if workspaceRoot.len > 0: absolutePath(workspaceRoot)
    else: getCurrentDir()
  let inTree = root / "recipes" / "packages" / "source"
  if dirExists(inTree):
    return inTree
  # A checkout of the catalog itself (reprobuild-packages: `packages/source`
  # at its root) is its own recipes root. Before the federated sibling, or a
  # build run from one worktree of the catalog walked ANOTHER checkout's
  # siblings (`../reprobuild-packages`), whose mirrors and revisions are
  # not this build's (reprobuild-pm issue 2026-10-30-sibling-source-recipes-
  # resolve-only-for-non-native-deps-in-two-modes).
  let ownCatalog = root / "packages" / "source"
  if dirExists(ownCatalog):
    return ownCatalog
  let federated = parentDir(root) / "reprobuild-packages" /
    "packages" / "source"
  if dirExists(federated):
    return federated
  # A from-source sub-build runs inside one catalog recipe
  # (`.../packages/source/<pkg>`). Its siblings are that catalog; without
  # this, the recipe's own library dependencies were not found and fell
  # through to stdlib provisioning (for zstd, the stdlib `zlib`, whose nix
  # arm then realized only the header-less `nixpkgs#zlib` output).
  var dir = root
  for _ in 0 .. 3:
    let parent = parentDir(dir)
    if parent.len == 0 or parent == dir: break
    if lastPathPart(parent) == "source" and
        lastPathPart(parentDir(parent)) == "packages" and
        fileExists(dir / "repro.nim"):
      return parent
    dir = parent
  inTree

proc fromSourceArtifactCandidate*(recipeRoot, packageName,
                                  executableName: string): string =
  ## Construct the on-disk path the ``from-source-custom`` convention's
  ## stage-copy action lands the artefact at:
  ## ``<recipeRoot>/<packageName>/.repro/output/<executableName>/<executableName>``
  ## (with ``.exe`` suffix appended on Windows when the file exists at
  ## the suffixed path). Callers test ``fileExists`` themselves.
  result = recipeRoot / packageName / ".repro" / "output" /
    targetKeyedOutputName(executableName) / executableName

# ---------------------------------------------------------------------------
# M9.R.14d.1 — library vs executable artefact discovery for from-source deps
# ---------------------------------------------------------------------------

proc m9r14dCanonicalizeName*(name: string): string =
  ## Canonical form used to match a `nativeBuildDeps`/`buildDeps`
  ## selector against the sibling recipe's artifact name. Lowercase the
  ## name and drop a leading ``lib`` prefix so ``libZ`` collapses onto
  ## ``z`` and ``zlib`` collapses onto ``zlib``. Callers compare BOTH the
  ## raw lower-cased name AND the stripped form to catch the common
  ## "package zlib provides library libz" inversion: the dep selector is
  ## ``zlib`` (lower=``zlib``, stripped=``zlib``) but the artifact name
  ## is ``libZ`` (lower=``libz``, stripped=``z``) — a match requires
  ## either pair to coincide.
  result = name.toLowerAscii
  if result.startsWith("lib"):
    result = result[3 .. ^1]

proc m9r14dDepMatchesArtifact*(depName, artifactName: string): bool =
  ## Match-rule M9.R.14d.1: a dep selector matches an artifact name when
  ## any of three relations hold (most-specific first):
  ##   1. Case-insensitive exact match (``zlib`` vs ``zlib``).
  ##   2. Lowercase match (``Make`` vs ``make``).
  ##   3. Canonicalized match: lowercase-and-strip-lib equivalence on
  ##      either side. Because the package-vs-soname inversion can go
  ##      either way (recipe declares ``libZ`` for package ``zlib``;
  ##      recipe declares ``zlib`` for package ``libz``), we check both
  ##      stripping directions and allow a match when either pair of
  ##      canonical forms coincide.
  if depName.cmpIgnoreCase(artifactName) == 0: return true
  let depLower = depName.toLowerAscii
  let artLower = artifactName.toLowerAscii
  if depLower == artLower: return true
  let depCanon = m9r14dCanonicalizeName(depName)
  let artCanon = m9r14dCanonicalizeName(artifactName)
  if depCanon == artCanon: return true
  # Asymmetric forms: dep "zlib" vs artifact "libZ" ⇒ depCanon=zlib,
  # artCanon=z; depLower=zlib, artLower=libz. Compare each raw lower
  # form against the OTHER side's canonical form.
  if depLower == artCanon: return true
  if artLower == depCanon: return true
  false

proc m9r14dPlatformLibrarySuffixes(): seq[string] =
  ## Probe-order list of shared-library file extensions on the current
  ## platform. The bare-name form (`""`) is included LAST so the
  ## stage-copy's pre-M9.R.14d layout (`.repro/output/<name>/<name>`
  ## with no extension) keeps working until every recipe re-stages.
  when defined(windows):
    result = @[".dll", ""]
  elif defined(macosx):
    result = @[".dylib", ".so", ""]
  else:
    result = @[".so", ""]

type
  M9R14dArtifactKind* = enum
    makUnknown
    makExecutable
    makLibrary
    makFiles

  M9R14dArtifactCandidate* = object
    ## DSL-port M9.R.14d.1 — one candidate the resolver considers when
    ## probing a sibling recipe for a tool dep. The resolver enumerates
    ## the recipe's `.repro/output/<artifactName>/` directories AND the
    ## recipe's project-interface.rbsz (when available) to populate the
    ## seq, then picks the best match per `m9r14dDepMatchesArtifact`.
    artifactName*: string
    kind*: M9R14dArtifactKind
    resolvedPath*: string
      ## Absolute path to the on-disk artefact file (empty when nothing
      ## has been staged yet — the dispatcher then triggers a sub-build).

proc m9r14dLoadInterfaceKinds*(recipeDir: string):
    Table[string, M9R14dArtifactKind] =
  ## Read the sibling recipe's project-interface.rbsz, when it exists,
  ## and return a table mapping artifact name to ``M9R14dArtifactKind``.
  ## Returns an empty table when the recipe has not been built yet or
  ## the artefact is unreadable for any reason — the caller then falls
  ## back to filesystem-only inference (``makUnknown`` per artefact).
  let interfacePath = recipeDir / ".repro" / "build" / "repro" /
    "project-interface.rbsz"
  if not fileExists(extendedPath(interfacePath)):
    return
  try:
    let artifact = readInterfaceArtifact(interfacePath)
    for exe in artifact.projectInterface.publicExecutables:
      let name = if exe.binaryName.len > 0: exe.binaryName else: exe.exportName
      if name.len > 0:
        result[name] = makExecutable
    for lib in artifact.projectInterface.publicLibraries:
      if lib.name.len > 0:
        result[lib.name] = makLibrary
  except CatchableError:
    discard

proc m9r14dProbeArtifactFile*(outputDir, artifactName: string;
                              kind: M9R14dArtifactKind): string =
  ## Probe the on-disk layout the from-source stage-copy emits for a
  ## single artifact. Returns the absolute path when one of the
  ## platform-shaped candidates exists, "" otherwise.
  ##
  ## Probe order:
  ##   * dakLibrary:    <artifactName>.so, <artifactName>.dll,
  ##                    <artifactName>.dylib, then bare <artifactName>
  ##                    (the pre-M9.R.14d stage-copy layout).
  ##   * dakExecutable: bare <artifactName>, then <artifactName>.exe
  ##                    (Windows or cross-compiled).
  ##   * dakFiles:      <outputDir> itself when the directory exists.
  ##   * makUnknown:    union of library and executable shapes — used
  ##                    when the interface artefact isn't available yet.
  let bareCandidate = outputDir / artifactName
  case kind
  of makLibrary:
    for suffix in m9r14dPlatformLibrarySuffixes():
      let candidate = bareCandidate & suffix
      if fileExists(extendedPath(candidate)):
        return absolutePath(candidate)
  of makExecutable:
    if fileExists(extendedPath(bareCandidate)):
      when not defined(windows):
        if {fpUserExec, fpGroupExec, fpOthersExec}.anyIt(
            it in getFilePermissions(extendedPath(bareCandidate))):
          return absolutePath(bareCandidate)
      else:
        return absolutePath(bareCandidate)
    let exeCandidate = bareCandidate & ".exe"
    if fileExists(extendedPath(exeCandidate)):
      return absolutePath(exeCandidate)
  of makFiles:
    if dirExists(extendedPath(outputDir)):
      return absolutePath(outputDir)
  of makUnknown:
    # Try library-shape first (the M9.R.14d motivating case), then
    # executable-shape. The bare-name probe collapsed into the library
    # suffix list so we don't double-check it for executables.
    for suffix in m9r14dPlatformLibrarySuffixes():
      let candidate = bareCandidate & suffix
      if fileExists(extendedPath(candidate)):
        when not defined(windows):
          if suffix.len > 0:
            return absolutePath(candidate)
          if {fpUserExec, fpGroupExec, fpOthersExec}.anyIt(
              it in getFilePermissions(extendedPath(candidate))):
            return absolutePath(candidate)
        else:
          return absolutePath(candidate)
    let exeCandidate = bareCandidate & ".exe"
    if fileExists(extendedPath(exeCandidate)):
      return absolutePath(exeCandidate)
  return ""

proc m9r14dEnumerateArtifacts*(recipeDir: string):
    seq[M9R14dArtifactCandidate] =
  ## Enumerate the artifacts a sibling recipe has produced. Walks the
  ## recipe's ``.repro/output/`` directory (each subdir name is an
  ## artifact name) and pairs it with the project-interface.rbsz kind
  ## when available. Returns the empty seq when nothing has been staged.
  let outputRoot = recipeDir / ".repro" / "output"
  if not dirExists(extendedPath(outputRoot)):
    return
  let kinds = m9r14dLoadInterfaceKinds(recipeDir)
  # Only the entries the build being resolved for wrote: a native build's
  # directories are bare, a target build's carry ``@<triple>``
  # (``targetKeyedOutputName``), and neither may answer for the other.
  let wantTriple = effectiveInstallMirrorTarget()
  for kindPc, name in walkDir(extendedPath(outputRoot)):
    if kindPc != pcDir and kindPc != pcLinkToDir:
      continue
    let entryName = lastPathPart(name)
    if entryName.len == 0: continue
    let (artifactName, entryTriple) = outputEntryTarget(entryName)
    if entryTriple != wantTriple or artifactName.len == 0: continue
    let outDir = outputRoot / entryName
    let artKind = kinds.getOrDefault(artifactName, makUnknown)
    let resolved = m9r14dProbeArtifactFile(outDir, artifactName, artKind)
    result.add(M9R14dArtifactCandidate(
      artifactName: artifactName,
      kind: artKind,
      resolvedPath: resolved))

proc m9r14dPickBestMatch*(candidates: seq[M9R14dArtifactCandidate];
                          depName: string): int =
  ## Pick the candidate index that best matches ``depName`` per the
  ## ``m9r14dDepMatchesArtifact`` rule. Returns -1 when nothing matches.
  ##
  ## Match priority (most-specific first):
  ##   1. Exact case-insensitive match on artifact name.
  ##   2. Lowercased match.
  ##   3. Canonicalized lib-stripped match (either direction).
  ##   4. Canonical-prefix fallback: artifact's canonical form starts
  ##      with the dep's canonical form (covers the wayland case where
  ##      dep "wayland" finds artifact "libwaylandClient" — canonical
  ##      forms `wayland` vs `waylandclient`).
  ##   5. Sole-artifact fallback: if exactly ONE candidate has a
  ##      resolved on-disk file, return it (the dep selector already
  ##      identified the recipe).
  ##
  ## Within each tier, prefer the candidate whose ``resolvedPath`` is
  ## non-empty — an artifact named in the interface but not yet staged
  ## still matches by name, but a staged sibling under a less-specific
  ## tier wins because the resolver needs an on-disk file.
  result = -1
  var bestTier = high(int)
  let depCanon = m9r14dCanonicalizeName(depName)
  for i, cand in candidates:
    var tier = high(int)
    if depName.cmpIgnoreCase(cand.artifactName) == 0:
      tier = 0
    elif depName.toLowerAscii == cand.artifactName.toLowerAscii:
      tier = 1
    elif m9r14dDepMatchesArtifact(depName, cand.artifactName):
      tier = 2
    else:
      let artCanon = m9r14dCanonicalizeName(cand.artifactName)
      if depCanon.len > 0 and artCanon.len > 0 and
          (artCanon.startsWith(depCanon) or depCanon.startsWith(artCanon)):
        tier = 3
    if tier < bestTier:
      bestTier = tier
      result = i
    elif tier == bestTier and result >= 0 and
        candidates[result].resolvedPath.len == 0 and
        cand.resolvedPath.len > 0:
      result = i
  if result < 0:
    var resolvedIdx = -1
    var resolvedCount = 0
    for i, cand in candidates:
      if cand.resolvedPath.len > 0:
        resolvedIdx = i
        inc resolvedCount
    # M9.R.15f.4 — multi-artifact recipe-as-tool fallback. The pre-
    # M9.R.15f rule was "if exactly ONE candidate has a resolved file,
    # return it". qt6-base is a six-library umbrella recipe (libQt6Core /
    # libQt6Gui / libQt6Widgets / libQt6Network / libQt6DBus / libQt6Sql)
    # whose dep selector ``qt6-base`` doesn't canonically match any of
    # the six library names — sole-artifact fallback can't fire because
    # there are SIX resolved candidates, not one. Every KF6 module +
    # qt6-tools declares ``qt6-base >=6.6`` as a buildDep, so the
    # resolver dead-ends and the whole KDE cascade can't publish.
    #
    # Multi-artifact fallback: when at least one candidate has a
    # resolved on-disk file, return the FIRST candidate by stable iter
    # order. The dep selector already pinned the recipe (only siblings
    # whose recipe.nim ships a matching ``package`` block are reachable
    # here), so picking any artifact of the recipe satisfies the
    # "library is on disk" semantic — the from-source convention's
    # downstream link path then uses the install-mirror's full lib*/
    # tree to actually link against. The fallback is conservative: it
    # only fires when the canonicalization tiers above all failed AND
    # at least one candidate is staged.
    if resolvedCount == 1:
      result = resolvedIdx
    elif resolvedCount > 1:
      # Pick the first resolved candidate; the iteration order over
      # ``walkDir`` is OS-defined but stable within a process, and the
      # consumer's actual link uses the install-mirror tree, not the
      # per-artifact stage tree.
      for i, cand in candidates:
        if cand.resolvedPath.len > 0:
          result = i
          break

proc m9r14hProbeInstallMirrorLibrary*(recipeDir, depName: string): string =
  ## DSL-port M9.R.14h.1 — install-mirror fast-path probe.
  ##
  ## When a sibling recipe has successfully completed an install-mirror
  ## pass (M9.R.14e.2) it owns
  ## ``<recipeDir>/.repro/output/install/usr/lib*/lib<X>.so*`` files
  ## with the upstream SONAME chain preserved.  The per-artifact stage
  ## tree (``.repro/output/<artifactName>/`` walked by
  ## ``m9r14dEnumerateArtifacts``) is the FIRST fast-path; the
  ## install-mirror is a SECOND fast-path covering recipes whose
  ## ``library: cli:`` block did not declare a name that survives the
  ## stage-copy probe (e.g. SONAME-versioned ``libcairo.so.2.11800.0``
  ## with no plain ``libcairo.so`` symlink in the per-artifact tree).
  ##
  ## Returns the absolute path of the first matching library file or
  ## ``""`` when nothing matches.  Mirrors the ``m9r14dProbeArtifactFile``
  ## return-shape so callers can ``len > 0``-gate the result.
  ##
  ## Idempotency guarantee (Gap 1 fix): callers can probe this BEFORE
  ## scheduling a sub-build so a sibling whose install-mirror is on disk
  ## is NEVER re-built within the same dispatcher invocation, even when
  ## the per-process ``fromSourceResolvedRecipes`` cache was cleared
  ## (e.g. by a fresh ``executeBuildTarget`` call from a sub-recurse).
  let mirrorRoot = recipeDir / installMirrorSubpath() / "usr"
  if not dirExists(extendedPath(mirrorRoot)):
    return ""
  let canon = m9r14dCanonicalizeName(depName)
  if canon.len == 0:
    return ""
  # Candidate base names to probe.  We use the canonical lib-stripped
  # form so a dep selector ``zlib`` matches ``libz.so`` AND ``libzlib.so``.
  var bases: seq[string] = @[]
  bases.add("lib" & canon)
  if depName.toLowerAscii != canon:
    # Also probe the un-canonicalized lowercase form so ``zlib`` →
    # ``libzlib.so`` resolves when the recipe baked in the redundant
    # prefix.
    bases.add("lib" & depName.toLowerAscii)
  # Suffix candidates per platform.  Match either the plain ``.so`` /
  # ``.dylib`` / ``.dll`` shape OR a SONAME-versioned shape like
  # ``.so.2`` / ``.so.0.25.0`` so recipes that don't ship the plain
  # symlink (or that ship only the upstream-versioned chain) still
  # register as "already built".
  let suffixes = m9r14dPlatformLibrarySuffixes()
  for libDir in ["lib", "lib64"]:
    let dir = mirrorRoot / libDir
    if not dirExists(extendedPath(dir)):
      continue
    for base in bases:
      for suffix in suffixes:
        let exact = dir / (base & suffix)
        if fileExists(extendedPath(exact)):
          return absolutePath(exact)
      # SONAME-versioned probe: walk the dir for any file starting with
      # ``<base>.so`` (Linux) / ``<base>.dylib`` (Darwin) / ``<base>.dll``
      # (Windows) and accept the first one.  Order is non-deterministic
      # from ``walkDir`` but every match is a legitimate library file so
      # the fast-path stays correct.  We walk with ``extendedPath(dir)``
      # for long-path safety, then strip the ``\\?\`` prefix the walker
      # may have prepended so the return value is the plain canonical
      # form callers compare against.
      for kindPc, walked in walkDir(extendedPath(dir)):
        if kindPc != pcFile and kindPc != pcLinkToFile:
          continue
        var path = walked
        when defined(windows):
          if path.startsWith("\\\\?\\"):
            path = path[4 .. ^1]
        let leaf = lastPathPart(path)
        for suffix in suffixes:
          let prefix = base & suffix
          if leaf.startsWith(prefix):
            return absolutePath(path)
  return ""

proc m9r14hProbeInstallMirrorExecutable*(recipeDir, depName: string): string =
  ## Check the install-mirror for a compiled executable artifact.
  ## Probes `<recipeDir>/.repro/output/install/usr/bin/<depName>`
  ## (or with `.exe` on Windows).
  let binDir = recipeDir / installMirrorSubpath() / "usr" / "bin"
  if not dirExists(extendedPath(binDir)):
    return ""
  let bareCandidate = binDir / depName
  if fileExists(extendedPath(bareCandidate)):
    return absolutePath(bareCandidate)
  let exeCandidate = bareCandidate & ".exe"
  if fileExists(extendedPath(exeCandidate)):
    return absolutePath(exeCandidate)
  return ""

proc m9r14hInstallMirrorHasExecutable(recipeDir: string): bool =
  ## Package selectors do not always name a real executable. For example,
  ## the ``binutils`` package exposes ``ld``, ``as``, and related tools.
  ## A populated final install-mirror bin directory is sufficient evidence
  ## that such a bootstrap package completed.
  let binDir = recipeDir / installMirrorSubpath() / "usr" / "bin"
  if not dirExists(extendedPath(binDir)):
    return false
  for kind, unusedPath in walkDir(extendedPath(binDir)):
    discard unusedPath
    if kind in {pcFile, pcLinkToFile}:
      return true
  false

type
  FromSourceResolveKind* = enum
    ## DSL-port M9.R.9 — discriminated outcome for from-source
    ## resolution. ``rrResolved`` carries a finished profile;
    ## ``rrNeedsBuild`` flags a present sibling recipe with a missing
    ## artefact (the caller schedules a recursive sub-build);
    ## ``rrSiblingMissing`` flags the absence of any sibling recipe
    ## (the caller falls through to stdlib provisioning channels).
    rrResolved
    rrNeedsBuild
    rrSiblingMissing

  FromSourceResolveResult* = object
    case kind*: FromSourceResolveKind
    of rrResolved:
      profile*: PathOnlyToolProfile
    of rrNeedsBuild:
      recipeDir*: string
      expectedArtifact*: string
      toolName*: string
    of rrSiblingMissing:
      attemptedRecipeManifest*: string
      missingToolName*: string

# ---------------------------------------------------------------------------
# M9.R.14e.1 — from-source install-tree search-path discovery
# ---------------------------------------------------------------------------

proc fromSourceInstallTreeRoots*(): seq[string] =
  ## M9.R.14e.1 — installation tree probe roots for a from-source
  ## recipe's sibling install tree. Ordered most-specific first so the
  ## populator emits the M9.R.14e.2 staged-tree first when both layouts
  ## are present. A proc rather than a const since A15: the install mirror
  ## is keyed by the target (``installMirrorSubpath``).
  result = @[installMirrorSubpath() & "/usr", installMirrorSubpath()]
  # The constructors' ``build/out`` staging tree is not keyed by the target:
  # nothing records which build wrote it, so under ``--target`` it is never
  # consulted -- it may hold the native build's objects (CLI/build.md
  # §"Cross Targets: `--target`").
  if effectiveInstallMirrorTarget().len == 0:
    result.add("build/out/usr")
    # M9.R.15e.11 — some autotools projects (Linux-PAM, glibc) hardcode
    # libdir=/lib64 in their configure.ac regardless of --prefix, so the
    # .so files install to ``<destdir>/lib64/`` (no ``/usr/`` segment).
    # Add the bare destdir root so consumers' LIBRARY_PATH /
    # CMAKE_PREFIX_PATH find ``<destdir>/lib64/libpam.so`` etc. The
    # populator's lib + lib64 walk picks up files under either root.
    result.add("build/out")

proc siblingPrefixSubdirs(leaf: string): seq[string] =
  ## ``<mirror>/<leaf>``, plus the unkeyed ``build/out/<leaf>`` staging tree
  ## for a native build only (see ``fromSourceInstallTreeRoots``).
  result = @[installMirrorSubpath() & "/" & leaf]
  if effectiveInstallMirrorTarget().len == 0:
    result.add("build/out/" & leaf)

proc addUniquePath*(dst: var seq[string]; value: string) =
  ## Append ``value`` to ``dst`` when it isn't already present AND when
  ## the directory exists on disk. Centralised so the populator below
  ## stays free of fileExists / dedup boilerplate.
  if value.len == 0: return
  if not dirExists(extendedPath(value)): return
  let abs = absolutePath(value)
  for entry in dst:
    if entry == abs:
      return
  dst.add(abs)

proc populateFromSourceSearchPathsLocal(profile: var PathOnlyToolProfile;
                                        recipeDir: string) =
  ## Internal: populate ONLY this recipe's install-tree search paths
  ## (no transitive walk). Extracted from ``populateFromSourceSearchPaths``
  ## so the M9.R.14f.1 transitive walk can call it per-node without
  ## re-entering the dep-discovery loop.
  for root in fromSourceInstallTreeRoots():
    let prefixRoot = recipeDir / root
    if not dirExists(extendedPath(prefixRoot)):
      continue
    # CMAKE_PREFIX_PATH — points at the install-prefix root.
    addUniquePath(profile.cmakePrefixList, prefixRoot)
    # PKG_CONFIG_PATH — lib/pkgconfig + share/pkgconfig.
    addUniquePath(profile.pkgConfigSearchList, prefixRoot / "lib" / "pkgconfig")
    addUniquePath(profile.pkgConfigSearchList, prefixRoot / "lib64" / "pkgconfig")
    addUniquePath(profile.pkgConfigSearchList, prefixRoot / "share" / "pkgconfig")
    # CPATH — include/ dir.
    addUniquePath(profile.cpathList, prefixRoot / "include")
    # M9.R.15r.3 — also expose every one-level subdir of include/ so
    # nested-header packages (freetype's ``include/freetype2/ft2build.h``
    # is the motivating case) are reachable when a downstream consumer
    # transitively pulls a public header that references the nested
    # symbol via a bare ``#include <ft2build.h>``.
    ##
    ## The bare CPATH thread of ``include/`` is not sufficient because
    ## gcc resolves ``<ft2build.h>`` against ``include/ft2build.h``
    ## (which doesn't exist) rather than walking nested subdirs.
    ## pkg-config consumers query freetype2.pc explicitly and get
    ## ``-I${includedir}/freetype2`` from its Cflags, so direct
    ## consumers (pango, qt6-base) work; but transitive consumers
    ## (mutter -> cairo-ft.h -> <ft2build.h>) do not.
    ##
    ## ## Standard-header shadow guard
    ##
    ## Some packages (gettext's ``textstyle/`` subdir is the motivating
    ## case) ship per-platform wrappers that include FILES named after
    ## standard C/C++ headers (``stdbool.h``, ``stdio.h``, ...). Adding
    ## such subdirs to CPATH causes gcc to pick up the wrapper instead
    ## of the system header, leading to infinite include recursion
    ## (``#include nested depth 200 exceeds maximum of 200``). The
    ## guard below skips any subdir containing a file whose basename
    ## matches a well-known standard C header.
    let includeRoot = prefixRoot / "include"
    if dirExists(extendedPath(includeRoot)):
      for kind, sub in walkDir(includeRoot, relative = false):
        if kind != pcDir: continue
        var shadowsStandard = false
        for fkind, child in walkDir(sub, relative = true):
          if fkind != pcFile: continue
          case child.toLowerAscii()
          of "stdbool.h", "stdio.h", "stddef.h", "stdlib.h",
             "stdint.h", "string.h", "stdarg.h", "assert.h",
             "errno.h", "err.h", "ctype.h", "math.h", "time.h", "limits.h",
             "float.h", "locale.h", "setjmp.h", "signal.h",
             "wchar.h", "wctype.h", "iso646.h", "stdalign.h",
             "stdnoreturn.h", "stdatomic.h", "uchar.h",
             "complex.h", "fenv.h", "inttypes.h", "tgmath.h",
             "threads.h":
            shadowsStandard = true
            break
          else: discard
        if not shadowsStandard:
          addUniquePath(profile.cpathList, sub)
    # LIBRARY_PATH / LD_LIBRARY_PATH — lib/ dir (+ lib64 on multilib
    # distros).
    addUniquePath(profile.libraryPathList, prefixRoot / "lib")
    addUniquePath(profile.libraryPathList, prefixRoot / "lib64")
    # M9.R.14f.2 — also expose the ``bin/`` dir so tools the dep
    # ships (e.g. ``wayland-scanner``) are visible to consumers via
    # ``pathSearchList``.
    let binRoot = prefixRoot / "bin"
    if dirExists(extendedPath(binRoot)):
      let abs = absolutePath(binRoot)
      var present = false
      for p in profile.pathSearchList:
        if p == abs:
          present = true
          break
      if not present:
        profile.pathSearchList.add(abs)

const M9R14fMaxTransitiveDepth* = 16
  ## DSL-port M9.R.14f.1 — sanity bound on the transitive dep walk. The
  ## graph SHOULD already be acyclic (the M9.R.10a cycle-break handles
  ## genuine cycles), so this exists purely to make accidental cycles
  ## terminate fast with a clear diagnostic in tests rather than to
  ## hang the resolver.

proc m9r14fStripConstraint(value: string): string =
  ## DSL-port M9.R.14f.1 — strip a version-constraint suffix off a raw
  ## constraint string so ``"wayland >=1.22"`` → ``"wayland"``. Mirrors
  ## the same trimming the meson_package constructor does for tool refs.
  for i, ch in value:
    if ch == ' ' or ch == '>' or ch == '<' or ch == '=' or
        ch == '~' or ch == '^':
      return value[0 ..< i]
  return value

proc m9r14fDepRecipeName(useDef: InterfaceToolUse): string =
  ## Derive the sibling recipe dir name for a dep. Prefers
  ## ``executableName`` (the canonical from-source resolver key), falls
  ## back to the constraint-stripped ``packageSelector``, and finally to
  ## the trimmed ``rawConstraint``. Empty result = the dep can't be
  ## mapped onto a sibling recipe and the walk skips it.
  if useDef.executableName.len > 0:
    return useDef.executableName
  if useDef.packageSelector.len > 0:
    return m9r14fStripConstraint(useDef.packageSelector)
  if useDef.rawConstraint.len > 0:
    return m9r14fStripConstraint(useDef.rawConstraint)
  ""

const FromSourceRecipeAliases* = [
  (dependency: "libltdl", recipe: "libtool"),
  (dependency: "pkg-config", recipe: "pkgconf"),
  (dependency: "libudev", recipe: "systemd"),
  (dependency: "libsystemd", recipe: "systemd"),
  (dependency: "libcrypt", recipe: "libxcrypt"),
  (dependency: "zlib-dev", recipe: "zlib"),
]
  ## Source packages can publish independently consumed libraries whose
  ## ABI name differs from the upstream source-package name. Keep these
  ## aliases explicit so a dependency still names the interface it consumes
  ## while the resolver builds the source package that actually provides it.

proc m9r14fDepRecipeNames(useDef: InterfaceToolUse): seq[string] =
  ## Return every plausible sibling-recipe name for a dependency.
  ## Library packages commonly provision a concrete artifact name
  ## (for example ``libblkid.so``) while their source recipe is named
  ## after the package selector (``util-linux``). Bundled-library aliases
  ## append the owning source package after the direct candidates.
  for candidate in [
      m9r14fDepRecipeName(useDef),
      m9r14fStripConstraint(useDef.packageSelector),
      m9r14fStripConstraint(useDef.rawConstraint)]:
    if candidate.len == 0 or candidate in result:
      continue
    result.add(candidate)
  let directCandidates = result
  for candidate in directCandidates:
    for alias in FromSourceRecipeAliases:
      if candidate.cmpIgnoreCase(alias.dependency) == 0 and
          alias.recipe notin result:
        result.add(alias.recipe)

proc m9r14fResolveRecipeDir(useDef: InterfaceToolUse;
                            recipeRoot: string): string =
  ## Resolve a dependency to its source recipe. Corpus recipes remain the
  ## primary convention. When the conventional root is the repository's
  ## ``recipes/packages/source`` tree, also admit a same-named in-tree
  ## application recipe under ``apps/``. This lets system images depend on
  ## applications through the regular from-source auto-recurse path without
  ## duplicating application recipes in the package corpus.
  let candidates = m9r14fDepRecipeNames(useDef)
  for candidate in candidates:
    let recipeDir = recipeRoot / candidate
    if fileExists(extendedPath(recipeDir / "repro.nim")):
      return recipeDir

  let sourceRoot = absolutePath(recipeRoot)
  let packagesRoot = parentDir(sourceRoot)
  let recipesRoot = parentDir(packagesRoot)
  if lastPathPart(sourceRoot).cmpIgnoreCase("source") == 0 and
      lastPathPart(packagesRoot).cmpIgnoreCase("packages") == 0 and
      lastPathPart(recipesRoot).cmpIgnoreCase("recipes") == 0:
    let appsRoot = parentDir(recipesRoot) / "apps"
    for candidate in candidates:
      let recipeDir = appsRoot / candidate
      if fileExists(extendedPath(recipeDir / "repro.nim")):
        return recipeDir

  # Federated package catalogs are siblings of product repositories rather
  # than descendants of them. Product-owned applications still satisfy
  # package dependencies through the local apps/<selector> convention.
  var productRoot = getCurrentDir()
  for _ in 0 .. 4:
    let appsRoot = productRoot / "apps"
    for candidate in candidates:
      let recipeDir = appsRoot / candidate
      if fileExists(extendedPath(recipeDir / "repro.nim")):
        return recipeDir
    let parent = parentDir(productRoot)
    if parent == productRoot:
      break
    productRoot = parent

  let fallbackName =
    if useDef.executableName.len > 0: useDef.executableName
    elif candidates.len > 0: candidates[0]
    else: m9r14fDepRecipeName(useDef)
  recipeRoot / fallbackName

proc m9r14fLoadInterfaceToolUses*(recipeDir: string): seq[InterfaceToolUse] =
  ## DSL-port M9.R.14f.1 — read the sibling recipe's
  ## ``project-interface.rbsz`` and return its ``toolUses`` (which carry
  ## both ``nativeBuildDeps`` and ``buildDeps``). Returns the empty seq
  ## when the recipe has not been built yet OR the artifact is
  ## unreadable — the caller treats that as "no transitive walk available
  ## for this dep" and moves on. Auto-recurse (M9.R.9) ensures the
  ## interface exists by the time a consumer reaches this code path.
  let interfacePath = recipeDir / ".repro" / "build" / "repro" /
    "project-interface.rbsz"
  if not fileExists(extendedPath(interfacePath)):
    return
  try:
    let artifact = readInterfaceArtifact(interfacePath)
    result = artifact.projectInterface.toolUses
  except CatchableError:
    discard

proc readPathOnlyBuildIdentity*(path: string): PathOnlyBuildIdentity

proc mergeSourceDependencyProfile(profile: var PathOnlyToolProfile;
                                  dependency: PathOnlyToolProfile) =
  for path in dependency.realizedStorePaths:
    if path.len > 0 and path notin profile.realizedStorePaths:
      profile.realizedStorePaths.add(path)
  if dependency.resolvedExecutablePath.len > 0:
    addUniquePath(profile.pathSearchList, parentDir(dependency.resolvedExecutablePath))
  if dependency.installMethod != "path":
    for path in dependency.pathSearchList:
      addUniquePath(profile.pathSearchList, path)
  for path in dependency.pkgConfigSearchList:
    addUniquePath(profile.pkgConfigSearchList, path)
  for path in dependency.cmakePrefixList:
    addUniquePath(profile.cmakePrefixList, path)
  for path in dependency.cpathList:
    addUniquePath(profile.cpathList, path)
  for path in dependency.libraryPathList:
    addUniquePath(profile.libraryPathList, path)

proc populateFromSourceSearchPathsImpl(profile: var PathOnlyToolProfile;
                                       recipeDir: string;
                                       recipeRoot: string;
                                       visited: var HashSet[string];
                                       depth: int) =
  ## DSL-port M9.R.14f.1 — recursive worker. Visits THIS node, then walks
  ## every dep declared in the node's ``project-interface.rbsz`` and
  ## recurses for each dep that has a sibling from-source recipe.
  if depth > M9R14fMaxTransitiveDepth:
    return
  let key = absolutePath(recipeDir)
  if key in visited:
    return
  visited.incl(key)
  populateFromSourceSearchPathsLocal(profile, recipeDir)
  # Walk the recipe's declared deps and recurse for each from-source
  # sibling. An unresolved cycle-break tool is skipped, while a completed
  # source mirror remains part of the search-path closure.
  for useDef in m9r14fLoadInterfaceToolUses(recipeDir):
    if useDef.depKind == DepKindNative:
      continue
    for depName in m9r14fDepRecipeNames(useDef):
      let depDir = recipeRoot / depName
      if not fileExists(extendedPath(depDir / "repro.nim")):
        continue
      if depName in fromSourceCycleBrokenTools and
          m9r14hProbeInstallMirrorExecutable(
            depDir, useDef.executableName).len == 0 and
          not m9r14hInstallMirrorHasExecutable(depDir):
        continue
      populateFromSourceSearchPathsImpl(profile, depDir, recipeRoot,
        visited, depth + 1)
      break

proc populateFromSourceSearchPaths*(profile: var PathOnlyToolProfile;
                                    recipeDir: string;
                                    recipeRoot = "") =
  ## DSL-port M9.R.14e.1 + M9.R.14f.1 — fill the four extra search-path
  ## channels on ``profile`` by probing the sibling recipe's install
  ## tree(s) AND, recursively, every from-source sibling recipe the
  ## sibling itself depends on.
  ##
  ## The probe walks ``FromSourceInstallTreeRoots`` for each known FHS
  ## subdir (``lib``, ``lib/pkgconfig``, ``include``, ``share/pkgconfig``)
  ## and adds the dirs that exist on disk to the corresponding list.
  ##
  ## M9.R.14f.1 layered the transitive walk on top: the resolver reads
  ## ``<recipeDir>/.repro/build/repro/project-interface.rbsz`` to
  ## discover the dep's own deps and recurses into each from-source
  ## sibling. The visited-set prevents infinite recursion on accidental
  ## cycles; depth is capped at ``M9R14fMaxTransitiveDepth`` as a
  ## sanity bound. Unresolved tools in ``fromSourceCycleBrokenTools`` are
  ## skipped because they are stdlib-provisioned. Completed source mirrors
  ## still contribute their install-tree search paths.
  ##
  ## The autotools_package / meson_package constructors stage the
  ## upstream's ``make install DESTDIR=<recipe>/build/out`` (or
  ## ``meson install --destdir=...``) tree under ``build/out/usr/`` so
  ## the resolver finds the upstream's full install layout there
  ## directly — no extra stage-copy needed.
  ##
  ## Idempotent + deterministic: same inputs (recipe tree on disk) →
  ## same lists. Order is depth-first preorder from ``recipeDir`` so a
  ## graph ``consumer → A → B → C`` populates in order ``A, B, C``.
  let effectiveRoot =
    if recipeRoot.len > 0: recipeRoot
    else: parentDir(absolutePath(recipeDir))
  var visited: HashSet[string] = initHashSet[string]()
  populateFromSourceSearchPathsImpl(profile, recipeDir, effectiveRoot,
    visited, 0)

proc fromSourceSearchPathsCurrent*(profile: PathOnlyToolProfile): bool =
  ## Return whether a cached from-source profile still describes the
  ## auxiliary paths currently exposed by its recipe closure. Source
  ## packages can be rebuilt into a different FHS layout (most commonly
  ## ``lib`` changing to ``lib64``) without changing the consumer's project
  ## interface. Reusing the old identity in that case leaves pkg-config and
  ## the linker pointed at directories that no longer contain the dependency.
  # Existence of the producer cannot validate its dependency identities or
  # fallback selection. Re-resolve declared closures before reusing an identity.
  if profile.lockIdentity.contains(":closure:"):
    return false
  let recipeDir =
    if profile.installMethod == "from-source": profile.selectedStorePath
    elif profile.installMethod in ["nix", "tarball", "scoop"] and
        profile.executableName.len > 0:
      m9r14fResolveRecipeDir(InterfaceToolUse(
        packageSelector: profile.packageSelector,
        executableName: profile.executableName), fromSourceRecipeRoot())
    else: ""
  let interfacePath = recipeDir /
    ".repro/build/repro/project-interface.rbsz"
  if recipeDir.len > 0 and fileExists(extendedPath(interfacePath)):
    try:
      let declared = readInterfaceArtifact(interfacePath).projectInterface
      let uses = if profile.installMethod == "from-source": declared.toolUses
                 else: declared.runtimeToolUses
      if uses.len > 0:
        return false
    except CatchableError:
      return false
  if profile.installMethod != "from-source":
    return true
  if profile.selectedStorePath.len == 0 or
      profile.resolvedExecutablePath.len == 0:
    return false

  var current = PathOnlyToolProfile(
    pathSearchList: @[parentDir(profile.resolvedExecutablePath)])
  populateFromSourceSearchPaths(current, profile.selectedStorePath)
  current.pathSearchList == profile.pathSearchList and
    current.pkgConfigSearchList == profile.pkgConfigSearchList and
    current.cmakePrefixList == profile.cmakePrefixList and
    current.cpathList == profile.cpathList and
    current.libraryPathList == profile.libraryPathList

proc dryRunPlannedFromSourceProfile(useDef: InterfaceToolUse;
                                    recipeDir, expectedArtifact: string):
    PathOnlyToolProfile =
  let name = useDef.executableName
  let absolute =
    when defined(windows):
      addFileExt(expectedArtifact, ExeExt)
    else:
      expectedArtifact
  let absoluteArtifact = absolutePath(absolute)
  result = PathOnlyToolProfile(
    installMethod: "from-source",
    packageSelector: useDef.packageSelector,
    packageId:
      if useDef.packageSelector.len > 0: useDef.packageSelector
      else: name & "@from-source",
    declaredExecutablePath: name,
    executableName: name,
    pathSearchList: @[parentDir(absoluteArtifact)],
    resolvedExecutablePath: absoluteArtifact,
    realizedStorePaths: @[absolutePath(recipeDir)],
    selectedStorePath: absolutePath(recipeDir),
    realizationBoundary: absolutePath(recipeDir),
    lockIdentity: "from-source:" & name & ":recipe:" &
      absolutePath(recipeDir) & ":dry-run",
    adapterStrength: asStrong,
    cachePortability: cpLocalOnly,
    practicalHardening: phNone)
  refreshProfileIdentity(result)

var consumeScanMemo: TargetObjectScanMemo
  ## Consume-time object-check scans of sibling target mirrors, reused while
  ## a mirror's stat fingerprint is unchanged: one resolution session asks
  ## for the same sibling once per consuming tool use, and the scan reads
  ## every native object in the mirror. Process-wide like the resolver's
  ## other per-session state; an entry is only reused for an unchanged tree.

proc tryResolveFromSourceToolImpl(useDef: InterfaceToolUse;
                                  recipeRoot: string): FromSourceResolveResult =
  ## DSL-port M9.R.9 — non-raising variant of ``resolveFromSourceTool``.
  ## Returns a discriminated outcome the caller pattern-matches on:
  ##
  ##   * ``rrResolved``       — the sibling recipe exists AND its
  ##                            artefact is on disk; ``profile`` carries
  ##                            the resolved ``PathOnlyToolProfile``.
  ##   * ``rrNeedsBuild``     — the sibling recipe exists but its
  ##                            artefact is missing. ``recipeDir`` +
  ##                            ``expectedArtifact`` give the dispatcher
  ##                            the data it needs to schedule a recursive
  ##                            sub-build.
  ##   * ``rrSiblingMissing`` — no ``repro.nim`` at the conventional
  ##                            location; the caller MAY fall through to
  ##                            stdlib provisioning channels declared on
  ##                            the ``useDef`` itself.
  ##
  ## An empty ``executableName`` is still a hard error (the resolver has
  ## no way to derive a recipe dir without it) — that path raises just
  ## like the legacy entry point.
  let root =
    if recipeRoot.len > 0: recipeRoot
    else: fromSourceRecipeRoot()
  let name = useDef.executableName
  if name.len == 0:
    raise newException(OSError,
      "tool-resolution failed: from-source mode requires a non-empty " &
        "executableName on the tool use (package \"" &
        useDef.packageSelector & "\")")
  let recipeDir = m9r14fResolveRecipeDir(useDef, root)
  let recipeManifest = recipeDir / "repro.nim"
  if not fileExists(extendedPath(recipeManifest)):
    return FromSourceResolveResult(kind: rrSiblingMissing,
      attemptedRecipeManifest: recipeManifest,
      missingToolName: name)

  # M9.R.14d.1 — enumerate every artifact the sibling recipe has
  # staged AND every artifact it declared in its interface. Match the
  # dep's `executableName` (which is just the package selector for
  # ``nativeBuildDeps: "zlib"``-style deps) against the artifact names
  # with library-vs-executable + canonicalization awareness.
  #
  # Falls back to the pre-M9.R.14d "name-as-artifact" probe when no
  # candidates can be enumerated (the recipe's `.repro/output/` tree
  # is empty / missing) so existing tests + the executable-style probe
  # for tools like ``meson`` keep working unchanged.
  let baseCandidate = recipeDir / ".repro" / "output" /
    targetKeyedOutputName(name) / name
  if not realizationInfoMatchesCurrentPlatform(recipeDir):
    return FromSourceResolveResult(kind: rrNeedsBuild,
      recipeDir: recipeDir,
      expectedArtifact: baseCandidate,
      toolName: name)
  var candidates = m9r14dEnumerateArtifacts(recipeDir)
  var resolved = ""
  # Prefer the complete install mirror for executable tools. Its ELF RPATH
  # normalization has already run and its sibling data/library tree is intact.
  # The per-artifact copy can retain a build-only RPATH, which makes otherwise
  # valid source tools such as xz fail before the action receives aux paths.
  let mirrorExecutable = m9r14hProbeInstallMirrorExecutable(recipeDir, name)
  if mirrorExecutable.len > 0:
    resolved = mirrorExecutable
  elif candidates.len > 0:
    let pickIdx = m9r14dPickBestMatch(candidates, name)
    if pickIdx >= 0 and candidates[pickIdx].resolvedPath.len > 0:
      resolved = candidates[pickIdx].resolvedPath
  if resolved.len == 0:
    # Pre-M9.R.14d fallback: name-as-artifact probe. Covers the case
    # where the recipe stages under the dep's exact name (e.g. meson
    # → `.repro/output/meson/meson`) and never declared a library
    # block.
    var legacyCandidates: seq[string] = @[baseCandidate]
    when defined(windows):
      legacyCandidates.add(baseCandidate & ".exe")
    else:
      legacyCandidates.add(baseCandidate & ".exe")
    for candidate in legacyCandidates:
      if fileExists(extendedPath(candidate)):
        when defined(windows):
          resolved = candidate
          break
        else:
          if {fpUserExec, fpGroupExec, fpOthersExec}.anyIt(
              it in getFilePermissions(extendedPath(candidate))):
            resolved = candidate
            break
  if resolved.len == 0:
    # DSL-port M9.R.14h.1 — install-mirror fast-path.  If the per-
    # artifact tree didn't probe a library AND the legacy bare-name
    # probe missed (the typical case for a recipe that ONLY stages via
    # ``emitInstallTreeMirror``), check the install-mirror at
    # ``<recipeDir>/.repro/output/install/usr/lib*/lib<name>*.so*``.
    # Treat presence as a strong "already built" signal so the
    # dispatcher's auto-recurse path skips the sub-build — preventing
    # the determinism break where a sibling that successfully published
    # in an earlier sub-recurse gets its install mirror clobbered by a
    # fresh ``rm -rf install/usr`` from ``emitInstallTreeMirror``.
    let mirrorHit = m9r14hProbeInstallMirrorLibrary(recipeDir, name)
    if mirrorHit.len > 0:
      resolved = mirrorHit
    else:
      let mirrorExeHit = m9r14hProbeInstallMirrorExecutable(recipeDir, name)
      if mirrorExeHit.len > 0:
        resolved = mirrorExeHit
  if resolved.len == 0:
    # DSL-port M9.R.15h.14 — share-only-package fast-path.
    #
    # Some CMake packages ship NO compiled libraries — they're pure
    # CMake module collections installed under ``<prefix>/share/cmake/``
    # or ``<prefix>/share/<NAME>/``.  Canonical example: KDE's
    # extra-cmake-modules (ECM), which every KF6 module declares as a
    # buildDep but which has no ``.so`` or executable to probe.
    #
    # M9.R.15p.1.6 — widened to also probe ``<prefix>/lib/cmake/`` and
    # ``<prefix>/lib64/cmake/``.  Canonical example: KDE's
    # plasma-wayland-protocols, whose CMake config installs at
    # ``lib/cmake/PlasmaWaylandProtocols/PlasmaWaylandProtocolsConfig.
    # cmake`` (one less nesting level than the share/-rooted form, and
    # under lib/, not share/).  Two layout shapes covered:
    #
    #   * share-rooted with extra ``cmake/`` nesting:
    #         <share>/<Pkg>/cmake/<Pkg>Config.cmake     (ECM)
    #   * lib-rooted without the extra cmake/ nesting:
    #         <lib>/cmake/<Pkg>/<Pkg>Config.cmake       (plasma-wayland-
    #                                                    protocols, every
    #                                                    standard CMake
    #                                                    package-config
    #                                                    install)
    #
    # Probe both the install-mirror and the build/out trees for the
    # canonical CMake-config locations.
    var probeRoots: seq[tuple[root: string, layout: string]] = @[]
    for prefixSubdir in siblingPrefixSubdirs("usr"):
      let prefixRoot = recipeDir / prefixSubdir
      if dirExists(extendedPath(prefixRoot)):
        probeRoots.add((root: prefixRoot / "share", layout: "share"))
        probeRoots.add((root: prefixRoot / "lib" / "cmake", layout: "lib"))
        probeRoots.add((root: prefixRoot / "lib64" / "cmake", layout: "lib"))
    block configWalk:
      for probe in probeRoots:
        if not dirExists(extendedPath(probe.root)):
          continue
        for kindPc, walked in walkDir(extendedPath(probe.root)):
          if kindPc != pcDir and kindPc != pcLinkToDir:
            continue
          var subdir = walked
          when defined(windows):
            if subdir.startsWith("\\\\?\\"):
              subdir = subdir[4 .. ^1]
          let subdirName = lastPathPart(subdir)
          # Layout-specific probe paths:
          #   share: <share>/<Pkg>/cmake/<Pkg>Config.cmake
          #   lib:   <lib>/cmake/<Pkg>/<Pkg>Config.cmake
          let cmakeConfig =
            if probe.layout == "share":
              subdir / "cmake" / (subdirName & "Config.cmake")
            else:
              subdir / (subdirName & "Config.cmake")
          if fileExists(extendedPath(cmakeConfig)):
            resolved = absolutePath(cmakeConfig)
            break configWalk
  if resolved.len == 0:
    # DSL-port M9.R.28.4 — pkgconfig-only-package fast-path.
    #
    # Pure-header X11 protocol packages (xorgproto, xtrans, xorg-macros)
    # ship NO compiled libraries and NO CMake configs — only ``.pc``
    # files (e.g. ``xproto.pc``, ``xext.pc``, ``xtrans.pc``) under
    # ``<prefix>/share/pkgconfig/`` plus headers under
    # ``<prefix>/include/X11/``. The buildDep gets resolved via
    # ``PKG_CONFIG_PATH`` at consumer compile time; the resolver just
    # needs to confirm SOMETHING shipped so the dep is satisfied.
    #
    # Probe ``<install-mirror>/lib/pkgconfig/`` AND
    # ``<install-mirror>/share/pkgconfig/`` for ANY ``.pc`` file.
    # Presence of any .pc satisfies the "buildDep produced an artefact"
    # check; PKG_CONFIG_PATH (built from the install-mirror via
    # ``addUniquePath`` in toolProfileFor) takes care of consumption.
    block pcWalk:
      for prefixSubdir in siblingPrefixSubdirs("usr"):
        let prefixRoot = recipeDir / prefixSubdir
        for pcSubdir in ["lib/pkgconfig", "lib64/pkgconfig",
                         "share/pkgconfig"]:
          let pcRoot = prefixRoot / pcSubdir
          if not dirExists(extendedPath(pcRoot)):
            continue
          for kindPc, walked in walkDir(extendedPath(pcRoot)):
            if kindPc != pcFile and kindPc != pcLinkToFile:
              continue
            var entry = walked
            when defined(windows):
              if entry.startsWith("\\\\?\\"):
                entry = entry[4 .. ^1]
            if entry.endsWith(".pc"):
              resolved = absolutePath(entry)
              break pcWalk
  if resolved.len == 0:
    # Data-only packages such as IANA tzdata intentionally publish no
    # executable, library, pkg-config file, or CMake config. A regular
    # file in the realized share tree is sufficient build evidence.
    block sharedDataWalk:
      for prefixSubdir in siblingPrefixSubdirs("usr"):
        let shareRoot = recipeDir / prefixSubdir / "share"
        if not dirExists(extendedPath(shareRoot)):
          continue
        for entry in walkDirRec(extendedPath(shareRoot)):
          if fileExists(extendedPath(entry)):
            resolved = absolutePath(entry)
            break sharedDataWalk
  if resolved.len == 0:
    # Configuration-only packages can publish exclusively below etc/.
    # ca-certificates is the canonical case: its completed artifact is
    # etc/ssl/certs/ca-certificates.crt rather than an executable or
    # library. Treat a regular staged configuration file as build evidence.
    block configurationDataWalk:
      for etcSubdir in siblingPrefixSubdirs("etc"):
        let etcRoot = recipeDir / etcSubdir
        if not dirExists(extendedPath(etcRoot)):
          continue
        for entry in walkDirRec(extendedPath(etcRoot)):
          if fileExists(extendedPath(entry)):
            resolved = absolutePath(entry)
            break configurationDataWalk
  if resolved.len == 0:
    # Some non-executable system payloads live under a package-specific
    # lib directory instead of share/. The Linux kernel, for example,
    # publishes vmlinuz, System.map, and its module tree below
    # usr/lib/reproos-kernel. Restrict this fallback to directories whose
    # basename matches the dependency at a hyphen boundary so an unrelated
    # library file cannot satisfy a missing package.
    let depName = name.toLowerAscii
    block packageLibDataWalk:
      for prefixSubdir in siblingPrefixSubdirs("usr"):
        let prefixRoot = recipeDir / prefixSubdir
        for libSubdir in ["lib", "lib64"]:
          let libRoot = prefixRoot / libSubdir
          if not dirExists(extendedPath(libRoot)):
            continue
          for kindPc, walked in walkDir(extendedPath(libRoot)):
            if kindPc != pcDir and kindPc != pcLinkToDir:
              continue
            let dirName = lastPathPart(walked).toLowerAscii
            if dirName != depName and
                not dirName.startsWith(depName & "-") and
                not dirName.endsWith("-" & depName):
              continue
            for entry in walkDirRec(extendedPath(walked)):
              if fileExists(extendedPath(entry)):
                resolved = absolutePath(entry)
                break packageLibDataWalk
  if resolved.len == 0:
    # Aggregate packages do not necessarily ship an artifact named after the
    # package selector. shadow-utils, for example, installs useradd, login,
    # passwd, and libsubid, but no "shadow-utils" binary or library. The
    # install-mirror stamp is written only after the complete prefix has been
    # staged, so it is the package-level completion evidence for this shape.
    let mirrorStamp = recipeDir / installMirrorSubpath() /
      ".m9r14e_2_install_mirror.stamp"
    if fileExists(extendedPath(mirrorStamp)):
      resolved = absolutePath(mirrorStamp)
  if resolved.len == 0:
    return FromSourceResolveResult(kind: rrNeedsBuild,
      recipeDir: recipeDir,
      expectedArtifact: baseCandidate,
      toolName: name)

  let absolute = absolutePath(resolved)
  var profile = PathOnlyToolProfile(
    installMethod: "from-source",
    packageSelector: useDef.packageSelector,
    packageId:
      if useDef.packageSelector.len > 0: useDef.packageSelector
      else: name & "@from-source",
    declaredExecutablePath: name,
    executableName: name,
    pathSearchList: @[parentDir(absolute)],
    resolvedExecutablePath: absolute,
    realizedStorePaths: @[recipeDir],
    selectedStorePath: recipeDir,
    realizationBoundary: recipeDir,
    lockIdentity: "from-source:" & name & ":recipe:" & recipeDir,
    adapterStrength: asStrong,
    cachePortability: cpLocalOnly,
    practicalHardening: phNone)

  # M9.R.14e.1 — populate the four extra search-path channels by
  # probing the sibling recipe's install tree. We support TWO layouts:
  #
  #   1. ``<recipeDir>/build/out/usr/`` — the autotools_package /
  #      meson_package staging tree (DESTDIR for ``make install``,
  #      ``--destdir`` for ``meson install``). Already populated by
  #      every recipe that uses the new constructors.
  #   2. ``<recipeDir>/.repro/output/install/usr/`` — the M9.R.14e.2
  #      full-tree stage-copy layout. Reserved for the next milestone
  #      step; the resolver probes it now so the data structure works
  #      end-to-end once stage-copy starts populating it.
  #
  # Each list is deduplicated and only populated with directories that
  # actually exist on disk so the engine doesn't add bogus entries to
  # the action's env vars.
  # M9.R.14f.1 — pass ``root`` so the transitive walk knows where to
  # look up sibling recipes. Without an explicit root the walk uses
  # ``parentDir(absolutePath(recipeDir))``, which is correct in
  # production (where ``recipeDir = <root>/<name>``) but the tests'
  # ``REPRO_FROM_SOURCE_ROOT`` override pattern wants the explicit form.
  populateFromSourceSearchPaths(profile, recipeDir, root)

  # The object check again, at consume time (CLI/build.md §"Cross Targets:
  # `--target`"): a target mirror written before the check existed, or
  # altered since, is refused here rather than linked. Before the probes,
  # so nothing in a refused mirror is executed.
  let consumeTriple = effectiveInstallMirrorTarget()
  if consumeTriple.len > 0:
    let context = "sibling '" & name & "' consumed under --target"
    let mirror = recipeDir / installMirrorSubpath()
    refuseTargetObjectMismatches(
      targetObjectMismatches(consumeScanMemo, mirror, consumeTriple),
      mirror, consumeTriple, context)
    if fileExists(extendedPath(absolute)):
      let bad = targetObjectMismatchesInFile(absolute,
        targetObjectRuleFor(consumeTriple))
      if bad.len > 0:
        raise newException(TargetObjectMismatch, context & ": " &
          bad.join("; "))

  profile.probes = collectConfiguredProbes(absolute,
    useDef.packageSelector, useDef.executableName)
  refreshProfileIdentity(profile)
  FromSourceResolveResult(kind: rrResolved, profile: profile)

proc tryResolveFromSourceTool*(useDef: InterfaceToolUse;
                               recipeRoot = "";
                               hostSide = false): FromSourceResolveResult =
  ## Resolve `useDef` to a sibling source recipe's realized artefact.
  ##
  ## ReproOS-Add-On-Mode A15: the sibling's install mirror is keyed by the
  ## target the build compiles for (`installMirrorSubpath`), and WHICH
  ## side of the host/target split a dependency is on decides which mirror
  ## is read. `hostSide` is for a `nativeBuildDeps:` entry -- a tool that
  ## runs on the build host -- and reads the sibling's native mirror even
  ## under `--target`; a `buildDeps:` / `runtimeDeps:` entry reads the
  ## target's (From-Source-Build-Recipes.md §"Package-level dependency
  ## declarations").
  if hostSide:
    withInstallMirrorTarget(""):
      result = tryResolveFromSourceToolImpl(useDef, recipeRoot)
  else:
    result = tryResolveFromSourceToolImpl(useDef, recipeRoot)

proc resolveFromSourceTool*(useDef: InterfaceToolUse;
                            recipeRoot = ""): PathOnlyToolProfile =
  ## M9.Q resolver entry point. ``useDef.executableName`` drives the
  ## sibling recipe lookup: the convention is that a tool ``foo`` is
  ## built from ``recipes/packages/source/foo/`` and the resulting
  ## binary is at ``.repro/output/foo/foo``.
  ##
  ## The recipe package is conventionally named ``<name>Source`` (e.g.
  ## ``mesonSource``), but the from-source-custom convention's
  ## stage-copy step is keyed off the ``executable <name>:`` member,
  ## NOT the package name — so the resolver uses ``executableName``
  ## (e.g. ``meson``) for the directory layout too.
  ##
  ## DSL-port M9.R.9 — this entry point now delegates to
  ## ``tryResolveFromSourceTool`` and raises ``OSError`` for the
  ## ``rrNeedsBuild`` / ``rrSiblingMissing`` outcomes so existing
  ## call-sites (and the M9.Q acceptance test) keep their raise
  ## contract. New dispatchers that want auto-recurse + stdlib
  ## fall-through should call ``tryResolveFromSourceTool`` directly.
  let outcome = tryResolveFromSourceTool(useDef, recipeRoot)
  case outcome.kind
  of rrResolved:
    result = outcome.profile
  of rrSiblingMissing:
    raise newException(OSError,
      "tool-resolution failed: --tool-provisioning=from-source requested " &
      "for \"" & outcome.missingToolName & "\" (package \"" &
      useDef.packageSelector & "\") but no sibling recipe at " &
      outcome.attemptedRecipeManifest &
      ". Provide a from-source recipe or pick a different " &
      "--tool-provisioning mode (path|nix|tarball|scoop).")
  of rrNeedsBuild:
    raise newException(OSError,
      "tool-resolution failed: --tool-provisioning=from-source requested " &
      "for \"" & outcome.toolName & "\" but its sibling recipe at " &
      outcome.recipeDir &
      " has not produced an artefact at " & outcome.expectedArtifact &
      " (or .exe). Build the recipe first: `repro build " &
      outcome.recipeDir & " --no-runquota` (M9.Q.1 follow-up will auto-recurse).")

proc tryResolveStdlibProvisioning*(useDef: InterfaceToolUse;
                                  storeRoot: string;
                                  profile: var PathOnlyToolProfile): bool =
  ## DSL-port M9.R.10a — shared stdlib fall-through helper. Walks the
  ## host-preference order (nix on Nix-capable hosts → scoop on Windows →
  ## tarball anywhere) against whatever provisioning channels the
  ## ``useDef`` carries from the stdlib ``package <name>:`` block.
  ##
  ## Returns ``true`` and fills ``profile`` when one of the channels
  ## resolves; ``false`` when no channel is declared on the use. The
  ## individual channel resolvers may themselves raise ``OSError`` —
  ## those propagate to the caller because they indicate a declared
  ## channel that failed to resolve at run time (not a missing channel).
  ##
  ## Used by:
  ##   * ``toolProfileFor(tpmFromSource, ...)`` for the ``rrSiblingMissing``
  ##     outcome (M9.R.9 fall-through).
  ##   * The dispatcher-side cycle break in ``executeBuildTarget``
  ##     (M9.R.10a) — when an auto-recurse cycle is detected we route
  ##     the closing-edge tool through stdlib provisioning instead of
  ##     raising, breaking the cycle without sacrificing from-source
  ##     semantics for the rest of the graph.
  const isNixHost = defined(linux) or defined(macosx)
  if isNixHost and useDef.nixProvisioning.len > 0:
    profile = resolveNixTool(useDef, storeRoot)
    return true
  if defined(windows) and useDef.scoopProvisioning.len > 0:
    profile = resolveScoopTool(useDef, storeRoot)
    return true
  if useDef.tarballProvisioning.len > 0:
    profile = resolveTarballTool(useDef, storeRoot)
    return true
  false

proc tarballModeFallsThroughToFromSource*(useDef: InterfaceToolUse): bool =
  ## Under ``--tool-provisioning=tarball``, whether this tool use is realized
  ## by its package's from-source recipe instead of a tarball: exactly when
  ## the package declares no tarball for the host
  ## (Dependency-Provisioning-In-Build-Graph.md 4.3). It is decided by the
  ## ABSENCE of a host tarball, never by the failure of one, so a download
  ## that fails cannot silently become a source build. A use with no
  ## executable name has no recipe to find and keeps the tarball diagnostic.
  useDef.executableName.len > 0 and not hasHostTarballProvisioning(useDef)

proc tarballModeHostToolchainRefusal*(useDef: InterfaceToolUse;
                                      hostOs = hostOS): string =
  ## The refusal, or "", for a tarball-mode fall-through to one of the
  ## Linux C toolchain's source recipes. Decided where the fall-through is,
  ## so the build stops naming the scope rule instead of descending into
  ## the `make -> gcc -> gmp -> ... -> gcc` cycle.
  if hostOs != "linux" or
      useDef.packageSelector notin LinuxHostToolchainPackages or
      not tarballModeFallsThroughToFromSource(useDef):
    return ""
  "tool-resolution failed: --tool-provisioning=tarball does not realize " &
    "the C toolchain on a Linux host: \"" & useDef.packageSelector &
    "\" has no tarball for this Linux host, and its source recipe is part of the " &
    "gcc/make/binutils bootstrap cycle no tarball breaks " &
    "(Dependency-Provisioning-In-Build-Graph.md §4.3, \"Not the Linux C " &
    "toolchain\"). Take the toolchain from the host: " &
    "--tool-provisioning=path, or nix."

proc noHostTarballSentence(useDef: InterfaceToolUse): string =
  "package \"" & useDef.packageSelector & "\" has no tarball realization " &
    "for this host (cpu=" & hostCpuToken() & " os=" & hostOsToken() & "; " &
    $useDef.tarballProvisioning.len & " tarball entries declared)"

proc resolveTarballModeFromSource(useDef: InterfaceToolUse):
    PathOnlyToolProfile =
  ## The tarball-mode fall-through (Dependency-Provisioning-In-Build-Graph.md
  ## 4.3): the package's from-source recipe, found where
  ## ``--tool-provisioning=from-source`` looks for it. A built recipe is
  ## used as from-source mode uses it. An unbuilt one is built by
  ## ``repro build``'s auto-recurse pass before the consuming graph is
  ## resolved, so reaching it unbuilt here means a caller that does not
  ## build recipes (dev-env activation) or a build that failed; the error
  ## names the command that builds it.
  let outcome = tryResolveFromSourceTool(useDef)
  case outcome.kind
  of rrResolved:
    result = outcome.profile
  of rrNeedsBuild:
    if absolutePath(outcome.recipeDir) in fromSourceDryRunPlannedRecipes:
      return dryRunPlannedFromSourceProfile(useDef, outcome.recipeDir,
        outcome.expectedArtifact)
    raise newException(OSError,
      "tool-resolution failed: " & noHostTarballSentence(useDef) &
      ", so tarball provisioning falls through to its from-source recipe " &
      "at " & outcome.recipeDir & ", which has not produced " &
      outcome.expectedArtifact & " yet. `repro build` of a project that " &
      "uses it builds the recipe first; to build it directly, run `repro " &
      "build " & outcome.recipeDir & "`.")
  of rrSiblingMissing:
    raise newException(OSError,
      "tool-resolution failed: " & noHostTarballSentence(useDef) &
      ", and no from-source recipe to fall through to exists at " &
      outcome.attemptedRecipeManifest & ". Declare a tarball for this " &
      "host in the package's `provisioning:` block, or add a source recipe " &
      "at that path (REPRO_FROM_SOURCE_ROOT selects another recipe root).")

proc mkAuxChannelProducerProfile(useDef: InterfaceToolUse;
                                 dirs: ProducerAuxDirs):
    PathOnlyToolProfile =
  ## Cross-Repo-Source-Consumption SC-3: a ``uses:`` selector that resolves to
  ## a from-source sibling PROJECT consumed through the LIBRARY aux channels
  ## has NO executable on PATH — its library reaches the consuming action via
  ## ``CPATH``/``LIBRARY_PATH``/``LD_LIBRARY_PATH`` (the aux channels the engine
  ## threads at fork time), not via PATH. Build a profile that carries the
  ## producer's realized library dirs directly on the SAME
  ## ``cpathList``/``libraryPathList``/``pkgConfigSearchList``/``cmakePrefixList``
  ## fields the from-source resolver populates, so pre-flight identity
  ## resolution does NOT raise the path-mode "not found in PATH" diagnostic AND
  ## the resolver closure's EXISTING aux projection returns these dirs for the
  ## consuming action's ``CPATH``/``LIBRARY_PATH``/``LD_LIBRARY_PATH`` — a NEW
  ## source (from-source sibling PROJECT build) feeding the SAME channels.
  ##
  ## The profile is SEALED through ``refreshProfileIdentity`` like every
  ## other adapter's. It was not, and the object literal's zero-initialized
  ## ``profileFingerprint`` was therefore shipped as if it were a computed
  ## one: two library producers with entirely different realized include /
  ## lib directories both fingerprinted to ``0000…0000`` and compared
  ## EQUAL. Everything that keys on ``profileFingerprint`` — including the
  ## typed-tool action's weak fingerprint in ``repro_cli_support``'s
  ## ``reprobuild.localProjectAction`` — could not tell them apart. Sealing
  ## here hashes the four aux-channel lists (``profileFingerprintFor``
  ## writes all of them), so a producer whose realized dirs move gets a
  ## different fingerprint. ``resolvedExecutableContentDigest("")`` is a
  ## no-op for the empty ``resolvedExecutablePath``, so the seal costs no
  ## I/O for this adapter.
  result = PathOnlyToolProfile(
    installMethod: "path",
    packageSelector: useDef.packageSelector,
    packageId: useDef.packageSelector,
    declaredExecutablePath: useDef.executableName,
    executableName: useDef.executableName,
    resolvedExecutablePath: "",
    cpathList: dirs.includeDirs,
    libraryPathList: dirs.libDirs,
    pkgConfigSearchList: dirs.pkgConfigDirs,
    cmakePrefixList: dirs.cmakePrefixDirs,
    adapterStrength: asWeak,
    cachePortability: cpLocalOnly)
  refreshProfileIdentity(result)

proc environmentPrefixIgnoredNote(useDef: InterfaceToolUse): string =
  ## Appended to a `--target` refusal of a library whose environment arm's
  ## variable is set: that prefix is the build host's and is never used for
  ## a target (Package-Model.md §"Environment-provided library prefixes").
  for arm in useDef.environmentPrefixProvisioning:
    if getEnv(arm.variable).len > 0:
      return " (" & arm.variable & " is set, but an environment prefix is " &
        "the build host's library and is never used for --target.)"
  ""

proc elfMachineIsHost(path: string): tuple[elf: bool, host: bool,
                                            machine: int] =
  ## Whether `path` is an ELF object for the build host. A non-ELF file (a
  ## macOS dylib, a static archive) is not judged here: `elf` is false.
  var f: File
  if not open(f, path, fmRead):
    return (false, false, 0)
  defer: close(f)
  var head: array[20, byte]
  if readBytes(f, head, 0, head.len) < head.len or head[0] != 0x7f'u8 or
      head[1] != byte('E') or head[2] != byte('L') or head[3] != byte('F'):
    return (false, false, 0)
  let machine = int(head[18]) or (int(head[19]) shl 8)
  let expected =
    case hostCpuToken()
    of "x86_64": 62
    of "aarch64": 183
    of "arm": 40
    of "i386": 3
    else: -1
  (true, expected < 0 or machine == expected, machine)

proc resolveEnvironmentPrefixTool*(useDef: InterfaceToolUse):
    PathOnlyToolProfile  ## Defined below.

proc environmentPrefixSignature(useDef: InterfaceToolUse): string =
  ## What a cache of the resolved identity must key on for a use with an
  ## `environmentPrefix` arm: under `--target` the arm is not taken, so the
  ## target is the answer; otherwise the realization identity (prefix and the
  ## hash of every declared file) or, when the prefix would be refused, the
  ## refusal -- so a repaired prefix is a different key and the cache never
  ## hides a refusal.
  let triple = activeTargetTripleTag()
  if triple.len > 0:
    return "ignored-under-target\x1f" & triple
  try:
    result = "realized\x1f" & resolveEnvironmentPrefixTool(useDef).lockIdentity
  except CatchableError as e:
    result = "refused\x1f" & e.msg

proc resolveEnvironmentPrefixTool*(useDef: InterfaceToolUse):
    PathOnlyToolProfile =
  ## Package-Model.md §"Environment-provided library prefixes" (approved by
  ## Zahary Karadjov, 2026-11-02): the path-mode realization of a library
  ## from the prefix its arm's variable names. The variable is read here, at
  ## tool resolution -- never while a recipe is evaluated, where a value
  ## would be snapshotted with the provider. Every declared library and
  ## header must exist under the prefix, every ELF library must be the build
  ## host's, and the BLAKE3 of each is folded into the realization identity,
  ## recomputed at every resolution: a changed `libsqlite3.so` under an
  ## unchanged prefix is a different identity. Consuming actions stay
  ## monitored; this adds identity, it never replaces observation.
  ## Refusals name the variable or the file, before any action runs.
  let arm = useDef.environmentPrefixProvisioning[0]
  let who = "'" & useDef.packageSelector & "'"
  let prefix = getEnv(arm.variable)
  if prefix.len == 0:
    raise newException(OSError, "tool-resolution failed: " & who &
      " is realized in path mode from the prefix " & arm.variable &
      " names, and " & arm.variable & " is not set. Set it to the " &
      "library's installed prefix, or use --tool-provisioning=nix " &
      "(Package-Model.md, \"Environment-provided library prefixes\").")
  if not dirExists(prefix):
    raise newException(OSError, "tool-resolution failed: " & who & ": " &
      arm.variable & "=" & prefix & " is not a directory")
  var libDirs: seq[string]
  var identity = "environment-prefix:" & arm.variable & "=" & prefix
  for name in arm.libraries:
    var found = ""
    var foundRank = high(int)
    for libDir in [prefix / "lib", prefix / "lib64"]:
      if not dirExists(libDir):
        continue
      for kind, entry in walkDir(libDir):
        if kind notin {pcFile, pcLinkToFile}:
          continue
        let base = extractFilename(entry)
        # The file the linker would take for `-l<name>`: a shared library
        # before a static archive, the unversioned name before a versioned
        # one, then the shorter name.
        let rank =
          if base == name & ".so": 0
          elif base.startsWith(name & ".so."): 1
          elif base == name & ".dylib": 2
          elif base.startsWith(name & ".") and base.endsWith(".dylib"): 3
          elif base == name & ".a": 4
          else: -1
        if rank < 0:
          continue
        if found.len == 0 or rank < foundRank or
            (rank == foundRank and base.len < extractFilename(found).len):
          found = entry
          foundRank = rank
      if found.len > 0:
        if libDir notin libDirs:
          libDirs.add(libDir)
        break
    if found.len == 0:
      raise newException(OSError, "tool-resolution failed: " & who & ": " &
        arm.variable & "=" & prefix & " holds no " & name &
        " (looked for lib/ and lib64/ " & name & ".so*, .dylib, .a)")
    # Through any symlink to the real file, which is what is hashed and
    # judged (`expandFilename` also accepts a regular file; `expandSymlink`
    # does not).
    let target = expandFilename(found)
    let check = elfMachineIsHost(target)
    if check.elf and not check.host:
      raise newException(OSError, "tool-resolution failed: " & who & ": " &
        target & " (from " & arm.variable & ") is an ELF object for " &
        "machine " & $check.machine & ", not this build host (" &
        hostCpuToken() & "); a library for another architecture is never " &
        "linked into a native build")
    identity.add(";" & name & "=" & resolvedExecutableContentDigest(target))
  var includeDirs: seq[string]
  for header in arm.headers:
    let path = prefix / "include" / header
    if not fileExists(path):
      raise newException(OSError, "tool-resolution failed: " & who & ": " &
        arm.variable & "=" & prefix & " holds no include/" & header)
    if (prefix / "include") notin includeDirs:
      includeDirs.add(prefix / "include")
    identity.add(";" & header & "=" & resolvedExecutableContentDigest(path))
  var pkgConfigDirs: seq[string]
  for libDir in libDirs:
    if dirExists(libDir / "pkgconfig"):
      pkgConfigDirs.add(libDir / "pkgconfig")
  result = PathOnlyToolProfile(
    installMethod: "environment-prefix",
    packageSelector: useDef.packageSelector,
    packageId: useDef.packageSelector,
    declaredExecutablePath: useDef.executableName,
    executableName: useDef.executableName,
    resolvedExecutablePath: "",
    lockIdentity: identity,
    cpathList: includeDirs,
    libraryPathList: libDirs,
    pkgConfigSearchList: pkgConfigDirs,
    cmakePrefixList: @[prefix],
    adapterStrength: asWeak,
    cachePortability: cpLocalOnly)
  refreshProfileIdentity(result)

type
  ToolFallbackNotice* = object
    ## One fallback a provisioning mode took for one tool: the mode's own arm
    ## did not realize it, and another arm did. The operator's decision of
    ## 2026-11-17 (reprobuild-pm issue
    ## 2026-11-12-per-mode-fallback-semantics-disagree) requires every
    ## remaining fallback to be logged by name, and the profile to record the
    ## arm that actually realized the tool. The last three fields are copied
    ## from that profile, so the log line and the profile cannot disagree.
    packageSelector*: string
    mode*: string
      ## The ``--tool-provisioning`` spelling of the mode that fell back.
    fallback*: string
      ## The fallback's stable name (the ``ToolFallback*`` constants).
    installMethod*: string
    adapterStrength*: AdapterStrength
    cachePortability*: CachePortability
    reason*: string
      ## Why the arm that realized it was taken, when the fallback's name
      ## does not say it all: for ``ToolFallbackOverride``, the override and
      ## where it was written. Empty for the other fallbacks.

const
  ToolFallbackOverride* = "per-tool-override"
    ## Any mode: a per-tool provisioning override selected another mode for
    ## this tool than the invocation's, and that mode's arm realized it.
    ## Every such tool is logged by name, like the other fallbacks. Logged
    ## only when the overridden mode differs from the invocation's: an
    ## override that names the invocation's own mode realizes the tool by
    ## that mode's own arm, which is no fallback.
  ToolFallbackNixArchiveOnly* = "nix-mode-archive-only"
    ## ``tpmNix``: the catalog declares no ``nixPackage`` arm, and the host
    ## archive realizes the tool (``nixModeTakesTarballArm``).
  ToolFallbackNixRangeToArchive* = "nix-range-refusal-to-archive"
    ## ``tpmNix``: the pinned Nix version is outside the ``uses:`` range, and
    ## an archive inside it realizes the tool
    ## (``nixRangeRefusalFallsBackToTarball``; CLI/build.md §Notes, 35(b)).
  ToolFallbackTarballToSource* = "tarball-mode-no-host-archive-to-source-recipe"
    ## ``tpmTarball``: no archive for this host, so the package's source
    ## recipe realizes it (Dependency-Provisioning-In-Build-Graph.md §4.3).
  ToolFallbackSourceToStdlib* = "from-source-no-recipe-to-stdlib-arm"
    ## ``tpmFromSource``: no sibling recipe, so the package's own
    ## nix/scoop/tarball arm realizes it (DSL-port M9.R.9).
  ToolFallbackSourceCycleToStdlib* = "from-source-cycle-break-to-stdlib-arm"
    ## ``tpmFromSource``: the tool closes an auto-recurse cycle, so its
    ## nix/scoop/tarball arm realizes it (DSL-port M9.R.10a).

var toolFallbackNoticesSeen {.threadvar.}: seq[ToolFallbackNotice]

proc formatToolFallbackNotice*(notice: ToolFallbackNotice): string =
  ## The stderr line for ``notice``: the fallback's name first, then the arm
  ## and the strength class the realization actually has.
  "repro tools: fallback " & notice.fallback & ": \"" &
    notice.packageSelector & "\" under --tool-provisioning=" & notice.mode &
    " was realized by its " & notice.installMethod & " arm (adapterStrength=" &
    (if notice.adapterStrength == asStrong: "strong" else: "weak") &
    ", cachePortability=" &
    (if notice.cachePortability == cpPortable: "portable" else: "local-only") &
    (if notice.reason.len > 0: "; " & notice.reason else: "") &
    ")"

proc toolFallbackNotices*(): seq[ToolFallbackNotice] =
  ## The fallbacks this thread has logged, in order, each once. Exposed for
  ## callers that report a build's provenance and for tests.
  toolFallbackNoticesSeen

proc clearToolFallbackNotices*() =
  ## Forget the logged fallbacks, so the next one is logged again.
  toolFallbackNoticesSeen.setLen(0)

proc noteToolFallback(useDef: InterfaceToolUse; mode, fallback: string;
                      profile: PathOnlyToolProfile; reason = "") =
  ## Log ``fallback`` by name on stderr and remember it. Tool profiles are
  ## resolved more than once per build (the batch, the per-tool retry, the
  ## dev environment), so an identical notice is logged once per thread; a
  ## different arm for the same tool is a different notice.
  let notice = ToolFallbackNotice(packageSelector: useDef.packageSelector,
    mode: mode, fallback: fallback, installMethod: profile.installMethod,
    adapterStrength: profile.adapterStrength,
    cachePortability: profile.cachePortability, reason: reason)
  if notice in toolFallbackNoticesSeen:
    return
  toolFallbackNoticesSeen.add(notice)
  try:
    stderr.writeLine(formatToolFallbackNotice(notice))
  except IOError:
    # A closed stderr must not fail a resolution that succeeded; the notice
    # is still recorded, and the profile carries the arm either way.
    discard

proc pathModeAbsentRefusal(useDef: InterfaceToolUse; found: string): string =
  ## The path-mode refusal for a tool ``$PATH`` does not answer for:
  ## ``found`` is the PATH resolver's own diagnostic, which names the tool
  ## and says it was not found, and the remedy follows it.
  found & ". " & pathModeRemedy(useDef)

# ---------------------------------------------------------------------------
# Per-tool provisioning overrides.
#
# This layer knows only the OUTCOME of override resolution: for each ``uses:``
# entry, the mode it is realized under and where the override that chose it
# was written. Which overrides exist, and their precedence, is the one
# resolver's (``repro_dev_env_engine.resolveToolUseProvisioning``);
# that module sits above this one, so it hands the outcome down as a
# ``ToolModeSelections`` table rather than being called from here.
# ---------------------------------------------------------------------------

type
  ToolModeSelection* = object
    ## The mode one ``uses:`` entry is realized under, when a per-tool
    ## override chose it. An entry with no selection is realized under the
    ## invocation's mode, exactly as before overrides existed.
    mode*: ToolProvisioningMode
    overriddenBy*: string
      ## ``flag``, ``env`` or ``config:<path>``.
    location*: string
      ## Where the override is written, for diagnostics: the flag as
      ## spelled, the variable's name, or ``<file>:<line>``.

  ToolModeSelections* = Table[string, ToolModeSelection]
    ## Keyed by the ``uses:`` entry's package selector.

  ToolProvisioningNoArm* = object of ValueError
    ## A per-tool override named a mode for which the package declares no
    ## arm on this host, so nothing can realize it. Raised before any
    ## tool is realized, so no provisioning edge runs. The fields repeat what
    ## the message says, for callers that report it structurally
    ## (``repro tool realize`` exits 3 on it).
    packageSelector*: string
    mode*: string
    platform*: string
    overriddenBy*: string
    location*: string
    declaredModes*: seq[string]

proc provisioningModeName*(mode: ToolProvisioningMode): string =
  ## ``mode`` in its ``--tool-provisioning`` spelling; ``unspecified`` for
  ## ``tpmUnspecified``.
  case mode
  of tpmPathOnly: "path"
  of tpmNix: "nix"
  of tpmTarball: "tarball"
  of tpmScoop: "scoop"
  of tpmFromSource: "from-source"
  of tpmUnspecified: "unspecified"

proc useDeclaresProvisioningArm*(useDef: InterfaceToolUse;
                                 mode: ToolProvisioningMode): bool =
  ## Whether ``useDef``'s package declares an arm for ``mode`` on this host:
  ## the arm an override to ``mode`` would be realized by, with no
  ## fall-through: an override is exact. Decided from the
  ## declaration alone -- nothing is fetched, built or looked up on PATH --
  ## so it can run before any action:
  ##
  ## * ``path``: the package names an executable PATH can answer for, or
  ##   declares an environment-prefix arm (path mode's realization of a
  ##   library). A library selected for its headers has no PATH arm.
  ## * ``nix``: a ``nixPackage`` arm, on a host Nix realizes for.
  ## * ``tarball``: an archive whose (cpu, os) applies to this host.
  ## * ``scoop``: a Scoop arm, on Windows.
  ## * ``from-source``: a source recipe the from-source resolver finds.
  case mode
  of tpmPathOnly:
    useDef.environmentPrefixProvisioning.len > 0 or
      (useDef.executableName.len > 0 and not selectsLibraryOutputs(useDef))
  of tpmNix:
    useDef.nixProvisioning.len > 0 and
      nixServesTarget(hostRealizationTarget())
  of tpmTarball:
    hasHostTarballProvisioning(useDef)
  of tpmScoop:
    defined(windows) and useDef.scoopProvisioning.len > 0
  of tpmFromSource:
    # ``m9r14fResolveRecipeDir`` always answers a directory (its last
    # resort is the conventional path, whether or not a recipe is there),
    # so the arm exists only when that directory holds a recipe.
    useDef.executableName.len > 0 and
      fileExists(extendedPath(m9r14fResolveRecipeDir(useDef,
        fromSourceRecipeRoot()) / "repro.nim"))
  of tpmUnspecified:
    false

proc declaredProvisioningModes*(useDef: InterfaceToolUse): seq[string] =
  ## The modes, in ``--tool-provisioning`` spelling, for which ``useDef``'s
  ## package declares an arm on this host (``useDeclaresProvisioningArm``).
  for mode in [tpmPathOnly, tpmNix, tpmTarball, tpmScoop, tpmFromSource]:
    if useDeclaresProvisioningArm(useDef, mode):
      result.add(provisioningModeName(mode))

proc hostPlatformName*(): string =
  ## This host as the ``<cpu>-<os>`` pair the arm selection matches.
  hostCpuToken() & "-" & hostOsToken()

proc noArmForOverride*(useDef: InterfaceToolUse;
                       selection: ToolModeSelection): ref ToolProvisioningNoArm =
  ## The refusal for an override to a mode ``useDef`` has no arm for: it
  ## names the package, the mode, the host platform, the override's source
  ## and the modes the package does declare an arm for here.
  let declared = declaredProvisioningModes(useDef)
  let modeName = provisioningModeName(selection.mode)
  result = newException(ToolProvisioningNoArm,
    "tool provisioning override refused: package \"" &
      useDef.packageSelector & "\" has no " & modeName & " arm on " &
      hostPlatformName() & ", so the override " &
      (if selection.location.len > 0: selection.location
       else: selection.overriddenBy) &
      " cannot be realized (an override never falls through to another " &
      "mode). It declares an arm here for: " &
      (if declared.len > 0: declared.join(", ") else: "no mode") & ".")
  result.packageSelector = useDef.packageSelector
  result.mode = modeName
  result.platform = hostPlatformName()
  result.overriddenBy = selection.overriddenBy
  result.location = selection.location
  result.declaredModes = declared

proc requireOverriddenArms*(uses: openArray[InterfaceToolUse];
                            selections: ToolModeSelections) =
  ## Refuse, before anything is realized, every override whose package has
  ## no arm for the overridden mode on this host. Checked for all the
  ## uses first so a build never realizes one tool and then refuses another.
  for useDef in uses:
    if useDef.packageSelector.len == 0 or
        not selections.hasKey(useDef.packageSelector):
      continue
    let selection = selections[useDef.packageSelector]
    if not useDeclaresProvisioningArm(useDef, selection.mode):
      raise noArmForOverride(useDef, selection)

proc overrideRealizationRefusal(useDef: InterfaceToolUse; mode: string;
                                detail: string): string =
  ## The refusal for an overridden tool its own arm could not realize where
  ## the invocation mode would have fallen through: an override is exact, and
  ## a failed realization of an overridden tool fails.
  "tool-resolution failed: \"" & useDef.packageSelector & "\" is " &
    "overridden to --tool-provisioning=" & mode & ", which realizes it only " &
    "by its " & mode & " arm and never falls through to another mode: " &
    detail

proc toolProfileFor(useDef: InterfaceToolUse; mode: ToolProvisioningMode;
                    pathValue, storeRoot: string;
                    producerExecutableSelectors:
                      Table[string, ProducerExecutableDirs] =
                        initTable[string, ProducerExecutableDirs]();
                    producerAuxSelectors: Table[string, ProducerAuxDirs] =
                      initTable[string, ProducerAuxDirs]();
                    pathLookup: SidecarPathLookup = nil;
                    exact = false):
    PathOnlyToolProfile =
  ## ``exact``: ``mode`` was chosen by a per-tool override, so the tool is
  ## realized only by its package's arm for ``mode`` and every fall-through
  ## below is refused instead of taken. Those fall-throughs still apply to
  ## tools that are not overridden.
  # Selection step 1 (Provisioning-Contributions.md §"Profile Package
  # References"): a package whose declared ``platforms:`` exclude the
  # platform the use is realized for is refused by reason before ANY
  # realization is consulted -- a producer binding, PATH and every mode's
  # records alike -- so a same-named executable is never taken for a package
  # declared not to exist there (Package-Model.md §"GAP: a package cannot
  # declare the platforms it exists on"). ``refuseUnavailableForUse`` picks
  # that platform: the build host for a tool, the ``--target`` platform for
  # a cross build's target-side dependency.
  refuseUnavailableForUse(useDef, hostRealizationTarget())
  if useDef.packageSelector.len > 0 and
      producerExecutableSelectors.hasKey(useDef.packageSelector):
    let producerPath =
      producerExecutableSelectors[useDef.packageSelector].binDirs.
        join($PathSep)
    return resolvePathOnlyTool(useDef, producerPath, pathLookup,
      hostPath = false)
  # SC-3: a selector materialized as a library-channel producer is consumed
  # through the aux channels, not PATH — skip path-mode executable resolution
  # for it and hand back a profile carrying the producer's realized library
  # dirs on the aux-channel fields.
  if useDef.packageSelector.len > 0 and
      producerAuxSelectors.hasKey(useDef.packageSelector):
    return mkAuxChannelProducerProfile(useDef,
      producerAuxSelectors[useDef.packageSelector])
  case mode
  of tpmPathOnly:
    # Path mode is strictly PATH-only (operator decision of 2026-11-17 on
    # reprobuild-pm issue 2026-11-12-per-mode-fallback-semantics-disagree,
    # option (b)): a tool absent from ``$PATH``, or present but outside its
    # declared range, fails resolution with a refusal that names the remedy
    # (``pathModeRemedy``). It is never realized from a sibling's native
    # mirror, an archive or the pinned Nix channel, because that would change
    # both what runs and its strength class while the mode still reads as
    # the weak bootstrap mode. The arms that remain are not fall-backs: the
    # cross build's target-side libraries below, which never come from PATH,
    # and the environment-prefix arm, which is path mode's own realization
    # of a library.
    # ReproOS-Add-On-Mode A15: a library a cross build's output links
    # (`buildDeps:` / `runtimeDeps:`) comes from the sibling source
    # recipe's build FOR THE TARGET when that build exists -- the
    # target-keyed install mirror -- ahead of whatever PATH holds, which
    # can only be a host build. A tool (`nativeBuildDeps:`) comes from PATH
    # only. Nothing here builds a sibling: the sibling is realized by its
    # own `repro build` (path mode never auto-recurses).
    # The DSL's own constants: `buildDeps:` / `uses:` are emitted as
    # `DepKindTarget` ("target"), never "build".
    let libraryDep = useDef.depKind in [DepKindTarget, DepKindRuntime]
    let crossTriple = activeTargetTripleTag()
    if libraryDep and crossTriple.len > 0:
      let sibling = tryResolveFromSourceTool(useDef)
      case sibling.kind
      of rrResolved:
        return sibling.profile
      of rrNeedsBuild:
        # A sibling recipe exists but has no (verified) build for the
        # target. PATH can only hold a host build, which a cross build must
        # not link: refuse by name rather than fall through to it.
        raise newException(OSError, "'" & useDef.packageSelector &
          "' (" & useDef.depKind & " dependency) has no build for --target '" &
          crossTriple & "': build its sibling recipe " & sibling.recipeDir &
          " with `repro build --target=" & crossTriple & "` first. A host " &
          "build from PATH is not used for a cross build's link inputs." &
          environmentPrefixIgnoredNote(useDef))
      of rrSiblingMissing:
        # No source recipe to build it for the target. PATH, the tarball
        # arm and the nix arm all realize it for the BUILD HOST (the tool
        # profile selects arms by the host's cpu/os), so each would hand a
        # cross build host objects to link (CLI/build.md §"Cross Targets:
        # `--target`": a `buildDeps:` library of a cross build is found
        # through a sibling's target-keyed mirror, never through an arm
        # selected for the host). Refuse by name.
        raise newException(OSError, "'" & useDef.packageSelector &
          "' (" & useDef.depKind & " dependency) cannot be realized for " &
          "--target '" & crossTriple & "': it has no source recipe at " &
          sibling.attemptedRecipeManifest & ", and PATH, the tarball arm " &
          "and the nix arm realize it for the build host only. Add a " &
          "source recipe that builds it for the target, or move it to " &
          "`nativeBuildDeps:` if it is a tool that runs on the build host." &
          environmentPrefixIgnoredNote(useDef))
    if useDef.environmentPrefixProvisioning.len > 0:
      # The environment arm is the path-mode realization of a library
      # (Package-Model.md §"Environment-provided library prefixes"). It is
      # never reached under --target: the branch above has answered.
      return resolveEnvironmentPrefixTool(useDef)
    if selectsLibraryOutputs(useDef):
      # Selected for its headers and libraries: an executable of the same
      # name on PATH is not a realization of it (the CLI ``zstd`` has no
      # ``zstd.h``), so PATH is not consulted, and path mode's realization of
      # a library is the environment-prefix arm above. Without one it is
      # refused by name.
      raise newException(OSError, "tool-resolution failed: '" &
        useDef.packageSelector & "' requested by uses \"" &
        useDef.rawConstraint & "\" selects a library (its arms anchor on " &
        "headers or libraries), and --tool-provisioning=path has no " &
        "realization for it: an executable named " & useDef.executableName &
        " on PATH does not supply them. Declare an environmentPrefix arm " &
        "for it. " & pathModeRemedy(useDef) &
        environmentPrefixIgnoredNote(useDef))
    try:
      result = resolvePathOnlyTool(useDef, pathValue, pathLookup)
    except UsesVersionOutOfRange:
      # Refused for its version: ``pathToolVersionRangeRefusal`` already
      # names the selector, the range, the executable, the version it
      # reports and the remedy. It is final, like an absent tool.
      raise
    except UnwrappedNixCompilerOnPath:
      # Refused as an unwrapped Nix compiler: the refusal already names the
      # executable, its store entry and the remedy. Final, likewise.
      raise
    except UnusableCCompilerOnPath:
      # Refused as a compiler that cannot compile the conventions' command
      # line: the refusal names the executable, the version it reports, the
      # compiler's own failure and the remedy. Final, likewise.
      raise
    except OSError as absent:
      raise newException(OSError, pathModeAbsentRefusal(useDef, absent.msg))
  of tpmNix:
    if exact and not useDeclaresProvisioningArm(useDef, tpmNix):
      raise noArmForOverride(useDef, ToolModeSelection(mode: tpmNix,
        overriddenBy: "override"))
    if nixModeTakesTarballArm(useDef):
      # The catalog declares no ``nixPackage`` arm for this tool (zig ships
      # static release archives and nothing else is pinned), so the archive
      # is its realization in every mode that provisions.
      result = resolveTarballTool(useDef, storeRoot)
      noteToolFallback(useDef, "nix", ToolFallbackNixArchiveOnly, result)
      return
    try:
      let rangeRefusal = nixSelectionRangeRefusal(useDef)
      if rangeRefusal.len > 0:
        raise newException(UsesVersionOutOfRange, rangeRefusal)
      result = resolveNixTool(useDef, storeRoot)
    except UsesVersionOutOfRange as refusal:
      # nixpkgs builds a version the recipe's range refuses. An archive the
      # catalog pins inside the range is the realization the refusal names
      # (``nixRangeRefusalFallsBackToTarball``); with none, it stands. An
      # overridden tool never takes that archive: the refusal stands.
      if exact or not nixRangeRefusalFallsBackToTarball(useDef):
        raise
      try:
        result = resolveTarballTool(useDef, storeRoot)
      except TarballHostLoaderMissing as missing:
        # A generic-Linux archive this host cannot run (NixOS: no
        # `/lib64/ld-linux-*`) is no realization either; the refusal is
        # still the answer, with the reason the archive was not taken.
        raise newException(UsesVersionOutOfRange, refusal.msg &
          ". The in-range archive cannot run on this host: " & missing.msg)
      noteToolFallback(useDef, "nix", ToolFallbackNixRangeToArchive, result)
  of tpmTarball:
    if exact and not hasHostTarballProvisioning(useDef):
      # An overridden tool is never realized by its source recipe in place
      # of the archive the override asked for.
      raise noArmForOverride(useDef, ToolModeSelection(mode: tpmTarball,
        overriddenBy: "override"))
    if not tarballModeFallsThroughToFromSource(useDef):
      # A host tarball is the realization and is never bypassed: its own
      # failure is the result (Dependency-Provisioning-In-Build-Graph.md 4.3).
      result = resolveTarballTool(useDef, storeRoot)
    else:
      # The Linux C toolchain is out of tarball mode's scope (§4.3, "Not the
      # Linux C toolchain"). `repro build` refuses where it decides the
      # fall-through; this is the same refusal for every other caller --
      # dev-env activation, which never builds recipes, would otherwise
      # tell the operator to `repro build` the gcc recipe and walk into
      # the cycle.
      let scopeRefusal = tarballModeHostToolchainRefusal(useDef)
      if scopeRefusal.len > 0:
        raise newException(OSError, scopeRefusal)
      result = resolveTarballModeFromSource(useDef)
      noteToolFallback(useDef, "tarball", ToolFallbackTarballToSource, result)
  of tpmScoop:
    result = resolveScoopTool(useDef, storeRoot)
  of tpmFromSource:
    # M9.Q: principled from-source provisioning. The resolver maps the
    # tool's ``executableName`` to a sibling recipe at
    # ``recipes/packages/source/<name>/`` and threads the artefact dir
    # into ``pathSearchList``.
    #
    # DSL-port M9.R.9 Part 2 — stdlib fall-through. When no sibling
    # source recipe exists, fall back to whatever provisioning channels
    # the ``useDef`` carries from the stdlib ``package <name>:`` block.
    # Order on each host: nix on Nix-capable hosts (Linux / macOS); then
    # scoop on Windows; then tarball anywhere. This makes
    # ``tpmFromSource`` pragmatic — "from-source for things we have
    # source recipes for; fall back to whatever the stdlib package
    # declares for things we don't" — so recipes that depend on tools
    # like python3 (no source recipe yet) still build under
    # ``--tool-provisioning=from-source``. The dispatcher upstream
    # handles the ``rrNeedsBuild`` outcome via recursive sub-build
    # before reaching this entry point, so we never observe it here
    # in the normal path (and surface a clean OSError if we do, with
    # the M9.Q operator hint preserved).
    #
    # DSL-port M9.R.10a — cycle-break override. Completed source mirrors
    # take precedence, including for bootstrap tools. If no completed
    # mirror exists, the auto-recurse dispatcher marks the closing-edge
    # tool of a recursion cycle in ``fromSourceCycleBrokenTools`` and
    # falls through to stdlib provisioning HERE instead of raising a
    # cycle diagnostic. When the stdlib has NO provisioning the cycle is
    # genuinely unrecoverable and we surface the original diagnostic.
    let outcome = tryResolveFromSourceTool(useDef)
    if outcome.kind == rrResolved:
      result = outcome.profile
      return
    if exact and outcome.kind == rrSiblingMissing:
      # Neither the stdlib fall-through nor the cycle break realizes an
      # overridden tool from another arm.
      raise noArmForOverride(useDef, ToolModeSelection(mode: tpmFromSource,
        overriddenBy: "override"))
    if exact and useDef.executableName.len > 0 and
        useDef.executableName in fromSourceCycleBrokenTools:
      raise newException(OSError, overrideRealizationRefusal(useDef,
        "from-source", "it closes a from-source auto-recurse cycle, which " &
        "an overridden tool may not break through its nix, scoop or " &
        "tarball arm. Break the cycle in the recipes, or override another " &
        "tool of the cycle instead."))
    if useDef.executableName.len > 0 and
        useDef.executableName in fromSourceCycleBrokenTools:
      var fallProfile: PathOnlyToolProfile
      if tryResolveStdlibProvisioning(useDef, storeRoot, fallProfile):
        result = fallProfile
        noteToolFallback(useDef, "from-source",
          ToolFallbackSourceCycleToStdlib, result)
        return
      raise newException(OSError,
        "tool-resolution failed: --tool-provisioning=from-source " &
        "auto-recurse detected a cycle for \"" & useDef.executableName &
        "\" (package \"" & useDef.packageSelector & "\") and attempted " &
        "the stdlib fall-through, but no provisioning channel " &
        "(nix / scoop / tarball) is declared on the tool use. Declare a " &
        "provisioning block in the stdlib package definition for \"" &
        useDef.executableName & "\" OR break the cycle by editing one " &
        "of the recipes' nativeBuildDeps lists.")
    case outcome.kind
    of rrResolved:
      result = outcome.profile
    of rrNeedsBuild:
      if absolutePath(outcome.recipeDir) in fromSourceDryRunPlannedRecipes:
        result = dryRunPlannedFromSourceProfile(useDef, outcome.recipeDir,
          outcome.expectedArtifact)
        return
      raise newException(OSError,
        "tool-resolution failed: --tool-provisioning=from-source requested " &
        "for \"" & outcome.toolName & "\" but its sibling recipe at " &
        outcome.recipeDir &
        " has not produced an artefact at " & outcome.expectedArtifact &
        " (or .exe). Build the recipe first: `repro build " &
        outcome.recipeDir & " --no-runquota` (M9.R.9 auto-recurse " &
        "did not pre-build it — recursion may be guarded against a cycle).")
    of rrSiblingMissing:
      var fallProfile: PathOnlyToolProfile
      if tryResolveStdlibProvisioning(useDef, storeRoot, fallProfile):
        result = fallProfile
        noteToolFallback(useDef, "from-source", ToolFallbackSourceToStdlib,
          result)
      else:
        raise newException(OSError,
          "tool-resolution failed: --tool-provisioning=from-source requested " &
          "for \"" & outcome.missingToolName & "\" (package \"" &
          useDef.packageSelector & "\") but no sibling recipe at " &
          outcome.attemptedRecipeManifest &
          " and no stdlib provisioning channel (nix / scoop / tarball) " &
          "declared on the tool use. Either add a recipe at " &
          "recipes/packages/source/" & outcome.missingToolName &
          "/ or declare a provisioning block in the stdlib package " &
          "definition.")
  else:
    raise newException(ValueError, "tool provisioning mode is not resolved")

proc actionIdentityFor(useDef: InterfaceToolUse;
                       profile: PathOnlyToolProfile): ToolActionIdentity =
  result = ToolActionIdentity(
    providerEntrypointId: useDef.packageSelector & "." &
      useDef.executableName & "." & profile.installMethod,
    installMethod: profile.installMethod,
    packageSelector: useDef.packageSelector,
    packageId: profile.packageId,
    nixSelector: profile.nixSelector,
    tarballUrl: profile.tarballUrl,
    tarballMirrors: profile.tarballMirrors,
    tarballSelectedUrl: profile.tarballSelectedUrl,
    tarballSha256: profile.tarballSha256,
    archiveType: profile.archiveType,
    stripComponents: profile.stripComponents,
    declaredExecutablePath: profile.declaredExecutablePath,
    nixExpressionFile: profile.nixExpressionFile,
    realizedStorePaths: profile.realizedStorePaths,
    selectedStorePath: profile.selectedStorePath,
    lockIdentity: profile.lockIdentity,
    realizationBoundary: profile.realizationBoundary,
    executableName: useDef.executableName,
    subcommand: profile.installMethod,
    pathSearchList: profile.pathSearchList,
    resolvedExecutablePath: profile.resolvedExecutablePath,
    # The action identity keys a second, parallel structure. Carrying the
    # profile's content digest through is what stops ``actionFingerprint``
    # from being blind to the tool's bytes once ``pathSearchList`` left
    # the payload.
    resolvedExecutableDigest: profile.resolvedExecutableDigest,
    provisioningReceipt: profile.provisioningReceipt,
    exportedExecutables: profile.exportedExecutables,
    probes: profile.probes,
    adapterStrength: profile.adapterStrength,
    cachePortability: profile.cachePortability,
    practicalHardening: profile.practicalHardening,
    scoopBucket: profile.scoopBucket,
    scoopApp: profile.scoopApp,
    scoopPinnedVersion: profile.scoopPinnedVersion,
    scoopPreferredVersion: profile.scoopPreferredVersion,
    scoopResolvedVersion: profile.scoopResolvedVersion,
    scoopManifestChecksum: profile.scoopManifestChecksum,
    scoopExecutionProfileChecksum: profile.scoopExecutionProfileChecksum,
    scoopRoot: profile.scoopRoot,
    scoopJunctionTarget: profile.scoopJunctionTarget,
    # M9.R.14e.1 — carry the from-source resolver's search-path channels
    # through to the per-action identity so the CLI's tool-identity
    # resolver projection can hand them to the engine at action-launch
    # time. Inert for non-from-source profiles (they leave the seqs
    # empty).
    pkgConfigSearchList: profile.pkgConfigSearchList,
    cmakePrefixList: profile.cmakePrefixList,
    cpathList: profile.cpathList,
    libraryPathList: profile.libraryPathList)
  result.actionFingerprint = actionFingerprintFor(result)

proc resetSourceSearchPaths(profile: var PathOnlyToolProfile) =
  if profile.installMethod != "from-source":
    return
  # The probe's directory walk is advisory. Consumption must use only the
  # current, resolved closure, not partial mirrors or historical providers.
  profile.pathSearchList = @[parentDir(profile.resolvedExecutablePath)]
  profile.realizedStorePaths = @[profile.selectedStorePath]
  profile.pkgConfigSearchList = @[]
  profile.cmakePrefixList = @[]
  profile.cpathList = @[]
  profile.libraryPathList = @[]
  populateFromSourceSearchPathsLocal(profile, profile.selectedStorePath)
  refreshProfileIdentity(profile)

proc resolveSourceDependencyClosure(profile: var PathOnlyToolProfile;
                                    rootUse: InterfaceToolUse;
                                    storeRoot: string) =
  if profile.installMethod == "path" or profile.lockIdentity.endsWith(":dry-run"):
    return
  let sourceSelected = profile.installMethod == "from-source"
  let rootRecipe = if sourceSelected: profile.selectedStorePath
                   else: m9r14fResolveRecipeDir(rootUse, fromSourceRecipeRoot())
  if rootRecipe.len == 0 or not fileExists(extendedPath(rootRecipe / "repro.nim")):
    return
  resetSourceSearchPaths(profile)
  var pending = @[(recipeDir: rootRecipe, runtimeOnly: not sourceSelected)]
  var visited = initHashSet[string]()
  var resolvedUses: seq[InterfaceToolUse] = @[]
  var payload: seq[byte] = @[]
  var next = 0
  while next < pending.len:
    let entry = pending[next]
    let recipeDir = absolutePath(entry.recipeDir)
    inc next
    let key = recipeDir & ":" & $entry.runtimeOnly
    if key in visited:
      continue
    visited.incl(key)
    let interfacePath = recipeDir / ".repro/build/repro/project-interface.rbsz"
    if not fileExists(extendedPath(interfacePath)):
      continue
    let artifact = readInterfaceArtifact(interfacePath)
    # Source artifacts retain legacy target/build dependencies as link closure.
    # A selected bootstrap alternative activates only runtime dependencies.
    let uses = if entry.runtimeOnly: artifact.projectInterface.runtimeToolUses
               else: artifact.projectInterface.toolUses
    for useDef in uses:
      if useDef.depKind == DepKindNative:
        continue
      if useDef in resolvedUses:
        continue
      resolvedUses.add(useDef)
      var dependency = toolProfileFor(useDef, tpmFromSource, "", storeRoot)
      resetSourceSearchPaths(dependency)
      profile.mergeSourceDependencyProfile(dependency)
      payload.writeString(digestHex(dependency.profileFingerprint))
      if dependency.installMethod == "from-source":
        pending.add((dependency.selectedStorePath, false))
      else:
        let fallbackRecipe = m9r14fResolveRecipeDir(useDef, fromSourceRecipeRoot())
        if fallbackRecipe.len > 0 and
            fileExists(extendedPath(fallbackRecipe / "repro.nim")):
          pending.add((fallbackRecipe, true))
  if payload.len > 0:
    profile.lockIdentity.add(":closure:" &
      digestHex(blake3DomainDigest(payload, hdActionFingerprint)))
    refreshProfileIdentity(profile)

proc toolBuildIdentity*(artifact: ProjectInterfaceArtifact;
                        mode: ToolProvisioningMode;
                        pathValue = getEnv("PATH");
                        storeRoot = "";
                        producerExecutableSelectors:
                          Table[string, ProducerExecutableDirs] =
                            initTable[string, ProducerExecutableDirs]();
                        producerAuxSelectors: Table[string, ProducerAuxDirs] =
                          initTable[string, ProducerAuxDirs]();
                        pins: openArray[ProvisioningPin] = [];
                        selections: ToolModeSelections =
                          initTable[string, ToolModeSelection]();
                        storeRootFor: proc (mode: ToolProvisioningMode):
                          string {.closure.} = nil):
    PathOnlyBuildIdentity =
  ## ``selections``: the uses a
  ## per-tool override selected another mode for, as the one resolver
  ## (``repro_dev_env_engine``) computed them. Each is realized under its
  ## selected mode, exactly (no fall-through), into the store
  ## ``storeRootFor`` names for that mode (empty, or no ``storeRootFor``:
  ## ``storeRoot``), and its profile records ``kind`` and ``overriddenBy``.
  ## Every override is checked to have an arm on this host BEFORE any tool
  ## is realized (``requireOverriddenArms``). A use with no selection is
  ## resolved under ``mode`` as before. Empty keeps the pre-override
  ## behaviour, byte for byte except for each profile's ``kind``.
  ##
  ## ``pins`` (M7 deliverable 3): the provisioning selections the resolver
  ## (``repro_interface_artifacts/contribution_selection``) made from the
  ## committed lock or an explicit curator policy. They are checked against
  ## this artifact and stamped onto its tool uses by
  ## ``applyProvisioningPins`` (which refuses a pin the artifact does not
  ## carry exactly); each pinned use then provisions ONLY from its pinned
  ## contributor, and the plan's lock identity binds the pinned contribution
  ## fingerprint, so every profile and action fingerprint below moves with
  ## the contribution (deliverable 4). Empty keeps the unpinned behaviour --
  ## a unique eligible contributor, or an ambiguity refusal. A caller that
  ## CACHES the result must bind the pins into its cache key:
  ## ``repro_cli_support``'s tool-identity cache does
  ## (``toolIdentityCacheKey``), and the CLI build path passes the pins
  ## ``buildProvisioningPins`` resolves from the committed lock.
  ##
  ## TRUST BOUNDARY: ``pins`` are trusted. They are checked against the
  ## artifact, but the contribution fingerprint cannot be recomputed here
  ## and the lock is not re-read, so a forged pin with the right record
  ## digest is accepted. Pass only pins ``contribution_selection.pinOf``
  ## produced in this process -- as ``buildProvisioningPins`` does, on every
  ## call; a pin that was persisted, cached or received needs verification
  ## this engine can check first (see ``ProvisioningPin``).
  ##
  ## SC-3: ``producerAuxSelectors`` maps the ``uses:`` selectors that the
  ## cross-repo producer pre-pass materialized as LIBRARY-channel producers
  ## (consumed via the aux channels, not PATH) to their realized aux dirs.
  ## ``toolProfileFor`` returns an aux-channel profile carrying those dirs for
  ## such selectors instead of raising the path-mode "not found in PATH"
  ## diagnostic. Empty by default → byte-identical to pre-SC-3 for every
  ## non-producer build.
  result.projectName = artifact.projectInterface.projectName
  result.interfaceFingerprint = artifact.interfaceFingerprint
  let pathLookup = SidecarPathLookup()
  let uses = applyProvisioningPins(artifact.projectInterface, pins)
  requireOverriddenArms(uses, selections)
  for useDef in uses:
    var profile: PathOnlyToolProfile
    let overridden = useDef.packageSelector.len > 0 and
      selections.hasKey(useDef.packageSelector)
    let selection =
      if overridden: selections[useDef.packageSelector]
      else: ToolModeSelection(mode: mode)
    var toolStoreRoot = storeRoot
    if overridden and not storeRootFor.isNil:
      let chosen = storeRootFor(selection.mode)
      if chosen.len > 0:
        toolStoreRoot = chosen
    # A `nativeBuildDeps:` tool runs on the build host, so under `--target`
    # every sibling mirror it is resolved from -- its own and its recipe's
    # dependency closure -- is the native one, in every mode. `repro
    # build`'s from-source pass builds it natively; a library entry keeps
    # the build's target.
    let mirrorTarget =
      if useDef.depKind == DepKindNative: ""
      else: effectiveInstallMirrorTarget()
    withInstallMirrorTarget(mirrorTarget):
      profile = toolProfileFor(useDef, selection.mode, pathValue,
        toolStoreRoot, producerExecutableSelectors, producerAuxSelectors,
        pathLookup, exact = overridden)
      if selection.mode == tpmFromSource:
        resolveSourceDependencyClosure(profile, useDef, toolStoreRoot)
    profile.kind = provisioningModeName(selection.mode)
    profile.overriddenBy = selection.overriddenBy
    if overridden and selection.mode != mode:
      # A tool realized under an override is logged by name, with
      # the arm that realized it and the override that chose it.
      noteToolFallback(useDef, provisioningModeName(mode),
        ToolFallbackOverride, profile, reason = "per-tool override " &
          (if selection.location.len > 0: selection.location
           else: selection.overriddenBy) & " selected --tool-provisioning=" &
          provisioningModeName(selection.mode))
    result.profiles.add(profile)
    result.actionIdentities.add(actionIdentityFor(useDef, profile))

type
  BootstrapToolGraph* = object
    ## The provisioning edges a command's tool resolution would run, as one
    ## graph (`bootstrapToolGraphEdges`).
    actions*: seq[BuildAction]
      ## Every tool's edges, each edge once.
    receipts*: seq[string]
      ## The receipt each covered tool's realisation writes.

proc bootstrapToolGraphEdges*(artifact: ProjectInterfaceArtifact;
                              mode: ToolProvisioningMode;
                              storeRoot = "";
                              pins: openArray[ProvisioningPin] = [];
                              selections: ToolModeSelections =
                                initTable[string, ToolModeSelection]();
                              storeRootFor: proc (mode: ToolProvisioningMode):
                                string {.closure.} = nil;
                              producerSelectors: openArray[string] = [];
                              workspaceRoot = getCurrentDir()):
    BootstrapToolGraph =
  ## The provisioning edges that resolving `artifact`'s tool uses under
  ## `mode` would run, for a command to run as ONE graph of its own before
  ## it resolves them (campaign M19 deliverable 5, part 5c-i). The arguments
  ## are `toolBuildIdentity`'s, and each use is given the mode and the store
  ## that function gives it, so the receipts are the ones its resolution
  ## then reads (`isCommandGraphReceipt`).
  ##
  ## Covered: a use resolved in Nix mode by its `nixPackage` arm, into a
  ## tool store, with its default outputs; and a use realised by an archive
  ## (tarball mode, unless it falls through to a source build, and Nix mode
  ## when the tool's only arm is an archive). Anything else (Scoop, from
  ## source, path mode, a producer binding, a Nix use with no store or whose
  ## range its arm refuses, a use whose edges cannot be built) is left to
  ## its resolution, which realises it as before and reports any failure
  ## there, with its own diagnostic.
  let uses =
    try: applyProvisioningPins(artifact.projectInterface, pins)
    except CatchableError: return
  var seen = initHashSet[string]()
  for useDef in uses:
    if useDef.packageSelector.len > 0 and
        useDef.packageSelector in producerSelectors:
      continue
    let overridden = useDef.packageSelector.len > 0 and
      selections.hasKey(useDef.packageSelector)
    let useMode =
      if overridden: selections[useDef.packageSelector].mode
      else: mode
    if useMode notin {tpmNix, tpmTarball}:
      continue
    var toolStoreRoot = storeRoot
    if overridden and not storeRootFor.isNil:
      let chosen = storeRootFor(useMode)
      if chosen.len > 0:
        toolStoreRoot = chosen
    # A use overridden to a mode its package has no arm for is refused by
    # its resolution (`requireOverriddenArms`, `toolProfileFor`'s `exact`):
    # nothing is realised for it here either.
    if overridden and
        ((useMode == tpmNix and not useDeclaresProvisioningArm(useDef,
          tpmNix)) or
         (useMode == tpmTarball and not hasHostTarballProvisioning(useDef))):
      continue
    try:
      refuseUnavailableForUse(useDef, hostRealizationTarget())
      # Which realisation `toolProfileFor` runs for this use: an archive
      # (tarball mode, unless it falls through to a source build; Nix mode
      # when the tool's only arm is an archive), or the Nix arm.
      let archive =
        if useMode == tpmTarball:
          not tarballModeFallsThroughToFromSource(useDef)
        else:
          nixModeTakesTarballArm(useDef)
      var edges: ProvisioningEdges
      if archive:
        # `resolveTarballTool`'s store, and its default writer.
        let root =
          if toolStoreRoot.len > 0: absolutePath(toolStoreRoot)
          else: getCurrentDir() / ".repro" / "tool-store"
        edges = tarballProvisioningEdges(useDef, root, "direct", [])
      elif useMode == tpmNix:
        if toolStoreRoot.len == 0 or useDef.nixProvisioning.len == 0 or
            nixSelectionRangeRefusal(useDef).len > 0:
          continue
        edges = nixToolProvisioningEdges(useDef, absolutePath(toolStoreRoot),
          workspaceRoot, allOutputs = false)
      else:
        continue
      for action in edges.actions:
        if action.id notin seen:
          seen.incl(action.id)
          result.actions.add(action)
      if edges.rootReceipt notin result.receipts:
        result.receipts.add(edges.rootReceipt)
    except CatchableError:
      continue

proc nixMaterializationWouldServe(useDef: InterfaceToolUse;
                                  storeRoot, workspaceRoot: string): bool =
  ## Whether `resolveNixTool` would serve `useDef` from its materialization
  ## record, running no process: a plan keyed without a realisation (a
  ## content-locked selector), whose record is there and whose receipt still
  ## names it, binding every output by its NAR hash. The same checks as that
  ## resolver's, read-only: nothing is rooted, and nothing is realised.
  try:
    let plan = nixAcquisitionPlan(useDef)
    let key = nixMaterializationCacheKey(useDef, plan, workspaceRoot)
    if not key.cacheable:
      return false
    let cached = readCachedNixMaterialization(storeRoot, useDef, plan, key)
    if not cached.hit:
      return false
    let receiptText =
      try: readFile(extendedPath(nixToolProvisionReceipt(useDef, storeRoot)))
      except IOError, OSError: ""
    nixReceiptTextNamesProfile(receiptText, cached.profile) and
      nixReceiptBindsEveryOutput(parseNixReceipt(receiptText)) and
      cached.profile.cachePortability == cpPortable
  except CatchableError:
    false

proc bootstrapCompilerGraphEdges*(storeRoot: string;
                                  workspaceRoot = getCurrentDir()):
    BootstrapToolGraph =
  ## The provisioning edges `ensureBootstrapToolchainEnv` would run to
  ## realise the compilers that compile the recipe, for a command to run as
  ## a bootstrap graph of their own before it calls that proc (campaign M19
  ## deliverable 5, part 5c-ii). Each compiler is given the route, the use
  ## and the store `provisionBootstrapCCompiler` and `provisionBootstrapNim`
  ## give it, so the receipts are the ones their resolution then reads
  ## (`isCommandGraphReceipt`).
  ##
  ## Covered: the C compiler and Nim on their Nix and archive routes.
  ## Nothing is realised for a compiler the caller named
  ## (`$REPRO_BOOTSTRAP_CC`, `$REPRO_NIM_COMPILER`), for the Nim the running
  ## image's prefix ships, for a system or Xcode compiler, or for Nim built
  ## from source; and a compiler whose edges cannot be built is left to its
  ## resolution, which reports the failure with its own diagnostic.
  let root = absolutePath(
    if storeRoot.len > 0: storeRoot
    else: getCurrentDir() / ".repro" / "tool-store")
  var uses: seq[tuple[useDef: InterfaceToolUse; archive: bool]]
  if getEnv(bootstrapCCompilerEnv).len == 0:
    case bootstrapCRoute()
    of bcrNix: uses.add((useDef: bootstrapGccToolUse(), archive: false))
    of bcrArchive: uses.add((useDef: bootstrapGccToolUse(), archive: true))
    else: discard
  if getEnv(bootstrapNimCompilerEnv).len == 0:
    let shipped =
      try:
        findInstalledPrefixNim(runningImagePrefixCandidates(),
          bootstrapNimToolUse().rawConstraint).exe
      except CatchableError:
        # `ensureBootstrapToolchainEnv` raises it, naming what it found.
        "refused"
    if shipped.len == 0:
      case bootstrapNimRoute()
      of bnrNix: uses.add((useDef: bootstrapNimToolUse(), archive: false))
      of bnrArchive: uses.add((useDef: bootstrapNimToolUse(), archive: true))
      of bnrSource: discard
  var seen = initHashSet[string]()
  for (useDef, archive) in uses:
    # A pinned Nix compiler whose record its resolver would serve runs no
    # process there; its edges would run an evaluation that is never cached
    # (`nixSelectorEvalEdges`) on every command, for a receipt nobody reads.
    if not archive and nixMaterializationWouldServe(useDef, root,
        workspaceRoot):
      continue
    try:
      let edges =
        if archive: tarballProvisioningEdges(useDef, root, "direct", [])
        else: nixToolProvisioningEdges(useDef, root, workspaceRoot,
          allOutputs = false)
      for action in edges.actions:
        if action.id notin seen:
          seen.incl(action.id)
          result.actions.add(action)
      if edges.rootReceipt notin result.receipts:
        result.receipts.add(edges.rootReceipt)
    except CatchableError:
      continue

proc nixRealisationBinding*(artifact: ProjectInterfaceArtifact;
                            identity: PathOnlyBuildIdentity;
                            realiseAgain: bool;
                            pins: openArray[ProvisioningPin] = [];
                            workspaceRoot = getCurrentDir()):
    tuple[ok: bool; text: string; reason: string] =
  ## What a cached tool identity's key must bind beyond what is known before
  ## resolution: the realised output of every Nix tool in ``identity`` whose
  ## plan needs a fresh evaluation (an ``expressionFile``, a local flake),
  ## as its receipt names it -- store path plus NAR hash
  ## (Edge-Derived-Identities.md §5.2; the tool-identity key v8, §7.1).
  ## Such a tool's evaluation runs on every build, so no key computed
  ## before it can say which realisation the identity holds.
  ##
  ## ``identity`` is one ``toolBuildIdentity`` resolved for ``artifact``
  ## under ``pins``: its profiles are in the order of the artifact's tool
  ## uses. Only its Nix profiles are bound, so a use another mode resolved
  ## (or that from-source mode built without falling through to Nix) costs
  ## nothing here.
  ##
  ## ``realiseAgain`` false: ``identity`` was just resolved, and each
  ## receipt is read as it stands; it must still name that profile's
  ## realisation. True: ``identity`` is a previous resolution, and each such
  ## tool is resolved again first (``resolveNixTool``: the evaluation runs,
  ## the realisation and the materialization record are normally hits), so
  ## the text names what this build realises.
  ##
  ## ``ok`` is false, with the reason, when something cannot be bound: a
  ## receipt that is missing, not where its store keeps it, names another
  ## realisation, or names an output without its NAR hash; or a tool that
  ## fails to resolve again. The caller then keeps nothing.
  var uses: seq[InterfaceToolUse]
  try:
    uses = applyProvisioningPins(artifact.projectInterface, pins)
  except CatchableError as err:
    return (ok: false, text: "", reason: "the pins do not apply: " & err.msg)
  if uses.len != identity.profiles.len:
    return (ok: false, text: "", reason: "the identity has " &
      $identity.profiles.len & " profiles for " & $uses.len & " tool uses")
  var text = ""
  proc field(text: var string; value: string) =
    text.add($value.len & ":" & value & "\n")
  for index, profile in identity.profiles:
    let useDef = uses[index]
    if useDef.packageSelector != profile.packageSelector or
        useDef.executableName != profile.executableName:
      return (ok: false, text: "", reason: "profile " & $index & " (" &
        profile.packageSelector & ") is not the tool use at its place (" &
        useDef.packageSelector & ")")
    if useDef.nixProvisioning.len == 0:
      continue
    if profile.installMethod != "nix" and profile.kind != "nix":
      # Another mode resolved it without Nix (path mode never reaches it;
      # from-source falls through to Nix and then yields a Nix profile).
      continue
    var plan: NixAcquisitionPlan
    try:
      plan = nixAcquisitionPlan(useDef)
    except CatchableError as err:
      if profile.installMethod != "nix":
        continue
      return (ok: false, text: "", reason: "no Nix plan for " &
        useDef.packageSelector & ": " & err.msg)
    if not requiresFreshNixEvaluation(plan.nixSelector,
        plan.nixExpressionFile, workspaceRoot):
      # Keyed in full before resolution: the selector is content-locked.
      continue
    if profile.installMethod != "nix":
      # Nix mode realised this tool and then took another arm (the tarball
      # a version-range refusal falls back to). That choice was made from
      # what the evaluation produced, and the profile names none of it, so
      # nothing here could bind it: keep nothing.
      return (ok: false, text: "", reason: useDef.packageSelector &
        " was resolved in Nix mode by its " & profile.installMethod &
        " arm after its evaluation, which nothing in its profile binds")
    let receipt = profile.provisioningReceipt
    if receipt.len == 0:
      return (ok: false, text: "", reason: useDef.packageSelector &
        " was realised with no store, so it has no receipt")
    # <store>/provisioning/receipts/<edge id>.receipt
    let storeRoot = receipt.parentDir.parentDir.parentDir
    if os.normalizedPath(absolutePath(nixToolProvisionReceipt(useDef,
          storeRoot))) != os.normalizedPath(absolutePath(receipt)):
      return (ok: false, text: "", reason: "the receipt of " &
        useDef.packageSelector & " is not where its store keeps it: " &
        receipt)
    # The profile the receipt must name: this build's resolution when
    # realising again, the identity's own otherwise. The receipt is read
    # ONCE and the check and the binding are over the same text: the file is
    # shared by every resolution of this tool in the store (other pins,
    # other worktrees) and can be rewritten between two reads.
    #
    # A receipt this command's bootstrap tool graph wrote already names what
    # this build realised, so nothing is resolved again to learn it: the
    # receipt is bound as it stands. The previous identity is not compared
    # with it. A realisation that moved gives another key, and the lookup
    # under it misses, which is the answer.
    let fromCommandGraph = realiseAgain and isCommandGraphReceipt(receipt)
    var expected = profile
    if realiseAgain and not fromCommandGraph:
      try:
        expected = resolveNixTool(useDef, storeRoot)
      except CatchableError as err:
        return (ok: false, text: "", reason: useDef.packageSelector &
          " did not resolve again: " & err.msg)
    # The graph's own text, never the file read again: the file is shared
    # and may have moved on since (`isCommandGraphReceipt` checked that it
    # had not, and a receipt that has is not taken from the graph).
    let receiptText =
      if fromCommandGraph: commandGraphReceiptText(receipt)
      else:
        try: readFile(extendedPath(receipt))
        except IOError, OSError: ""
    if not fromCommandGraph and
        not nixReceiptTextNamesProfile(receiptText, expected):
      return (ok: false, text: "", reason: "the receipt of " &
        useDef.packageSelector & " names another realisation than the " &
        (if realiseAgain: "one this build resolved"
         else: "identity holds"))
    let canonical = canonicalNixReceipt(receiptText)
    if not canonical.bound:
      return (ok: false, text: "", reason: "the receipt of " &
        useDef.packageSelector & " names an output without its NAR hash " &
        "(a store path alone is input-addressed): " & receipt)
    text.field($index)
    text.field(useDef.packageSelector)
    text.field(useDef.executableName)
    text.field(canonical.text)
  (ok: true, text: text, reason: "")

proc pathOnlyBuildIdentity*(artifact: ProjectInterfaceArtifact;
                            pathValue = getEnv("PATH")):
    PathOnlyBuildIdentity =
  toolBuildIdentity(artifact, tpmPathOnly, pathValue)

proc nixBuildIdentity*(artifact: ProjectInterfaceArtifact;
                       storeRoot = ""): PathOnlyBuildIdentity =
  toolBuildIdentity(artifact, tpmNix, storeRoot = storeRoot)

proc tarballBuildIdentity*(artifact: ProjectInterfaceArtifact; storeRoot = ""):
    PathOnlyBuildIdentity =
  toolBuildIdentity(artifact, tpmTarball, storeRoot = storeRoot)

proc scoopBuildIdentity*(artifact: ProjectInterfaceArtifact; storeRoot = ""):
    PathOnlyBuildIdentity =
  toolBuildIdentity(artifact, tpmScoop, storeRoot = storeRoot)

proc writeProbeSpec(outp: var seq[byte]; spec: ToolProbeSpec) =
  outp.writeByte(byte(ord(spec.kind)))
  outp.writeString(spec.name)
  outp.writeStringSeq(spec.args)

proc readProbeSpec(bytes: openArray[byte]; pos: var int): ToolProbeSpec =
  let kind = readByte(bytes, pos)
  if kind > byte(ord(tpkCapability)):
    raiseEnvelopeError(eeMalformed, "invalid tool probe kind")
  result.kind = ToolProbeKind(kind)
  result.name = readString(bytes, pos)
  result.args = readStringSeq(bytes, pos)

proc writeProbeResult(outp: var seq[byte]; probe: ToolProbeResult) =
  outp.writeProbeSpec(probe.spec)
  # M75: a timed-out probe carries the negative-clamped sentinel
  # `probeTimeoutExitCode`; serialize the raw int so it round-trips.
  outp.writeU32Le(uint32(max(probe.exitCode, 0)))
  outp.writeString(probe.output)
  outp.writeByte(if probe.timedOut: 1'u8 else: 0'u8)

proc readProbeResult(bytes: openArray[byte]; pos: var int): ToolProbeResult =
  result.spec = readProbeSpec(bytes, pos)
  result.exitCode = int(readU32Le(bytes, pos))
  result.output = readString(bytes, pos)
  result.timedOut = readByte(bytes, pos) != 0'u8

proc writeProbeResults(outp: var seq[byte]; probes: openArray[
    ToolProbeResult]) =
  outp.writeU32Le(uint32(probes.len))
  for probe in probes:
    outp.writeProbeResult(probe)

proc readProbeResults(bytes: openArray[byte]; pos: var int): seq[
    ToolProbeResult] =
  let count = readElementCount(bytes, pos, 4)
  result = newSeq[ToolProbeResult](count)
  for i in 0 ..< count:
    result[i] = readProbeResult(bytes, pos)

proc writeProfile(outp: var seq[byte]; profile: PathOnlyToolProfile) =
  outp.writeString(profile.installMethod)
  outp.writeString(profile.packageSelector)
  outp.writeString(profile.packageId)
  outp.writeString(profile.nixSelector)
  outp.writeString(profile.tarballUrl)
  outp.writeStringSeq(profile.tarballMirrors)
  outp.writeString(profile.tarballSelectedUrl)
  outp.writeString(profile.tarballSha256)
  outp.writeString(profile.archiveType)
  outp.writeU32Le(uint32(max(profile.stripComponents, 0)))
  outp.writeString(profile.declaredExecutablePath)
  outp.writeString(profile.nixExpressionFile)
  outp.writeStringSeq(profile.realizedStorePaths)
  outp.writeString(profile.selectedStorePath)
  outp.writeString(profile.lockIdentity)
  outp.writeString(profile.realizationBoundary)
  outp.writeString(profile.executableName)
  outp.writeStringSeq(profile.pathSearchList)
  outp.writeString(profile.resolvedExecutablePath)
  outp.writeProbeResults(profile.probes)
  outp.writeByte(byte(ord(profile.adapterStrength)))
  outp.writeByte(byte(ord(profile.cachePortability)))
  outp.writeByte(byte(ord(profile.practicalHardening)))
  outp.writeString(profile.scoopBucket)
  outp.writeString(profile.scoopApp)
  outp.writeString(profile.scoopPinnedVersion)
  outp.writeString(profile.scoopPreferredVersion)
  outp.writeString(profile.scoopResolvedVersion)
  outp.writeString(profile.scoopManifestChecksum)
  outp.writeString(profile.scoopDeclaredManifestChecksum)
  outp.writeString(profile.scoopExecutionProfileChecksum)
  outp.writeByte(byte(ord(profile.scoopRequiresExecutionProfile)))
  outp.writeString(profile.scoopRoot)
  outp.writeString(profile.scoopJunctionTarget)
  # M9.R.14e.1 — search-path channels (v7+). Emitted AFTER the v6
  # scoop block so older readers (which stop at the scoop tail) still
  # parse the artifact's prefix unchanged.
  outp.writeStringSeq(profile.pkgConfigSearchList)
  outp.writeStringSeq(profile.cmakePrefixList)
  outp.writeStringSeq(profile.cpathList)
  outp.writeStringSeq(profile.libraryPathList)
  # v8 — the resolved executable's content digest. Emitted after the v7
  # search-path block, same trailing-extension discipline.
  outp.writeString(profile.resolvedExecutableDigest)
  # v9 — the provisioning edge's receipt. Same trailing-extension discipline.
  outp.writeString(profile.provisioningReceipt)
  # v10 — the executable's stat evidence (see ``executable_evidence``).
  let evidence = profile.executableEvidence
  outp.writeByte(byte(ord(evidence.recorded)))
  outp.writeU64Le(cast[uint64](evidence.size))
  outp.writeU64Le(cast[uint64](evidence.mtimeNs))
  outp.writeU64Le(cast[uint64](evidence.ctimeNs))
  outp.writeU64Le(evidence.volume)
  outp.writeU64Le(evidence.fileIdHigh)
  outp.writeU64Le(evidence.fileIdLow)
  outp.writeU64Le(cast[uint64](evidence.recordedAtNs))
  # v11 — the exported executables. Same trailing-extension discipline.
  outp.writeStringSeq(profile.exportedExecutables)
  # v12 — how the tool was selected. Same trailing-extension discipline.
  outp.writeString(profile.kind)
  outp.writeString(profile.overriddenBy)
  outp.writeDigest(profile.profileFingerprint)

proc readProfile(bytes: openArray[byte]; pos: var int;
                 version: uint16): PathOnlyToolProfile =
  result.installMethod = readString(bytes, pos)
  result.packageSelector = readString(bytes, pos)
  if version >= 2'u16:
    result.packageId = readString(bytes, pos)
    result.nixSelector = readString(bytes, pos)
    if version >= 5'u16:
      result.tarballUrl = readString(bytes, pos)
      result.tarballMirrors = readStringSeq(bytes, pos)
      result.tarballSelectedUrl = readString(bytes, pos)
      result.tarballSha256 = readString(bytes, pos)
      result.archiveType = readString(bytes, pos)
      result.stripComponents = int(readU32Le(bytes, pos))
    if version >= 3'u16:
      result.declaredExecutablePath = readString(bytes, pos)
    if version >= 4'u16:
      result.nixExpressionFile = readString(bytes, pos)
    result.realizedStorePaths = readStringSeq(bytes, pos)
    result.selectedStorePath = readString(bytes, pos)
    result.lockIdentity = readString(bytes, pos)
    result.realizationBoundary = readString(bytes, pos)
  else:
    result.packageId = result.packageSelector
  result.executableName = readString(bytes, pos)
  if result.declaredExecutablePath.len == 0:
    result.declaredExecutablePath = "bin/" & result.executableName
  result.pathSearchList = readStringSeq(bytes, pos)
  result.resolvedExecutablePath = readString(bytes, pos)
  result.probes = readProbeResults(bytes, pos)
  let strength = readByte(bytes, pos)
  if strength > byte(ord(asStrong)):
    raiseEnvelopeError(eeMalformed, "invalid adapter strength")
  result.adapterStrength = AdapterStrength(strength)
  let portability = readByte(bytes, pos)
  if portability > byte(ord(cpPortable)):
    raiseEnvelopeError(eeMalformed, "invalid cache portability")
  result.cachePortability = CachePortability(portability)
  if version >= 6'u16:
    let hardening = readByte(bytes, pos)
    if hardening > byte(ord(phRangedAndProfileVerified)):
      raiseEnvelopeError(eeMalformed, "invalid practical hardening tier")
    result.practicalHardening = PracticalHardening(hardening)
    result.scoopBucket = readString(bytes, pos)
    result.scoopApp = readString(bytes, pos)
    result.scoopPinnedVersion = readString(bytes, pos)
    result.scoopPreferredVersion = readString(bytes, pos)
    result.scoopResolvedVersion = readString(bytes, pos)
    result.scoopManifestChecksum = readString(bytes, pos)
    result.scoopDeclaredManifestChecksum = readString(bytes, pos)
    result.scoopExecutionProfileChecksum = readString(bytes, pos)
    result.scoopRequiresExecutionProfile = readByte(bytes, pos) != 0
    result.scoopRoot = readString(bytes, pos)
    result.scoopJunctionTarget = readString(bytes, pos)
  if version >= 7'u16:
    # M9.R.14e.1 — search-path channels. Older artifacts (v < 7) leave
    # the four seqs empty, which is the correct "no contribution" signal
    # for the engine's env-thread pass downstream.
    result.pkgConfigSearchList = readStringSeq(bytes, pos)
    result.cmakePrefixList = readStringSeq(bytes, pos)
    result.cpathList = readStringSeq(bytes, pos)
    result.libraryPathList = readStringSeq(bytes, pos)
  if version >= 8'u16:
    result.resolvedExecutableDigest = readString(bytes, pos)
  if version >= 9'u16:
    result.provisioningReceipt = readString(bytes, pos)
  if version >= 10'u16:
    let recordedByte = readByte(bytes, pos)
    if recordedByte > 1'u8:
      raiseEnvelopeError(eeMalformed, "invalid executable evidence flag")
    result.executableEvidence.recorded = recordedByte == 1'u8
    result.executableEvidence.size = cast[int64](readU64Le(bytes, pos))
    result.executableEvidence.mtimeNs = cast[int64](readU64Le(bytes, pos))
    result.executableEvidence.ctimeNs = cast[int64](readU64Le(bytes, pos))
    result.executableEvidence.volume = readU64Le(bytes, pos)
    result.executableEvidence.fileIdHigh = readU64Le(bytes, pos)
    result.executableEvidence.fileIdLow = readU64Le(bytes, pos)
    result.executableEvidence.recordedAtNs = cast[int64](readU64Le(bytes, pos))
  if version >= 11'u16:
    result.exportedExecutables = readStringSeq(bytes, pos)
  if version >= 12'u16:
    result.kind = readString(bytes, pos)
    result.overriddenBy = readString(bytes, pos)
  # A v < 10 artifact leaves the evidence unrecorded, so its first cache hit
  # re-hashes the executable rather than trusting the digest.
  # A v < 8 artifact leaves the digest empty. Its stored
  # ``profileFingerprint`` was computed under the v6 profile scheme and
  # will not equal ``profileFingerprintFor(result)``, so every freshness
  # check that recomputes the fingerprint rejects it and forces a fresh
  # resolution. That is the intended outcome — an old profile carries no
  # content identity and must not be reused as if it did.
  result.profileFingerprint = readDigest(bytes, pos)

proc writeActionIdentity(outp: var seq[byte]; identity: ToolActionIdentity) =
  outp.writeString(identity.providerEntrypointId)
  outp.writeString(identity.installMethod)
  outp.writeString(identity.packageSelector)
  outp.writeString(identity.packageId)
  outp.writeString(identity.nixSelector)
  outp.writeString(identity.tarballUrl)
  outp.writeStringSeq(identity.tarballMirrors)
  outp.writeString(identity.tarballSelectedUrl)
  outp.writeString(identity.tarballSha256)
  outp.writeString(identity.archiveType)
  outp.writeU32Le(uint32(max(identity.stripComponents, 0)))
  outp.writeString(identity.declaredExecutablePath)
  outp.writeString(identity.nixExpressionFile)
  outp.writeStringSeq(identity.realizedStorePaths)
  outp.writeString(identity.selectedStorePath)
  outp.writeString(identity.lockIdentity)
  outp.writeString(identity.realizationBoundary)
  outp.writeString(identity.executableName)
  outp.writeString(identity.subcommand)
  outp.writeStringSeq(identity.pathSearchList)
  outp.writeString(identity.resolvedExecutablePath)
  outp.writeProbeResults(identity.probes)
  outp.writeDigest(identity.actionFingerprint)
  outp.writeByte(byte(ord(identity.adapterStrength)))
  outp.writeByte(byte(ord(identity.cachePortability)))
  outp.writeByte(byte(ord(identity.practicalHardening)))
  outp.writeString(identity.scoopBucket)
  outp.writeString(identity.scoopApp)
  outp.writeString(identity.scoopPinnedVersion)
  outp.writeString(identity.scoopPreferredVersion)
  outp.writeString(identity.scoopResolvedVersion)
  outp.writeString(identity.scoopManifestChecksum)
  outp.writeString(identity.scoopExecutionProfileChecksum)
  outp.writeString(identity.scoopRoot)
  outp.writeString(identity.scoopJunctionTarget)
  # M9.R.14e.1 — search-path channels (v7+). Same trailing-extension
  # discipline as ``writeProfile`` — older readers stop at the v6
  # scoop tail and miss the new seqs, but their parse of the prefix is
  # unaffected.
  outp.writeStringSeq(identity.pkgConfigSearchList)
  outp.writeStringSeq(identity.cmakePrefixList)
  outp.writeStringSeq(identity.cpathList)
  outp.writeStringSeq(identity.libraryPathList)
  # v8 — content digest of the resolved executable (see ``writeProfile``).
  outp.writeString(identity.resolvedExecutableDigest)
  # v9 — the provisioning edge's receipt (see ``writeProfile``).
  outp.writeString(identity.provisioningReceipt)
  # v11 — the exported executables (see ``writeProfile``).
  outp.writeStringSeq(identity.exportedExecutables)

proc readActionIdentity(bytes: openArray[byte];
    pos: var int; version: uint16): ToolActionIdentity =
  result.providerEntrypointId = readString(bytes, pos)
  if version >= 2'u16:
    result.installMethod = readString(bytes, pos)
  else:
    result.installMethod = "path"
  result.packageSelector = readString(bytes, pos)
  if version >= 2'u16:
    result.packageId = readString(bytes, pos)
    result.nixSelector = readString(bytes, pos)
    if version >= 5'u16:
      result.tarballUrl = readString(bytes, pos)
      result.tarballMirrors = readStringSeq(bytes, pos)
      result.tarballSelectedUrl = readString(bytes, pos)
      result.tarballSha256 = readString(bytes, pos)
      result.archiveType = readString(bytes, pos)
      result.stripComponents = int(readU32Le(bytes, pos))
    if version >= 3'u16:
      result.declaredExecutablePath = readString(bytes, pos)
    if version >= 4'u16:
      result.nixExpressionFile = readString(bytes, pos)
    result.realizedStorePaths = readStringSeq(bytes, pos)
    result.selectedStorePath = readString(bytes, pos)
    result.lockIdentity = readString(bytes, pos)
    result.realizationBoundary = readString(bytes, pos)
  else:
    result.packageId = result.packageSelector
  result.executableName = readString(bytes, pos)
  if result.declaredExecutablePath.len == 0:
    result.declaredExecutablePath = "bin/" & result.executableName
  result.subcommand = readString(bytes, pos)
  result.pathSearchList = readStringSeq(bytes, pos)
  result.resolvedExecutablePath = readString(bytes, pos)
  result.probes = readProbeResults(bytes, pos)
  result.actionFingerprint = readDigest(bytes, pos)
  if version >= 2'u16:
    let strength = readByte(bytes, pos)
    if strength > byte(ord(asStrong)):
      raiseEnvelopeError(eeMalformed, "invalid adapter strength")
    result.adapterStrength = AdapterStrength(strength)
  else:
    result.adapterStrength = asWeak
  let portability = readByte(bytes, pos)
  if portability > byte(ord(cpPortable)):
    raiseEnvelopeError(eeMalformed, "invalid cache portability")
  result.cachePortability = CachePortability(portability)
  if version >= 6'u16:
    let hardening = readByte(bytes, pos)
    if hardening > byte(ord(phRangedAndProfileVerified)):
      raiseEnvelopeError(eeMalformed, "invalid practical hardening tier")
    result.practicalHardening = PracticalHardening(hardening)
    result.scoopBucket = readString(bytes, pos)
    result.scoopApp = readString(bytes, pos)
    result.scoopPinnedVersion = readString(bytes, pos)
    result.scoopPreferredVersion = readString(bytes, pos)
    result.scoopResolvedVersion = readString(bytes, pos)
    result.scoopManifestChecksum = readString(bytes, pos)
    result.scoopExecutionProfileChecksum = readString(bytes, pos)
    result.scoopRoot = readString(bytes, pos)
    result.scoopJunctionTarget = readString(bytes, pos)
  if version >= 7'u16:
    # M9.R.14e.1 — search-path channels. Older artifacts (v < 7) leave
    # the four seqs empty.
    result.pkgConfigSearchList = readStringSeq(bytes, pos)
    result.cmakePrefixList = readStringSeq(bytes, pos)
    result.cpathList = readStringSeq(bytes, pos)
    result.libraryPathList = readStringSeq(bytes, pos)
  if version >= 8'u16:
    result.resolvedExecutableDigest = readString(bytes, pos)
  if version >= 9'u16:
    result.provisioningReceipt = readString(bytes, pos)
  if version >= 11'u16:
    result.exportedExecutables = readStringSeq(bytes, pos)

proc encodePathOnlyBuildIdentity*(identity: PathOnlyBuildIdentity): seq[byte] =
  var payload: seq[byte] = @[]
  payload.writeString(identity.projectName)
  payload.writeDigest(identity.interfaceFingerprint)
  payload.writeU32Le(uint32(identity.profiles.len))
  for profile in identity.profiles:
    payload.writeProfile(profile)
  payload.writeU32Le(uint32(identity.actionIdentities.len))
  for actionIdentity in identity.actionIdentities:
    payload.writeActionIdentity(actionIdentity)
  result.add(ArtifactMagic)
  result.writeU16Le(ArtifactVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodePathOnlyBuildIdentity*(bytes: openArray[
    byte]): PathOnlyBuildIdentity =
  if bytes.len < 10:
    raiseEnvelopeError(eeMalformed, "truncated path-only tool artifact")
  for i in 0 ..< ArtifactMagic.len:
    if bytes[i] != ArtifactMagic[i]:
      raiseEnvelopeError(eeUnknownMagic, "unknown path-only tool artifact magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version < 1'u16 or version > ArtifactVersion:
    raiseEnvelopeError(eeUnsupportedVersion,
      "unsupported path-only tool artifact version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raiseEnvelopeError(eeMalformed, "path-only tool payload length mismatch")
  result.projectName = readString(bytes, pos)
  result.interfaceFingerprint = readDigest(bytes, pos)
  let profileCount = readElementCount(bytes, pos, 4)
  result.profiles = newSeq[PathOnlyToolProfile](profileCount)
  for i in 0 ..< profileCount:
    result.profiles[i] = readProfile(bytes, pos, version)
  let actionCount = readElementCount(bytes, pos, 4)
  result.actionIdentities = newSeq[ToolActionIdentity](actionCount)
  for i in 0 ..< actionCount:
    result.actionIdentities[i] = readActionIdentity(bytes, pos, version)
  if pos != bytes.len:
    raiseEnvelopeError(eeMalformed, "trailing path-only tool payload bytes")

proc writePathOnlyBuildIdentity*(path: string;
    identity: PathOnlyBuildIdentity) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), toByteString(encodePathOnlyBuildIdentity(identity)))

proc readPathOnlyBuildIdentity*(path: string): PathOnlyBuildIdentity =
  decodePathOnlyBuildIdentity(fromByteString(readFile(extendedPath(path))))

proc jsonProbe(probe: ToolProbeResult): JsonNode =
  %*{
    "kind": $probe.spec.kind,
    "name": probe.spec.name,
    "args": probe.spec.args,
    "exitCode": probe.exitCode,
    "output": probe.output,
    "timedOut": probe.timedOut
  }

proc jsonProfile(profile: PathOnlyToolProfile): JsonNode =
  var probes = newJArray()
  for probe in profile.probes:
    probes.add(jsonProbe(probe))
  %*{
    "installMethod": profile.installMethod,
    "packageSelector": profile.packageSelector,
    "kind": profile.kind,
    "overriddenBy": profile.overriddenBy,
    "packageId": profile.packageId,
    "nixSelector": profile.nixSelector,
    "tarballUrl": profile.tarballUrl,
    "tarballMirrors": profile.tarballMirrors,
    "tarballSelectedUrl": profile.tarballSelectedUrl,
    "tarballSha256": profile.tarballSha256,
    "archiveType": profile.archiveType,
    "stripComponents": profile.stripComponents,
    "declaredExecutablePath": profile.declaredExecutablePath,
    "nixExpressionFile": profile.nixExpressionFile,
    "realizedStorePaths": profile.realizedStorePaths,
    "selectedStorePath": profile.selectedStorePath,
    "lockIdentity": profile.lockIdentity,
    "realizationBoundary": profile.realizationBoundary,
    "executableName": profile.executableName,
    "pathSearchList": profile.pathSearchList,
    "resolvedExecutablePath": profile.resolvedExecutablePath,
    "resolvedExecutableDigest": profile.resolvedExecutableDigest,
    "provisioningReceipt": profile.provisioningReceipt,
    "probes": probes,
    "adapterStrength": strengthName(profile.adapterStrength),
    "cachePortability": portabilityName(profile.cachePortability),
    "practicalHardening": practicalHardeningName(profile.practicalHardening),
    "scoopBucket": profile.scoopBucket,
    "scoopApp": profile.scoopApp,
    "scoopPinnedVersion": profile.scoopPinnedVersion,
    "scoopPreferredVersion": profile.scoopPreferredVersion,
    "scoopResolvedVersion": profile.scoopResolvedVersion,
    "scoopManifestChecksum": profile.scoopManifestChecksum,
    "scoopDeclaredManifestChecksum": profile.scoopDeclaredManifestChecksum,
    "scoopExecutionProfileChecksum": profile.scoopExecutionProfileChecksum,
    "scoopRequiresExecutionProfile": profile.scoopRequiresExecutionProfile,
    "scoopRoot": profile.scoopRoot,
    "scoopJunctionTarget": profile.scoopJunctionTarget,
    "pkgConfigSearchList": profile.pkgConfigSearchList,
    "cmakePrefixList": profile.cmakePrefixList,
    "cpathList": profile.cpathList,
    "libraryPathList": profile.libraryPathList,
    "profileFingerprint": digestHex(profile.profileFingerprint)
  }

proc jsonAction(identity: ToolActionIdentity): JsonNode =
  var probes = newJArray()
  for probe in identity.probes:
    probes.add(jsonProbe(probe))
  %*{
    "providerEntrypointId": identity.providerEntrypointId,
    "installMethod": identity.installMethod,
    "packageSelector": identity.packageSelector,
    "packageId": identity.packageId,
    "nixSelector": identity.nixSelector,
    "tarballUrl": identity.tarballUrl,
    "tarballMirrors": identity.tarballMirrors,
    "tarballSelectedUrl": identity.tarballSelectedUrl,
    "tarballSha256": identity.tarballSha256,
    "archiveType": identity.archiveType,
    "stripComponents": identity.stripComponents,
    "declaredExecutablePath": identity.declaredExecutablePath,
    "nixExpressionFile": identity.nixExpressionFile,
    "realizedStorePaths": identity.realizedStorePaths,
    "selectedStorePath": identity.selectedStorePath,
    "lockIdentity": identity.lockIdentity,
    "realizationBoundary": identity.realizationBoundary,
    "executableName": identity.executableName,
    "subcommand": identity.subcommand,
    "pathSearchList": identity.pathSearchList,
    "resolvedExecutablePath": identity.resolvedExecutablePath,
    "resolvedExecutableDigest": identity.resolvedExecutableDigest,
    "provisioningReceipt": identity.provisioningReceipt,
    "probes": probes,
    "adapterStrength": strengthName(identity.adapterStrength),
    "cachePortability": portabilityName(identity.cachePortability),
    "practicalHardening": practicalHardeningName(identity.practicalHardening),
    "scoopBucket": identity.scoopBucket,
    "scoopApp": identity.scoopApp,
    "scoopPinnedVersion": identity.scoopPinnedVersion,
    "scoopPreferredVersion": identity.scoopPreferredVersion,
    "scoopResolvedVersion": identity.scoopResolvedVersion,
    "scoopManifestChecksum": identity.scoopManifestChecksum,
    "scoopExecutionProfileChecksum": identity.scoopExecutionProfileChecksum,
    "scoopRoot": identity.scoopRoot,
    "scoopJunctionTarget": identity.scoopJunctionTarget,
    "pkgConfigSearchList": identity.pkgConfigSearchList,
    "cmakePrefixList": identity.cmakePrefixList,
    "cpathList": identity.cpathList,
    "libraryPathList": identity.libraryPathList,
    "actionFingerprint": digestHex(identity.actionFingerprint)
  }

# ---------------------------------------------------------------------------
# Short PATH entries for realized store prefixes (Windows).
# ---------------------------------------------------------------------------

const PathFarmDirName = "p"
  ## One letter, deliberately. Every character of this name is paid once per
  ## PATH entry, and the whole point of the farm is to spend fewer of them.

proc storePrefixSplit(binDir, storeRoot: string):
    tuple[ok: bool; prefixRoot, relative: string] =
  ## Split a realized bin directory into the sealed prefix root it belongs to
  ## and the part below it, or report that it is not a store path at all.
  ##
  ## The layout is ``<storeRoot>/prefixes/<package>/<version>-<hash>/...``
  ## (see ``unifiedPrefixPath``), so the prefix root is exactly two segments
  ## past ``prefixes/``. Anything shallower is not a realization and is left
  ## alone; so is anything outside the store, which is most of PATH.
  result = (ok: false, prefixRoot: "", relative: "")
  let prefixesRoot = os.normalizedPath(storeRoot / "prefixes")
  let normalizedBin = os.normalizedPath(binDir)
  var head = prefixesRoot
  var tail = normalizedBin
  when defined(windows):
    head = head.toLowerAscii()
    tail = tail.toLowerAscii()
  if not tail.startsWith(head & DirSep) and
      not tail.startsWith(head & AltSep):
    return
  let remainder = normalizedBin[prefixesRoot.len + 1 .. ^1]
  let segments = remainder.replace(AltSep, DirSep).split(DirSep)
  if segments.len < 2:
    return
  result.prefixRoot = prefixesRoot / segments[0] / segments[1]
  # An empty remainder is the ordinary case, not an edge one: an upstream
  # that ships a single flat executable puts it AT the prefix root, so the
  # PATH entry is the root and there is nothing below it. Those are also the
  # longest entries, since nothing follows the 33-character version-hash
  # segment — skipping them would leave most of the length in place.
  result.relative =
    if segments.len > 2: segments[2 .. ^1].join($DirSep) else: ""
  result.ok = true

proc shortenStoreBinDir*(binDir, storeRoot: string): string =
  ## Route a realized bin directory through a short directory junction.
  ##
  ## ## Why
  ##
  ## cmd.exe truncates the environment block it hands a child at 8191
  ## characters, cutting from the END of PATH, and says nothing. A dev
  ## environment that provisions thirty-five packages contributes thirty-five
  ## entries of the form
  ##
  ##   C:\Users\<user>\AppData\Local\repro\store\tool-store\prefixes\node\<32 hex>\bin
  ##
  ## — about 105 characters each, 3.6 KB in total. On a workstation whose own
  ## PATH is already 4.9 KB across 95 entries, that is what pushes the total
  ## past the limit, and every tool launched through an npm ``.cmd`` shim or
  ## any other cmd.exe-mediated launcher then fails to find things that are
  ## demonstrably on PATH: ``node is not recognized``, ``tsc is not
  ## recognized``, ``pwsh/powershell required`` on a machine with two
  ## PowerShells. Measured: trimming the same PATH to 5959 characters made a
  ## yarn build that had failed for an hour succeed unchanged.
  ##
  ## ## Why a junction rather than a merged bin directory
  ##
  ## The obvious shape — one directory holding a link per executable — is the
  ## wrong one. clang locates its resource headers relative to its own
  ## executable, node its bundled modules, python its prefix; a merged bin
  ## puts every one of them next to strangers and a directory that is not
  ## their prefix. A junction onto the PREFIX ROOT keeps the whole tree
  ## intact behind a short name, so ``<link>/bin/clang.exe`` still finds
  ## ``<link>/lib/clang/...`` — the same directory it always did, reached by
  ## a shorter path.
  ##
  ## ## Failure is never fatal
  ##
  ## Every failure path returns ``binDir`` unchanged: a non-store path, a
  ## junction that cannot be created (no privilege is needed for one, but a
  ## filesystem may still refuse), or a link through which the bin directory
  ## is not visible. The worst outcome is the PATH we had before.
  when not defined(windows):
    binDir
  else:
    if binDir.len == 0 or storeRoot.len == 0:
      return binDir
    let split = storePrefixSplit(binDir, storeRoot)
    if not split.ok:
      return binDir
    # The slot name is derived from the target, so it is stable across runs
    # and across processes: two activations of the same prefix produce the
    # same PATH, which is what makes an activated environment comparable to
    # itself. Eight hex characters over a store that holds hundreds of
    # prefixes is not a collision risk worth more name length.
    let slot = blake3.toHex(blake3.digest(
      split.prefixRoot.toLowerAscii().replace(AltSep, DirSep)))[0 .. 7]
    let farmRoot = storeRoot / PathFarmDirName
    let link = farmRoot / slot
    let shortened = if split.relative.len > 0: link / split.relative else: link
    if dirExists(extendedPath(shortened)):
      return shortened
    try:
      createDir(extendedPath(farmRoot))
    except CatchableError:
      return binDir
    if not dirExists(extendedPath(link)):
      # A junction whose target has been garbage-collected still occupies the
      # name: ``dirExists`` reports false through it, but ``mklink`` refuses
      # to create over it. Clearing it first is what lets the same slot be
      # re-established after a store GC instead of falling back to the long
      # path forever. Failure to remove is not an error — the create below
      # will fail too, and the fallback is the same.
      try:
        removeDir(extendedPath(link))
      except CatchableError:
        discard
      # ``mklink /J`` rather than an FSCTL_SET_REPARSE_POINT of our own: a
      # junction needs no privilege, cmd.exe is always present, and this
      # command line is short enough that the truncation this whole proc
      # exists to avoid cannot reach it.
      try:
        let made = uncontrolledExecCmdEx("cmd /c mklink /J " &
          quoteShell(link) & " " & quoteShell(split.prefixRoot))
        if made.exitCode != 0:
          return binDir
      except CatchableError:
        return binDir
    # Only adopt the shortened path once the directory is visible THROUGH
    # the link with its contents intact. A `mklink` that quietly produced an
    # ordinary empty directory would otherwise remove every tool in this
    # prefix from PATH — a silent, total regression of the thing PATH is
    # for. Checking that the directory exists is not enough for exactly that
    # reason; the first entry has to come back too.
    if not dirExists(extendedPath(shortened)):
      return binDir
    var sawEntry = false
    try:
      for _ in walkDir(extendedPath(shortened)):
        sawEntry = true
        break
    except CatchableError:
      return binDir
    if sawEntry: shortened else: binDir

proc inspectionJson*(identity: PathOnlyBuildIdentity): string =
  var profiles = newJArray()
  for profile in identity.profiles:
    profiles.add(jsonProfile(profile))
  var actions = newJArray()
  for actionIdentity in identity.actionIdentities:
    actions.add(jsonAction(actionIdentity))
  let root = %*{
    "projectName": identity.projectName,
    "interfaceFingerprint": digestHex(identity.interfaceFingerprint),
    "profiles": profiles,
    "actionIdentities": actions
  }
  root.pretty()

proc writeInspectionJson*(path: string; identity: PathOnlyBuildIdentity) =
  createDir(extendedPath(parentDir(path)))
  writeFile(extendedPath(path), inspectionJson(identity))
