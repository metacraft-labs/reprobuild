var registry: seq[PackageDef] = @[]
var provisioningContributionRegistry: seq[ProvisioningContributionDef] = @[]
var buildActionRegistry: seq[BuildActionDef] = @[]
var buildTargetRegistry: seq[BuildTargetDef] = @[]
  ## Pre-M5 single ``BuildTargetDef`` registry. After the M5 split this
  ## holds explicit ``target "name", handle`` registrations PLUS ad-hoc
  ## ``aggregate("name", ...)`` registrations. ``collect("name", ...)``
  ## now writes to the parallel ``collectionRegistry`` below per
  ## Build-Graph-Collections.md §"Persistence and the Target-Export
  ## Table" — Spec-Implementation M5.
var collectionRegistry: seq[BuildTargetDef] = @[]
  ## Spec-Implementation M5: parallel registry for build graph
  ## collections (the ``collect("...", ...)`` surface). Distinct from
  ## ``buildTargetRegistry`` so the target-export-table v2 emitter can
  ## tag each row with the proper ``kind`` discriminator without
  ## re-classifying at emit time. ``collect()`` writes here; ``aggregate``
  ## stays on ``buildTargetRegistry``. Both registries union into one
  ## resolved name-space at lookup time so the CLI's ``classifyBuild
  ## Selector`` / ``resolveTargetExportSelector`` callers consume a
  ## single view; the ``kind`` field on each row distinguishes them.
var buildPoolRegistry: seq[BuildPoolDef] = @[]
var defaultBuildActionRegistry = ""
var targetExportRegistry: TargetExportTable = TargetExportTable()
  ## Named-Targets M1: project-scoped per-package target-export rows
  ## (implicit + explicit) collected during ``buildProc`` evaluation.
  ## The provider rolls these into the normalized graph artifact when
  ## emitting the GraphFragment so ``repro graph`` / ``repro why`` and
  ## the M2 CLI resolver consume one source of truth.

var certificateDeclarationRegistry: seq[CertificateExportEntry] = @[]
  ## Test-Certificates TC-9a: the ``certificate "<name>", <handle>``
  ## declarations of the package whose ``build:`` body is running,
  ## resolved by ``resolveCertificateExports``.

var providerStartupBodyDepth = 0
  ## Nesting depth of the STARTUP PASS over a package's ``build:`` body.
  ##
  ## The ``package`` macro runs every body once while the provider binary
  ## is still initialising, so the shell-action registry is populated
  ## before a convention decides whether it can claim the recipe. That
  ## pass has no request behind it: there is no project root, no
  ## dependency binding, and nothing it registers survives -- the real
  ## invocation resets the per-package registries and rebuilds them.
  ##
  ## Depth rather than a bool because a body may call another package's
  ## body directly (a project root that composes its recipes does exactly
  ## that), and the inner call must still see the pass as active.

var providerStartupBodyPackageLog: seq[string] = @[]
  ## The packages whose body this binary ran during the startup pass, in
  ## the order it ran them. A consumer asserting "no body failed" needs to
  ## know that bodies ran AT ALL, or the assertion is vacuous.

var providerStartupBodyFailureLog: seq[string] = @[]
  ## ``<package>: <message>`` for each body that raised during the startup
  ## pass. Raising there must not abort the binary -- one recipe would
  ## then make every target in the project unbuildable, including targets
  ## that never reference it -- but it must not vanish either.

var currentOwningPackageOverride = ""
  ## Named-Targets M1: thread-local stash naming the package whose
  ## ``buildProc`` is currently executing. ``buildPackageFragment``
  ## (in ``runtime_provider.nim``) writes this before invoking the
  ## generated ``buildXyzPackage`` proc and clears it on exit. The
  ## ``recordImplicitTargetExports`` path consults this override so
  ## edges produced via a typed-tool wrapper defined in package A but
  ## called from package B's ``build:`` body are attributed to B (the
  ## edge's home), not A (the tool's home). When the override is
  ## empty the M1 wiring falls back to the literal package name the
  ## macro baked into the wrapper at expansion time.

type
  WorkspaceDepEdge* = object
    ## Mode 3 inter-package dependency edge.
    ##
    ## Recorded via the ``depends_on <pkg>: <dep1>, <dep2>`` macro (see
    ## ``macros_b.nim``). Each call appends one edge per declared
    ## dependency to ``workspaceDepRegistry``. The engine does NOT yet
    ## consume these edges for graph wiring — the Mode 3 Nim pilot
    ## (Three-Mode-Convention-System §"Open questions") establishes the
    ## DSL surface and the scanner; consumption of the edges by the
    ## standard provider is deferred to a follow-on milestone. The
    ## registry is therefore inspection-only today: ``repro deps refresh
    ## --check`` and tests read it back, but builds do not branch on it.
    package*: string
      ## The package the edge originates from. Matches the identifier
      ## used in ``package <name>:`` declarations.
    dependency*: string
      ## The in-workspace package this one depends on. Same naming rule
      ## as ``package``.

var workspaceDepRegistry: seq[WorkspaceDepEdge] = @[]

var stateGroupRegistry: seq[StateGroupDef] = @[]
  ## Named-Runnable-Edges N0: named resource subgraphs declared via
  ## ``stateGroup "name":`` (spec §3.3). Collected in declaration order;
  ## the ``repro_resources`` run-edge surface fills ``members`` from the
  ## resource addresses added inside the block so N2's lease bridge can
  ## resolve the group name to exactly its member addresses.

# ---------------------------------------------------------------------------
# Project-DSL-Composition M5 — Approach B active-build-context handle.
#
# Mirrors the v8 staged layer's `PackageBuildState` / `activeBuilds`
# (`tools/prototypes/v8/staged/package_catalog/project_package_dsl.nim`
# lines 42-129). Helper procs and unknown top-level Nim statements that
# reach typed-tool wrappers from OUTSIDE a literal `build:` block query
# this stack to find the active package frame; the `package` macro
# pushes a frame on entry to its lowered `build:` block and pops on exit.
#
# `ownerKind` distinguishes `"package"` (the build block sat directly at
# package top level — M1's symmetry rule) from artifact-owner kinds
# (`"executable"`, `"library"`, `"files"`, `"service"`). M5 only wires
# the package-owner shape; artifact-owner support follows in the
# M6 test-suite migration if needed.
# ---------------------------------------------------------------------------
type
  PackageBuildState* = ref object
    ownerKind*: string   ## "package" or "executable" / "library" / ...
    ownerName*: string   ## package name (or artifact ident when artifact-owned)
    packageName*: string ## the enclosing package — always set

    # ---------------------------------------------------------------
    # Spec-Implementation M3 — cross-cutting interface slots.
    #
    # Reprobuild-Standard-Library §"Cross-Cutting Interfaces" declares
    # four vtable-style interfaces (``TestRunner``, ``Toolchain``,
    # ``CrossTarget``, ``FeatureSet``). The interface types live in the
    # stdlib library (``libs/repro_dsl_stdlib/src/repro_dsl_stdlib/
    # interfaces/``) which depends on ``repro_project_dsl``, so the
    # slots are stored as ``RootRef`` here and the stdlib accessor
    # ``currentBuildContext()`` returns them with the proper interface
    # types. Recipes never read the raw ``RootRef`` form; they go
    # through the stdlib accessor. M4 (ct-test) plugs into
    # ``testRunner``; M5 (cross-compilation) plugs into ``toolchain``
    # and ``crossTarget``.
    #
    # When a slot is ``nil`` the stdlib accessor lazily installs the
    # stdlib default adapter (``defaultToolchain``,
    # ``defaultCrossTarget``, ``defaultTestRunner``,
    # ``defaultFeatureSet``) so recipes that don't opt into a variant
    # still get a working build context.
    # ---------------------------------------------------------------
    testRunnerSlot*: RootRef
    toolchainSlot*: RootRef
    crossTargetSlot*: RootRef
    crossTargetConsulted*: bool
    featureSetSlot*: RootRef
    lockFileSlot*: RootRef
      ## Named-Lock-Files NLF-M7 (§4.4) — the FIFTH slot, and deliberately a
      ## copy of the four above rather than a new mechanism.
      ##
      ## §4.4 corrects the stdlib spec's description of the build context
      ## ("four interface handles as Nim-typed fields") with what is actually
      ## here: one ``state`` field and four accessor procs over ``RootRef``
      ## slots, each lazily filling its slot, with matching setters. It then
      ## says where the lock file belongs: "**The lock file belongs in that
      ## same structure**, as a fifth ``lockFileSlot`` with a
      ## ``lockFile*(ctx)`` accessor and a ``setLockFile``. The accessor-proc
      ## shape makes this *cheaper* than the spec's 'typed fields' wording
      ## suggests, not harder: the slot pattern, the lazy fill, and the setter
      ## all already exist four times over — the fifth is a copy."
      ##
      ## ``RootRef`` for the same layering reason as the other four: the
      ## designation type is owned above this library, and the stdlib accessor
      ## in ``active_context.nim`` does the downcast.
      ##
      ## The slot is a MIRROR, not the authority. What the typed-tool wrappers
      ## resolve against is the designation stack in ``repro_lock_files``,
      ## because ``withLockFile`` (§4.4) and the per-call argument (§4.5) nest
      ## INSIDE one artifact's build body and a single slot cannot represent a
      ## region narrower than the frame that owns it. ``setLockFile`` writes
      ## both, so the two never disagree; the slot is what an author reads
      ## when they ask the context which lock file the ARTIFACT is under.
    toolchainSlotLockFile*: string
    crossTargetSlotLockFile*: string
      ## Named-Lock-Files NLF-M7 (§4.4) — the designation the lazily-filled
      ## toolchain / cross-target slot was resolved UNDER.
      ##
      ## §4.4's requirement is that the build context now carries "a lock file
      ## field that can differ between two regions of one build body". A slot
      ## filled once per frame cannot do that: the first `withLockFile` region
      ## would fill it and every later region in the same body would be served
      ## the first region's toolchain. That is not a cosmetic caching bug — it
      ## is the §4.9 shape again, a well-formed build emitting edges under a
      ## toolchain nobody designated, and it was found by the test rather than
      ## reasoned about, which is why the fields are recorded here rather than
      ## the invalidation being left implicit.
      ##
      ## Empty string is a legal designation and means "resolved with nothing
      ## designated". An ADAPTER-INSTALLED slot is marked with
      ## ``ExplicitSlotDesignation`` so a re-resolve never clobbers it: an
      ## adapter that wrote the slot directly is exercising the documented
      ## bypass and outranks the variant-driven default.

const ExplicitSlotDesignation* = "\x00explicit"
  ## Sentinel written into ``toolchainSlotLockFile`` /
  ## ``crossTargetSlotLockFile`` by ``setToolchain`` / ``setCrossTarget``. It
  ## cannot collide with a real lock-file name because a declared name is a
  ## Nim identifier and cannot contain a NUL.

var activeBuilds {.threadvar.}: seq[PackageBuildState]

var packageTargetObjectExemptions:
    Table[string, seq[TargetObjectExemption]]
  ## Per package: the object-check exemptions its recipe declared
  ## (``declareTargetObjectExemption``). Keyed by the owning package rather
  ## than the build frame, so an artifact frame nested in the package's
  ## ``build:`` carries them too.
var packageEmittedAction: Table[string, bool]
  ## Per package: whether it has emitted an action, after which a new
  ## exemption is refused -- the actions already emitted would not carry it.

proc beginBuildBlock*(packageName: string;
                      ownerKind = "package";
                      ownerName = ""): PackageBuildState {.dynOrStatic.} =
  ## Push a frame onto the active-build stack. Called by the lowered
  ## form of a `build:` block; `package` macro expansion wraps the
  ## user's build statements in a `try/finally` that pairs this with
  ## `endBuildBlock`. The returned handle is opaque to authors.
  result = PackageBuildState(
    ownerKind: ownerKind,
    ownerName: (if ownerName.len > 0: ownerName else: packageName),
    packageName: packageName)
  # The package's outermost frame starts its exemptions and its
  # "has emitted an action" seal afresh, so a second evaluation of the same
  # package in one process is not refused by the first one's seal.
  var outermost = true
  for frame in activeBuilds:
    if frame.packageName == packageName:
      outermost = false
      break
  if outermost:
    packageTargetObjectExemptions.del(packageName)
    packageEmittedAction.del(packageName)
  activeBuilds.add(result)

proc endBuildBlock*(state: PackageBuildState) {.dynOrStatic.} =
  ## Pop the matching frame. Safe to call with a stale handle — the
  ## stack is searched and the top-most matching frame is removed so
  ## an exception thrown across nested `build:` blocks unwinds cleanly.
  if activeBuilds.len == 0:
    return
  for i in countdown(activeBuilds.high, 0):
    if activeBuilds[i] == state:
      activeBuilds.delete(i)
      return
  # Fallback: just pop the top (shouldn't be reached in healthy code).
  activeBuilds.setLen(activeBuilds.len - 1)

proc currentBuildState*(): PackageBuildState {.dynOrStatic.} =
  ## Raises ``ValueError`` if no `build:` block is currently active.
  ## The error message names the typed tool only at the call site;
  ## here we surface a stable, traceable spelling.
  if activeBuilds.len == 0:
    raise newException(ValueError,
      "build DSL operation used outside an active build: block")
  activeBuilds[^1]

proc tryCurrentBuildState*(): PackageBuildState {.dynOrStatic.} =
  ## Returns nil instead of raising when no `build:` block is active.
  ## Helper-proc wrappers that want to surface a richer error use this
  ## and craft the message themselves.
  if activeBuilds.len == 0:
    return nil
  activeBuilds[^1]

proc enclosingBuildFrames*(): seq[PackageBuildState] {.dynOrStatic.} =
  ## The active `build:` frames of the innermost frame's package, innermost
  ## first: the top frame and every frame directly beneath it with the same
  ## `packageName` (an `executable` / `library` block nested in its
  ## package's build). Empty when no build block is active.
  if activeBuilds.len == 0:
    return
  let package = activeBuilds[^1].packageName
  for i in countdown(activeBuilds.high, 0):
    if activeBuilds[i].packageName != package:
      break
    result.add(activeBuilds[i])


const fs* = ReproFs()
const hcr* = ReproHcr()

when defined(reproProviderMode):
  var providerEvaluationInputRegistry: seq[GraphEvaluationInput] = @[]
  var currentProviderProjectRoot = ""
  var devEnvShellOpsRegistry: seq[DevEnvShellOp] = @[]
  var devEnvToolRegistry: seq[DevEnvToolRequirement] = @[]
  var devEnvActivityRegistry: seq[string] = @[]
  var devEnvTaskRegistry: seq[DevEnvTaskMetadata] = @[]
  var devEnvServiceRegistry: seq[DevEnvServiceMetadata] = @[]
  var devEnvDiagnosticRegistry: seq[DevEnvDiagnostic] = @[]

const
  BuildActionPayloadMagic = [byte(ord('R')), byte(ord('B')), byte(ord('A')),
    byte(ord('P'))]
  BuildActionPayloadVersion* = 43'u16
    ## v43: ``networkEscapeHatch`` -- a string appended after
    ## ``stateDependentPeak``: the edge's declared network escape hatch
    ## (Sandbox-And-Monitoring.md, "The declared network escape hatch").
    ## v42-and-earlier payloads decode with it empty, which declares none.
    ## v42: ``stateDependentPeak`` -- one strict sentinel byte appended after
    ## ``scratchEnv``: the action's tool keeps state that decides its peak,
    ## so RunQuota is asked not to cap it from its history. v41-and-earlier
    ## payloads decode with it false, which is how every action was capped
    ## before it.
    ## v41: ``scratchEnv`` -- the scratch-directory environment variables
    ## (Edge-Derived-Identities.md §3.4, decision 20; ReproOS M17 deliverable
    ## 12), a string list appended after ``isolateHostEnvironment``.
    ## v40-and-earlier payloads decode with the list empty, which is what
    ## every action declared before it.
    ## v40: ``isolateHostEnvironment`` -- one strict sentinel byte appended
    ## after ``packageToolIdentityRefKinds``. v39-and-earlier payloads
    ## decode as not isolated, which is how every action was launched
    ## before it.
    ## v39: ``packageToolIdentityRefs`` and its parallel
    ## ``packageToolIdentityRefKinds`` -- the tool references a ``shell``
    ## edge takes from its package's declaration, a string list and one
    ## strict enum byte per entry, appended after ``relocatable``.
    ## v38-and-earlier payloads decode with both empty, which is what every
    ## action declared before it carried.
    ## v38: ``relocatable`` -- one strict sentinel byte appended after
    ## ``canonicalWorkKey``. v37-and-earlier payloads decode as not
    ## relocatable, which is what every action declared before it.
    ## v37: ``canonicalWorkKey`` -- the key of the action's canonical work
    ## tree (Hermetic-Builds-And-Path-Independence.md §"Canonical work
    ## trees"), a string appended after ``envPassthrough``. v36-and-earlier
    ## payloads decode with it empty: the action gets no canonical tree,
    ## which is what every action declared before it.
    ## v36: ``envPassthrough`` -- the environment variables whose host value
    ## the action reads, keyed by name only (Filesystem-Policy-And-Observed-
    ## Inputs.md §"Declared And Passthrough Variables"), a string list
    ## appended after ``contentKeyedToolCaches``. v35-and-earlier payloads
    ## decode with the list empty, which is what every action declared
    ## before it.
    ## v35: ``contentKeyedToolCaches`` -- the content-keyed tool-owned caches
    ## the action reads (Tool-Owned-Caches.md §"Trust Boundary"), a string
    ## list appended after the width fields. v34-and-earlier payloads decode
    ## with the list empty, which is what every action declared before it.
    ## v34: Caching-Architecture D2 -- the action cache policy byte gains
    ## ``acfpUnstated`` as value 0 (the edge stated no policy), and the
    ## stated policies move up by one. A v9..v33 byte (0 timestamp,
    ## 1 checksum, 2 hybrid) decodes as the policy it named, never as
    ## unstated: an older payload's policy was resolved when it was written.
    ## v33: the action's width range and width flag (``cpuMinMilli``,
    ## ``cpuPreferredMilli``, ``widthFlag``), appended after the optional
    ## output candidates. v32-and-earlier payloads decode as unsized.
    ## v32: optional output candidates, appended after removeBeforeRun.
    ## v31: ``removeBeforeRun`` — declared outputs the engine removes before
    ## the action runs, a string list appended last.
    ## v30: ``scratchDirs`` — the action's scratch directories (BuildXL's pip
    ## temp directories), a string list appended last.
    ## v29: ``subToolRefs`` — the typed tool's own bare-name sub-tools
    ## (``cli: subTools ...``), a string list appended last.
    ## v28: Cache-Scope P3.4 — the ``fixedOutput`` edge attribute, one strict
    ## sentinel byte appended last.
    ## v27: the tool package's capture-breadth declaration
    ## (``BuildActionDependencyPolicy.captureBreadth``) — one strict sentinel
    ## byte for the ``MonitorCaptureBreadth`` ordinal, appended last within the
    ## dependency-policy record.
    ##
    ## WHY THE FIELD HAD TO BE ADDED HERE AND NOT ONLY TO THE LOWERED-GRAPH
    ## CACHE. This payload is the transport between the DSL and the engine, and
    ## EVERY provider graph node goes through it — ``actionPayload`` at
    ## ``runtime_provider.nim``'s ``gnkAction`` construction, and again at
    ## ``repro_cli_support.nim``'s ``lowerItem`` immediately before
    ## ``lowerGraphAction`` decodes it. A declaration this codec does not carry
    ## is therefore reset to the zero value before ``lowerDependencyPolicy``
    ## ever sees it, so ``monitorInterest`` answers ``FullInterest`` for every
    ## action however the tool package was written. Measured on the branch that
    ## introduced the field, through this codec: a policy declaring
    ## ``mcbOmitAmbientReads`` decoded as ``mcbFullCapture`` while the v25
    ## ``suppressMonitorShimSeed`` byte beside it survived — the declaration was
    ## expressible, compile-checked, round-tripped by the lowered-graph cache,
    ## and still unreachable.
    ##
    ## v26-AND-EARLIER PAYLOADS DECODE AS ``mcbFullCapture``, which is both the
    ## zero value and the correct legacy reading: a payload written before the
    ## declaration existed cannot have carried a narrowing, and full capture is
    ## the FAIL-SAFE direction — the cost of being wrong this way is records
    ## nobody reads, and the cost of the other way is a capture narrowed by
    ## nobody's decision that still grades ``mcComplete``.
    ##
    ## v26: Windows-Build-Correctness M6 — appends the TOOL's entropy
    ## blessing: one strict sentinel byte for the ``NonDeterminismPolicy``
    ## ordinal followed by the length-prefixed justification string.
    ## v25-and-earlier payloads decode as ``ndpUnblessed`` with an empty
    ## justification, which is the FAIL-CLOSED direction: a payload written
    ## before the blessing existed cannot have carried one, and reading a
    ## missing field as "blessed" would restore cache publication for every
    ## legacy artefact on the strength of a byte that was never written.
    ##
    ## NOTE ON THE NUMBER. The blessing was developed as "v24" on a branch
    ## that had not yet seen v24/v25 land on mainline, and v24 was taken —
    ## by a DIFFERENT change, to the dependency policy. Two incompatible
    ## layouts cannot share a version, so the blessing moved to v26 rather
    ## than either side renumbering the other's published records. A record
    ## written as "v24" by that pre-merge branch is not readable here and
    ## does not pretend to be: it fails the trailing-bytes check at the end
    ## of ``decodeBuildActionPayload`` with a structured error, so the only
    ## cost is a cache miss for anyone who ran the branch locally.
    ##
    ## v25: the dependency policy REPLACES v24's two trailing fields
    ## (``trustedInputs`` + ``trustedReason``, the removed
    ## ``bdpTrustedDeclaredInputs`` payload) with a single trailing
    ## ``suppressMonitorShimSeed`` byte.
    ##
    ## A version bump rather than leaving the removed fields dead-but-parsed,
    ## because this encoding is append-only WITH per-version gates rather than
    ## self-describing: a v24 record on disk carries those two fields, and a
    ## reader that stopped consuming them would leave ``pos`` short and
    ## misparse every field after the policy. So v24 records are still read,
    ## and their two fields read and discarded; only v25-and-later records
    ## carry the new byte. (Forward-incompatibility is the usual kind: a v24
    ## binary refuses a v25 record outright at the version check rather than
    ## misreading it.)
    ##
    ## v24: appended ``trustedInputs`` + ``trustedReason`` to the dependency
    ## policy. REMOVED at v25 along with the policy kind they served.
    ##
    ## v23: appends the platform role parallel to each tool-identity
    ## reference. v22-and-earlier payloads decode with an empty list and
    ## retain the legacy build-dependency default.
    ##
    ## v22: M9.R.75 — R6 (source-write reject) + R7 (double-write
    ## reject) per-action write-scope declaration. Appends two
    ## length-prefixed string seqs: ``declaredOutputs`` (write roots
    ## the engine's ``validateGraph`` pairwise-intersection pass grades
    ## against R7) followed by ``readOnlyRoots`` (nominally-read-only
    ## roots the engine's R6 enforcement layer grades writes against).
    ## v21-and-earlier payloads decode with both seqs empty so the R6/R7
    ## enforcement passes no-op for legacy artefacts — behaviour is
    ## byte-identical to the pre-M9.R.75 state until a recipe (or a
    ## convention emitter) explicitly opts into declaring its write
    ## scope.
    ##
    ## v21: M9.R.74 — canonical execution root (R2) per-action
    ## declaration. Appends one byte for ``ActionCwdKind`` (0..4) plus a
    ## length-prefixed ``cwdCustomPath`` string. v20-and-earlier
    ## payloads decode with ``cwdKind = acwdRecipeRoot`` (the enum's
    ## zero value) and ``cwdCustomPath = ""`` so every legacy artefact
    ## rolls forward to the legacy-recipe-root behaviour byte-for-byte
    ## — the engine's spawn-time CWD is byte-identical to the
    ## pre-M9.R.74 hardcoded ``cwd = projectRoot`` on every non-
    ## ``inlineExecCall`` path.
    ##
    ## v20: M9.R.34 — appends a length-prefixed string holding the
    ## recipe-file content digest (sha256 hex; empty string when no
    ## recipe file resolves under the active provider's project
    ## root). The engine-side lowering in
    ## ``repro_cli_support.lowerGraphAction`` includes the encoded
    ## ``node.payload`` bytes in every ``fingerprintText`` it
    ## composes, so a change to the recipe file automatically buses
    ## the action's local ``weakFingerprint``. v19-and-earlier
    ## payloads decode with the field empty so the engine still
    ## fingerprints them, but recipe-edit invalidation isn't active
    ## for actions emitted before the upgrade.
    ##
    ## v19: Windows-System-Resources Phase E — appends a single
    ## ``requiresElevation`` sentinel byte (0/1) carrying the new edge
    ## attribute that routes elevated edges through the privileged
    ## broker instead of the engine's direct fork path. v18-and-
    ## earlier payloads decode with ``requiresElevation = false`` so
    ## every legacy artefact takes the non-elevated fork path —
    ## byte-identical engine behaviour to today.
    ##
    ## v17: M9.N Batch B — appends a length-prefixed string array of
    ## ``BuildAction.toolIdentityRefs`` so the engine can resolve each
    ## referenced tool through the catalog at fork time and prepend
    ## the resolved binary directory to the action's ``PATH``. v16-and-
    ## earlier payloads decode with an empty ``toolIdentityRefs`` slice
    ## (the engine's resolver block is a no-op) so legacy artefacts
    ## round-trip without behaviour change.
    ##
    ## v16: M9.L.4-refactor Step B — appends an optional
    ## ``BuildAction.publishToBinaryCache`` flag plus an optional
    ## ``cacheEntryIdentity: CacheEntryIdentity`` tuple so the engine's
    ## binary-cache publisher hook can fire after a successful install /
    ## stage-copy edge produced by the from-source conventions. v15-and-
    ## earlier payloads decode with both fields at their inert defaults
    ## (``false`` + ``none``) so the engine's hook is a no-op for legacy
    ## artefacts.
    ##
    ## v15: MR16 — the dependency-policy section's single
    ## ``depfile: string`` is replaced by ``depfiles: seq[string]``
    ## carrying zero or more paths (each may be a literal or a glob
    ## the engine expands at evidence-collection time). Backward
    ## compatibility: v14 and earlier payloads (single string field)
    ## decode by lifting the one string into a one-element seq when
    ## non-empty.
    ##
    ## v14: MR10 — appends a length-prefixed list of
    ## ``(name: string, value: string)`` env-var entries carrying the
    ## per-edge env injections from the typed-tool wrapper's
    ## ``extraEnv`` parameter. Empty for legacy recipes; v13 and
    ## earlier payloads decode with no env entries, preserving
    ## byte-for-byte round-trip semantics for older artifacts.
    ##
    ## v13: Recipe-Val M8 — appends an ``outputTag: string`` field
    ## carrying the Nix-style package-output discriminator. Empty
    ## string means "contributes to the default ``out`` output,"
    ## which the closure walker treats identically to the explicit
    ## ``"out"`` value so v12-and-earlier payloads round-trip
    ## losslessly under the default-output rule.
    ##
    ## v12: Typed-Outputs M1 — appends a length-prefixed list of
    ## ``BuildActionTypedOutput`` entries after ``targetNames``. Each
    ## entry serialises ``fieldName: string``, ``types: seq[string]``,
    ## ``path: string`` so engine consumers can identify typed
    ## outputs (e.g. ``TestBinary``) without re-parsing the DSL.
    ## v11 payloads decode with an empty ``typedOutputs`` list.
    ##
    ## v11: Named-Targets M1 — appended ``targetNames: seq[string]``
    ## after the action cache policy. Older payloads (v1..v10) decode
    ## with an empty ``targetNames`` list.
  BuildTargetPayloadMagic = [byte(ord('R')), byte(ord('B')), byte(ord('T')),
    byte(ord('P'))]
  BuildTargetPayloadVersion = 5'u16
    ## v5: adds ``btkTarget`` (2) to the ``kind`` byte's legal values so a
    ## plain ``target("name", handle)`` rename stays distinguishable from a
    ## one-member ``aggregate(...)`` grouping. The LAYOUT is unchanged from
    ## v4 — only the byte's range grows — but the version is bumped anyway,
    ## and the reason is a measured one: a provider compiled from this tree
    ## writes ``kind = 2`` into a snapshot that an engine built before this
    ## change then reads, and without the bump its decoder reports "invalid
    ## build target kind in build target payload" — a message that describes
    ## a corrupt payload rather than a newer one. With the bump the same
    ## mismatch says "unsupported build target payload version", which names
    ## what is actually wrong. v1..v4 payloads still decode unchanged.
    ##
    ## v3: Spec-Implementation M5 — appends the ``kind`` byte distinguishing
    ## ``btkAggregate`` (0) from ``btkCollection`` (1) so the registry
    ## split is preserved when payloads round-trip through the engine
    ## artifact path. v1 / v2 payloads decode with the default
    ## ``btkAggregate`` discriminator (backward-compatible per
    ## Build-Graph-Collections.md §"Persistence and the Target-Export
    ## Table"'s v1 decoder rule).
    ##
    ## v2: Named-Targets M1 — appends ``sourceFile`` + ``sourceLine`` so
    ## collision diagnostics from the target-export table can cite the
    ## explicit ``target "name", handle`` call site. v1 payloads decode
    ## with empty source-location strings.
  BuildPoolPayloadMagic = [byte(ord('R')), byte(ord('B')), byte(ord('P')),
    byte(ord('L'))]
  BuildPoolPayloadVersion = 1'u16
  TargetExportTablePayloadMagic = [byte(ord('R')), byte(ord('T')),
    byte(ord('E')), byte(ord('T'))]
    ## Named-Targets M1: tag for the project-scoped target-export table
    ## payload carried as a metadata node on the GraphFragment.
  CertificateExportTablePayloadMagic = [byte(ord('R')), byte(ord('C')),
    byte(ord('E')), byte(ord('T'))]
    ## Test-Certificates TC-9a: tag for a package's certificate-export
    ## table, carried as a metadata node beside the target-export table.
  CertificateExportTablePayloadVersion = 1'u16
  TargetExportTablePayloadVersion = 3'u16
    ## Spec-Implementation M5: schema bump per
    ## Build-Graph-Collections.md §"Persistence and the Target-Export
    ## Table". v2 expands the per-row ``kind`` enumeration from
    ## ``{implicit, explicit}`` to ``{implicit, explicit, aggregate,
    ## collection}``. v1 payloads still decode through the same code
    ## path because the v1 decoder only saw bytes 0 / 1; the v2
    ## decoder accepts bytes 0..3 (the M5 additions hold discriminator
    ## bytes 2 / 3). The metadata-node stable-name string is
    ## ``reprobuild.target-export-table.v1`` for v1 emissions and
    ## ``reprobuild.target-export-table.v2`` for v2 emissions; the
    ## aggregator at ``aggregateTargetExportTable`` recognises both.
    ##
    ## Named-Runnable-Edges N0: v3 adds the ``tekRunEdge`` discriminator
    ## byte (4) plus two trailing per-row fields — ``runArgs`` and the
    ## ``consumes`` ``RunEdgeLease`` list — that only ``run "name", ...``
    ## rows populate. v3 writes those trailing fields for EVERY row; a
    ## row that is not a run-edge emits two empty seqs, so a table that
    ## uses none of the N0 surfaces encodes to the same logical shape it
    ## did at v2 (only the version word + the empty trailers differ).
    ## v1/v2 payloads still decode through the same reader — the trailing
    ## fields default to empty when the on-disk version is < 3.

proc resetPackageRegistry*() {.dynOrStatic.} =
  registry.setLen(0)

proc registerPackageDef*(pkg: PackageDef) {.dynOrStatic.} =
  registry.add(pkg)

proc registeredPackages*(): seq[PackageDef] {.dynOrStatic.} =
  registry

proc registerPackageNativeTool*(packageName, sourceFile: string; sourceLine: int;
                                toolUse: PackageUseDef): bool {.dynOrStatic.} =
  ## Constructor metadata may add build-platform tools before any build body
  ## runs. Preserve explicit constraints and keep host/runtime roles separate.
  var found = false
  for pkg in registry.mitems:
    if pkg.packageName != packageName or pkg.sourceFile != sourceFile or
        pkg.sourceLine != sourceLine:
      continue
    found = true
    var alreadyDeclared = false
    for useDef in pkg.nativeBuildDeps:
      if useDef.packageSelector == toolUse.packageSelector and
          useDef.gateVariant.len == 0:
        alreadyDeclared = true
        break
    if alreadyDeclared:
      continue
    var locatedUse = toolUse
    locatedUse.sourceFile = pkg.sourceFile
    locatedUse.sourceLine = pkg.sourceLine
    pkg.nativeBuildDeps.add(locatedUse)
    # One declaration can be instantiated through multiple sibling shims.
    result = true
  if not found:
    raise newException(ValueError,
      "cannot register a native tool for unknown package declaration " &
      packageName & " at " & sourceFile & ":" & $sourceLine)

proc registeredRuntimeLibraries*(packageName: string):
    seq[RuntimeLibraryDef] {.dynOrStatic.} =
  ## Every ``runtimeLibrary`` declaration for ``packageName``, in source order
  ## and unfiltered — including entries for other platforms. Returns the empty
  ## seq for a package that declares none, so a caller need not know whether
  ## the package opted into the surface.
  for pkg in registry:
    if pkg.packageName == packageName:
      return pkg.runtimeLibraries
  @[]

proc runtimeLibraryMatchesHost*(lib: RuntimeLibraryDef;
                                hostCpu, hostOs: string): bool =
  ## Empty (or ``any``) cpu / os means "every host". ``darwin`` and ``macos``
  ## are aliases because the DSL parser accepts both spellings.
  ##
  ## Deliberately mirrors ``matchesHostPlatform`` in
  ## ``repro_tool_profiles`` — the rule for a ``runtimeLibrary`` slice must be
  ## the same one that picks a ``tarball`` slice, or a package could resolve
  ## its provisioning from one arm and its library directory from another.
  ## The host tokens are parameters rather than read from `defined()` here so
  ## the rule can be tested for a host other than the one running the test.
  let cpuNorm = lib.cpu.toLowerAscii()
  let cpuOk = cpuNorm.len == 0 or cpuNorm == "any" or
    cpuNorm == hostCpu.toLowerAscii()
  let osNorm = lib.os.toLowerAscii()
  let hostOsNorm = hostOs.toLowerAscii()
  let osOk = osNorm.len == 0 or osNorm == "any" or
    osNorm == hostOsNorm or
    (hostOsNorm == "macos" and osNorm == "darwin") or
    (hostOsNorm == "darwin" and osNorm == "macos")
  cpuOk and osOk

# ---------------------------------------------------------------------------
# PMC-1 — package-level ``platforms:`` (declared availability)
# ---------------------------------------------------------------------------
#
# These are plain (non-``dynOrStatic``) procs on purpose: the ``package``
# macro's arm lint calls them at COMPILE time from the Nim VM, and a
# ``dynOrStatic`` proc has its body replaced by ``discard`` in the dynamic
# provider mode, which the VM cannot execute. They are also cheap and pure,
# so there is nothing to gain from routing them through the shared DLL.

const
  KnownPlatformCpuTokens* = ["any", "x86_64", "aarch64", "x86"]
    ## PMC-1: the CPU vocabulary a ``platforms:`` entry may name. The same
    ## four the ``PlatformCpu`` enum carries — microarchitecture levels
    ## (``x86-64-v2``…) are PMC-2 and are NOT accepted here, so an author who
    ## writes one gets a refusal now rather than a silently-ignored token.
  KnownPlatformOsTokens* = ["any", "windows", "linux", "macos", "darwin"]
    ## PMC-1: the OS vocabulary. ``darwin`` is an accepted alias of ``macos``
    ## because the per-arm ``os =`` setter accepts both and a second spelling
    ## rule would be a trap.

proc canonicalPlatformOsToken*(text: string): string =
  ## Fold the accepted OS spellings onto one. ``darwin`` -> ``macos``.
  let lowered = text.toLowerAscii()
  if lowered == "darwin" or lowered == "osx": "macos" else: lowered

proc canonicalPlatformCpuToken*(text: string): string =
  let lowered = text.toLowerAscii()
  case lowered
  of "amd64", "x64": "x86_64"
  of "arm64": "aarch64"
  of "i386", "i686": "x86"
  else: lowered

proc parsePlatformConstraintToken*(text: string):
    tuple[ok: bool; cpu: string; os: string] =
  ## Parse one ``platforms:`` entry into its (cpu, os) coordinate.
  ##
  ## Accepts a bare OS token (``windows``), a bare CPU token
  ## (``aarch64``), or a ``<cpu>-<os>`` pair (``x86_64-windows``). Empty
  ## strings mean "any" on that axis. Kept in lockstep with
  ## ``repro_dsl_stdlib/packages_schema.parsePackagePlatformToken``, which
  ## is the same grammar on the resolver side; the two are separate because
  ## the DSL layer must not depend on the stdlib layer.
  let trimmed = text.strip()
  let cut = trimmed.rfind('-')
  if cut > 0 and cut + 1 < trimmed.len:
    let cpuPart = canonicalPlatformCpuToken(trimmed[0 ..< cut])
    let osPart = canonicalPlatformOsToken(trimmed[cut + 1 .. ^1])
    if cpuPart in KnownPlatformCpuTokens and osPart in KnownPlatformOsTokens:
      return (true, cpuPart, osPart)
  let asOs = canonicalPlatformOsToken(trimmed)
  if asOs.len > 0 and asOs != "any" and asOs in KnownPlatformOsTokens:
    return (true, "any", asOs)
  let asCpu = canonicalPlatformCpuToken(trimmed)
  if asCpu.len > 0 and asCpu != "any" and asCpu in KnownPlatformCpuTokens:
    return (true, asCpu, "any")
  if trimmed.len == 0 or trimmed.toLowerAscii() == "any":
    return (true, "any", "any")
  (false, "", "")

# ---------------------------------------------------------------------------
# The `platforms` vocabulary.
#
# These are ordinary `const`s, not identifiers a macro reads as text. That is
# the whole point: `windows` resolves, a typo is an undeclared-identifier error
# from the compiler with the right caret, go-to-definition works, and
# `platforms someComputedSeq` needs no second code path.
#
# They are injected into the EXPRESSION'S scope rather than exported at module
# level. `import repro_project_dsl` must not put a symbol named `windows` (or
# `linux`, or `x86_64`) into every consumer's namespace -- that trades one
# surprise for a worse one. `withPlatformVocabulary` opens the scope for
# exactly as long as the expression needs it.
#
# See `DSL-Macro-Authoring-Guide.md` in reprobuild-specs.
# ---------------------------------------------------------------------------

template withPlatformVocabulary*(body: untyped): untyped =
  ## Evaluate `body` in a scope where the platform vocabulary is bound.
  ##
  ## `{.inject.}` is what makes the names visible to the caller's expression;
  ## without it they would be private to this template's own scope and the
  ## author's `windows` would resolve to nothing -- silently, because the
  ## error would be about the identifier rather than about the technique.
  block:
    const
      any {.inject, used.} = PlatformConstraint(cpu: "any", os: "any")
      windows {.inject, used.} = PlatformConstraint(cpu: "any", os: "windows")
      linux {.inject, used.} = PlatformConstraint(cpu: "any", os: "linux")
      macos {.inject, used.} = PlatformConstraint(cpu: "any", os: "macos")
      x86_64 {.inject, used.} = PlatformConstraint(cpu: "x86_64", os: "any")
      aarch64 {.inject, used.} = PlatformConstraint(cpu: "aarch64", os: "any")
      x86 {.inject, used.} = PlatformConstraint(cpu: "x86", os: "any")
    body

template withToolProvisioningVocabulary*(body: untyped): untyped =
  ## Evaluate `body` in a scope where the tool-provisioning vocabulary is
  ## bound, so `defaultToolProvisioning <expr>` is an ordinary Nim expression.
  ##
  ## Same technique and the same reasons as `withPlatformVocabulary` above: the
  ## modes are `const`s the author's code refers to, so `tarbal` is an
  ## undeclared-identifier error from the compiler rather than a string that
  ## reaches a macro and gets rejected -- or worse, does not.
  ##
  ## What this buys beyond a tidier spelling is that the MODE CAN BE COMPUTED.
  ## Nim evaluates the expression before stage 2 ever sees it, so
  ##
  ##     defaultToolProvisioning(when defined(windows): tarball else: nix)
  ##
  ## works with no second code path -- the macro receives "tarball" or "nix"
  ## and cannot tell how the author arrived at it. A recipe no longer has to
  ## pick one mode for every host it runs on.
  ##
  ## The values are plain strings rather than a distinct type so that the
  ## pre-existing literal form, `defaultToolProvisioning "path"`, keeps
  ## working unchanged: both spellings bind the same `static string`.
  ##
  ## Nothing reachable from here may `raise` -- see the note below on
  ## `tryConstExpr` swallowing exceptions under a `static` parameter. These are
  ## bare consts with no helper call precisely so there is nothing that could.
  block:
    const
      path {.inject, used.} = "path"
      nix {.inject, used.} = "nix"
      tarball {.inject, used.} = "tarball"
      scoop {.inject, used.} = "scoop"
      fromSource {.inject, used.} = "from-source"
    body

func usesSelectorOf*(constraint: string): string =
  ## First token of a dependency constraint ("git >=2" -> "git").
  ##
  ## TOTAL by construction -- no `raise`, no `doAssert`, empty input gives "".
  ## It is reachable from a staged expression bound to a `static` parameter,
  ## where an unhandled exception would be swallowed and the wrong value
  ## accepted rather than failing the compile.
  let parts = constraint.strip().splitWhitespace()
  if parts.len == 0: "" else: parts[0]

func packageUseEntry*(constraint: string; policyPath: seq[string];
                      sourceFile: string; sourceLine: int;
                      gateVariant, gateValue, depKind: string): PackageUseDef =
  ## Build one dependency entry from a constraint known only at compile time.
  ##
  ## The lowering bakes literals directly, but an entry written as a `const`
  ## or any other expression has no string for the macro to read -- the
  ## compiler produces it. This is the seam where such an entry becomes a
  ## record, and like the above it must stay total.
  PackageUseDef(
    rawConstraint: constraint,
    packageSelector: usesSelectorOf(constraint),
    executableName: usesSelectorOf(constraint),
    policyPath: policyPath,
    sourceFile: sourceFile,
    sourceLine: sourceLine,
    gateVariant: gateVariant,
    gateValue: gateValue,
    depKind: depKind)

const NoPackageUses*: seq[PackageUseDef] = @[]
  ## Stage-1 default for a package that declares no dependency block.

const NoToolProvisioning* = ""
  ## Stage-1 default for a package that declares no `defaultToolProvisioning`.
  ## Distinct from every valid mode, so stage 2 can tell "not declared" from
  ## "declared as something" without a second flag.

const
  PlatformAxisConflict* = "!conflict:"
    ## Marks an axis narrowed to two incompatible values (`x86_64 * aarch64`).
    ## The two values follow, separated by `|`.
  PlatformAxisUnknown* = "!unknown:"
    ## Marks an axis built from a token `parsePlatformConstraintToken` does
    ## not recognise. The offending token follows.

# NEVER `raise` from anything reachable from one of these -- measured, not
# assumed. It would NOT fail the compile.
#
# `platforms <expr>` is evaluated to bind a `static` parameter, and the
# compiler does that through `tryConstExpr`, which suppresses diagnostics and
# disables the error-count abort. An unhandled VM exception therefore stops
# nothing: the exception is raised (a `try`/`except` inside the callee still
# catches it), but when it goes unhandled it is DROPPED and the VM resumes at
# the next instruction. The callee runs to completion and whatever it returns
# is accepted. Measured on Nim 2.2.8:
#
#   platforms [platform("totally-bogus-token")]   -> compiled clean,
#                                                    recorded (any, any)
#
# which is the worst possible outcome -- a package silently declared
# available EVERYWHERE because its declaration was malformed.
#
# This is upstream nim-lang/Nim#22623 (open since 2023). It is NOT specific to
# macros or to this DSL: plain procs and templates with `static` parameters
# swallow identically, and no compiler flag changes it. The reason the same
# expression assigned to a `const` DOES fail is only that a `const` is later
# evaluated for real, outside the gag. See
# `reprobuild-specs/upstream-bugs/nim-static-arg-swallows-raise/`.
#
# So these functions are TOTAL. An invalid combination produces a value that
# says so, and `applyResolvedPlatforms` (macros_a) rejects it with
# `error(msg, stmt)` at the author's line -- which is a better diagnostic
# anyway, since a raised ValueError points at this file rather than at theirs.

func narrowPlatformAxis*(a, b: string): string =
  ## Intersect one axis of two constraints. Total: a contradiction becomes a
  ## `PlatformAxisConflict` value rather than an exception.
  let aVal = if a.len == 0: "any" else: a
  let bVal = if b.len == 0: "any" else: b
  if aVal == "any": bVal
  elif bVal == "any": aVal
  elif aVal == bVal: aVal
  else: PlatformAxisConflict & aVal & "|" & bVal

func `*`*(a, b: PlatformConstraint): PlatformConstraint =
  ## Narrow a constraint by another: `x86_64 * windows`.
  ##
  ## `*` because the operation IS set intersection, and Nim already spells
  ## intersection `*` for `set` and `HashSet`. `x86_64` denotes every x86_64
  ## host, `windows` every Windows host, and the pair is the hosts in both --
  ## so the operator is chosen from the semantics rather than picked for
  ## looks. (An `on` infix would read better still, but Nim has no
  ## identifier infixes: `x86_64 on windows` parses as `x86_64(on(windows))`
  ## and fails with a message about the wrong thing entirely.)
  PlatformConstraint(
    cpu: narrowPlatformAxis(a.cpu, b.cpu),
    os: narrowPlatformAxis(a.os, b.os))

func platform*(token: string): PlatformConstraint =
  ## The escape hatch: build a constraint from a `<cpu>-<os>` token.
  ##
  ## Exists for the case a const cannot cover -- a token assembled at compile
  ## time, or one read from data. Prefer the consts, which cannot be
  ## misspelled; this one can, so an unrecognised token becomes a
  ## `PlatformAxisUnknown` value that fails the declaration by name.
  let parsed = parsePlatformConstraintToken(token)
  if parsed.ok:
    PlatformConstraint(cpu: parsed.cpu, os: parsed.os)
  else:
    PlatformConstraint(cpu: PlatformAxisUnknown & token, os: "any")

func toConstraintDefs*(items: openArray[PlatformConstraint]):
    seq[PlatformConstraintDef] =
  ## Lower evaluated constraints into the stored model.
  for it in items:
    result.add(PlatformConstraintDef(cpu: it.cpu, os: it.os))

func toConstraintDefs*(item: PlatformConstraint): seq[PlatformConstraintDef] =
  ## Single-constraint overload, so `platforms windows` works without the
  ## author having to remember brackets for the one-platform case.
  @[PlatformConstraintDef(cpu: item.cpu, os: item.os)]

const NoPlatformConstraints*: seq[PlatformConstraintDef] = @[]
  ## What stage 1 passes to stage 2 when the package declared no `platforms`
  ## expression at all.
  ##
  ## A distinct SENTINEL is not needed: stage 2 also receives the body and can
  ## see for itself whether a `platforms` statement is present, so "declared
  ## the empty set" and "never declared" stay distinguishable -- which
  ## `PackageDef.platformsDeclared` documents as the difference that must not
  ## be lost.

proc platformConstraintMatchesHost*(constraint: PlatformConstraintDef;
                                    hostCpu, hostOs: string): bool =
  ## Does ``(hostCpu, hostOs)`` fall inside one declared coordinate?
  ## Empty / ``any`` on either side matches, for the same fail-open reason
  ## ``runtimeLibraryMatchesHost`` gives.
  let cpuNorm = canonicalPlatformCpuToken(constraint.cpu)
  let hostCpuNorm = canonicalPlatformCpuToken(hostCpu)
  let cpuOk = cpuNorm.len == 0 or cpuNorm == "any" or
    hostCpuNorm.len == 0 or hostCpuNorm == "any" or cpuNorm == hostCpuNorm
  let osNorm = canonicalPlatformOsToken(constraint.os)
  let hostOsNorm = canonicalPlatformOsToken(hostOs)
  let osOk = osNorm.len == 0 or osNorm == "any" or
    hostOsNorm.len == 0 or hostOsNorm == "any" or osNorm == hostOsNorm
  cpuOk and osOk

proc declaredPackagePlatforms*(packageName: string):
    tuple[declared: bool; platforms: seq[PlatformConstraintDef];
          message: string] =
  ## PMC-1 registry accessor: the explicit ``platforms:`` declaration for
  ## ``packageName``, or ``declared = false`` when the package did not write
  ## one (or is not registered in this process at all).
  ##
  ## Fail-open on an unregistered name is deliberate: the resolver consults
  ## this before walking the adapter chain, and a package whose recipe module
  ## simply was not imported must keep resolving the way it did before PMC-1
  ## rather than become unavailable everywhere.
  for pkg in registry:
    if pkg.packageName == packageName and pkg.platformsDeclared:
      return (true, pkg.declaredPlatforms, pkg.platformsMessage)
  (false, @[], "")

proc selectRuntimeLibraries*(packageName, hostCpu, hostOs: string):
    seq[RuntimeLibraryDef] {.dynOrStatic.} =
  ## The declarations that apply to the given host, in source order.
  ##
  ## Returns ALL matching entries rather than the first: a package may provide
  ## several libraries on one platform. Where two entries share a name and both
  ## match, source order wins, matching the "first entry whose constraints
  ## match" rule the tarball resolver uses.
  for lib in registeredRuntimeLibraries(packageName):
    if runtimeLibraryMatchesHost(lib, hostCpu, hostOs):
      result.add(lib)

type
  RuntimeLibraryResolution* = object
    ## The outcome of joining a consumer's runtime dependencies to the
    ## producers' ``runtimeLibrary`` declarations.
    dirs*: seq[string]
      ## Absolute directories the loader must be able to search, in dependency
      ## declaration order and deduplicated. This is what populates
      ## ``LaunchPlan.runtimeLibraryDirs``.
    unresolved*: seq[string]
      ## Dependencies that declare a runtime library for this host but whose
      ## prefix the caller could not supply.
      ##
      ## Reported rather than skipped, deliberately. Silently omitting a
      ## directory produces a launcher that looks complete and fails at load
      ## time with the same "could not load: clingo.dll" this whole model
      ## exists to prevent — the original bug, moved to a new place. The caller
      ## decides whether that is fatal; it does not get to not know.
    providedNone*: seq[string]
      ## Dependencies that resolved fine but declare no runtime library for
      ## this host. Not an error and usually not interesting — an ordinary tool
      ## dependency looks exactly like this — but surfaced so a caller
      ## debugging a missing directory can tell "declared nothing" apart from
      ## "could not be found".

proc resolveRuntimeLibraryDirs*(runtimeDepSelectors: openArray[string];
                                hostCpu, hostOs: string;
                                prefixOf: proc(packageName: string): string
                                  {.raises: [].}):
    RuntimeLibraryResolution =
  ## Join the consumer side (``runtimeDeps:``) to the producer side
  ## (``runtimeLibrary``), yielding the directories a launcher must make
  ## searchable.
  ##
  ## The join answers "which runtime dependencies are LIBRARIES?" without a
  ## heuristic: a dependency contributes a directory exactly when the package
  ## providing it declares a ``runtimeLibrary`` matching this host. A tool
  ## dependency declares none and contributes none. This matters because
  ## ``runtimeDeps:`` is documented as carrying "tools/libraries" together, and
  ## guessing from the name would be both unreliable and invisible when wrong.
  ##
  ## ``prefixOf`` returns the realized prefix for a package, or the empty
  ## string when it is not realized. It is a parameter rather than a direct
  ## registry read so this stays a pure function: the realization layer lives
  ## in another library, and inverting the dependency would make the join
  ## untestable without a store.
  ##
  ## Order follows the consumer's declaration order, which the spec requires
  ## of the resulting search path ("prepend-only and never wider than
  ## runtimeLibraryDirs"). Duplicates are dropped, keeping the first
  ## occurrence — two dependencies sharing a prefix is normal, and a repeated
  ## directory would widen nothing but would make the plan harder to read.
  for selector in runtimeDepSelectors:
    if selector.len == 0:
      continue
    let declared = selectRuntimeLibraries(selector, hostCpu, hostOs)
    if declared.len == 0:
      if selector notin result.providedNone:
        result.providedNone.add(selector)
      continue
    let prefix = prefixOf(selector)
    if prefix.len == 0:
      if selector notin result.unresolved:
        result.unresolved.add(selector)
      continue
    for lib in declared:
      # A `dir` of "." means the loadable artifact sits at the prefix root —
      # the flat-zip layout. Joining "." would produce a path ending in "/.",
      # which works but reads badly in a plan a human has to audit.
      let dir =
        if lib.dir.len == 0 or lib.dir == ".": prefix
        else: prefix & "/" & lib.dir
      if dir notin result.dirs:
        result.dirs.add(dir)

proc resetProvisioningContributionRegistry*() {.dynOrStatic.} =
  provisioningContributionRegistry.setLen(0)

proc registerProvisioningContributionDef*(
    contribution: ProvisioningContributionDef) {.dynOrStatic.} =
  provisioningContributionRegistry.add(contribution)

proc registeredProvisioningContributions*():
    seq[ProvisioningContributionDef] {.dynOrStatic.} =
  provisioningContributionRegistry

var resourceTypeInterfaceRegistry: seq[ResourceTypeInterfaceDef] = @[]
  ## RP4 (Provider-Runtime-Protocol-v1 §5): module-global set of resource
  ## types declared via the ``resourceType`` macro, collected for
  ## interface lifting. A plain global (mirror of ``registry``), NOT a
  ## threadvar: the DSL body evaluates on one thread and the interface
  ## extractor reads it on the same thread. Resource types are declared
  ## at module scope (like ``registerResourceProvider``), not lexically
  ## inside a ``package`` block, so the interface extractor folds the
  ## whole registry into the enclosing project's interface.

proc resetResourceTypeInterfaceRegistry*() {.dynOrStatic.} =
  resourceTypeInterfaceRegistry.setLen(0)

proc registerResourceTypeInterface*(def: ResourceTypeInterfaceDef)
    {.dynOrStatic.} =
  ## Append one resource-type interface record. Emitted by the
  ## ``resourceType`` macro alongside the ``registerResourceProvider`` /
  ## ``registerExtension`` / typed-wrapper emissions.
  resourceTypeInterfaceRegistry.add(def)

proc registeredResourceTypeInterfaces*(): seq[ResourceTypeInterfaceDef]
    {.dynOrStatic.} =
  ## The resource-type interface records collected so far, in
  ## declaration order. Consumed by ``toProjectInterface``.
  resourceTypeInterfaceRegistry

var activityInterfaceRegistry: seq[ActivityInterfaceDef] = @[]
  ## Shared-Development-Services L3: module-global set of exported dev-env
  ## activity SIGNATURES, collected for interface lifting. Shape taken
  ## from ``resourceTypeInterfaceRegistry`` above, with one deliberate
  ## difference: each record carries its own ``packageName``, because
  ## activities ARE declared lexically inside a ``package`` block and the
  ## extractor can therefore attribute them exactly rather than folding
  ## the whole registry into whichever project is being lifted.
  ##
  ## Populated at MODULE INIT, outside the ``when defined(reproProviderMode)``
  ## guard that wraps ``devEnv<Pkg>Package()``. That placement is
  ## load-bearing and was measured: in interface mode the dev-env proc is
  ## not even compiled, so a registration emitted inside its body would
  ## never run and the lift would carry nothing.

var serviceInterfaceRegistry: seq[ServiceInterfaceDef] = @[]
  ## Shared-Development-Services L3: the service half of the same lift.
  ## See ``activityInterfaceRegistry``.

proc resetActivityInterfaceRegistry*() {.dynOrStatic.} =
  activityInterfaceRegistry.setLen(0)

proc registerActivityInterface*(packageName: string;
                                def: ActivityInterfaceDef) {.dynOrStatic.} =
  ## Append one activity signature. Emitted by the ``package`` macro's
  ## dev-env walker at module scope, once per constructor-shaped
  ## ``activity``. Re-registration of the same (package, name) pair
  ## REPLACES the earlier record rather than appending a second one: a
  ## module whose ``package`` block is expanded twice (``include``d by a
  ## sibling shim, which is how ``usesImportCode`` consumes a workspace
  ## producer) would otherwise lift every activity twice and move the
  ## interface fingerprint for a reason that has nothing to do with the
  ## producer's contract.
  for existing in activityInterfaceRegistry.mitems:
    if existing.packageName == packageName and existing.name == def.name:
      existing = def
      existing.packageName = packageName
      return
  var entry = def
  entry.packageName = packageName
  activityInterfaceRegistry.add(entry)

proc registeredActivityInterfaces*(): seq[ActivityInterfaceDef]
    {.dynOrStatic.} =
  ## The activity signatures collected so far, in declaration order.
  ## Consumed by ``toProjectInterface``, which filters on
  ## ``packageName``.
  activityInterfaceRegistry

proc resetServiceInterfaceRegistry*() {.dynOrStatic.} =
  serviceInterfaceRegistry.setLen(0)

proc registerServiceInterface*(packageName: string;
                               def: ServiceInterfaceDef) {.dynOrStatic.} =
  ## Append one service signature. Same replace-on-duplicate rule, and
  ## the same reason, as ``registerActivityInterface``; the identity is
  ## (package, activity, service) because two activities may each declare
  ## a service of the same bare name.
  for existing in serviceInterfaceRegistry.mitems:
    if existing.packageName == packageName and
        existing.activityName == def.activityName and
        existing.name == def.name:
      existing = def
      existing.packageName = packageName
      return
  var entry = def
  entry.packageName = packageName
  serviceInterfaceRegistry.add(entry)

proc registeredServiceInterfaces*(): seq[ServiceInterfaceDef]
    {.dynOrStatic.} =
  ## The service signatures collected so far, in declaration order.
  ## Consumed by ``toProjectInterface``, which filters on
  ## ``packageName``.
  serviceInterfaceRegistry

proc resetWorkspaceDepRegistry*() {.dynOrStatic.} =
  ## Reset the Mode 3 ``depends_on`` registry. Test helpers call this
  ## between scenarios so registry entries don't leak across cases.
  workspaceDepRegistry.setLen(0)

proc registerWorkspaceDep*(package, dependency: string) {.dynOrStatic.} =
  ## Append one workspace dep edge. Called from the ``depends_on``
  ## macro expansion (one call per ``<dep>`` listed). Duplicates are
  ## NOT collapsed at registration time — the scanner emits a
  ## deduplicated set, but manual edges in ``repro.nim`` may overlap
  ## with scanned edges; downstream consumers (today: just the
  ## test/inspection surface) are responsible for set-union semantics.
  workspaceDepRegistry.add(WorkspaceDepEdge(
    package: package,
    dependency: dependency))

proc registeredWorkspaceDeps*(): seq[WorkspaceDepEdge] {.dynOrStatic.} =
  ## Return every ``depends_on`` edge recorded in evaluation order.
  workspaceDepRegistry

type
  CliProgramRegistration* = object
    ## One ``executable`` with a ``cli:`` section, as the ``package`` macro
    ## registers it in provider mode: its package, its name as written and
    ## the program name its ``<name>CliDescription`` template passes to the
    ## program's CLI generator (``repro_project_dsl/cli_description``).
    packageName*: string
    executable*: string
    program*: string

  CliCompletionFile* = object
    ## One shell's completion script of a ``cli:`` executable, as its
    ## completion edge writes it.
    shell*: string
      ## ``bash``, ``zsh``, ``fish`` or ``powershell``.
    path*: string
      ## The file, relative to the recipe root.
    fileName*: string
      ## Its file name (``<program>.bash``, ``_<program>``,
      ## ``<program>.fish``, ``<program>.ps1``).

  CliCompletionFileSet* = object
    ## The completion files of one executable of the package being built,
    ## as ``cliCompletionFilesOf`` (provider mode) answers for a packaging
    ## producer: empty (``program == ""``) when the executable has no
    ## ``cli:`` section or no Nim compile builds it.
    program*: string
      ## The name the scripts complete and the files are named after.
    edge*: BuildActionDef
      ## The edge that writes the files; a staging step orders after it.
    files*: seq[CliCompletionFile]
      ## One per shell, in Bash, Zsh, Fish, PowerShell order.

var cliProgramRegistry: seq[CliProgramRegistration] = @[]

proc registerCliProgram*(packageName, executable, program: string)
    {.dynOrStatic.} =
  ## Records that ``executable`` of ``packageName`` has a ``cli:`` section
  ## describing the program ``program``. Emitted by the ``package`` macro,
  ## in provider mode only, for each executable with such a section: the
  ## parsed ``ExecutableDef`` cannot say so by itself, because a section
  ## that declares only root-scope parameters yields no command. The
  ## provider's completion edges read it (``runtime_provider``). Idempotent.
  let entry = CliProgramRegistration(packageName: packageName,
    executable: executable, program: program)
  if entry notin cliProgramRegistry:
    cliProgramRegistry.add(entry)

proc registeredCliPrograms*(): seq[CliProgramRegistration] {.dynOrStatic.} =
  ## Every ``registerCliProgram`` record, in registration order.
  cliProgramRegistry

proc resetBuildActionRegistry*() {.dynOrStatic.} =
  buildActionRegistry.setLen(0)

proc registeredBuildActions*(): seq[BuildActionDef] {.dynOrStatic.} =
  buildActionRegistry

proc resetBuildTargetRegistry*() {.dynOrStatic.} =
  ## Spec-Implementation M5: clearing the build-target registry also
  ## clears the parallel collection registry so test fixtures that
  ## reset between scenarios see both halves empty. The two registries
  ## are independent on the write side (``collect`` writes one,
  ## ``aggregate`` writes the other) but logically share the reset
  ## lifecycle since they belong to the same evaluation pass.
  buildTargetRegistry.setLen(0)
  collectionRegistry.setLen(0)

proc registeredBuildTargets*(): seq[BuildTargetDef] {.dynOrStatic.} =
  ## Spec-Implementation M5: returns the unioned view of both
  ## registries (aggregates first in registration order, then
  ## collections in registration order). Callers that need just the
  ## collection half use ``registeredCollections``; callers that need
  ## just aggregates use ``registeredAggregates``. The union preserves
  ## the pre-M5 behaviour for downstream consumers that did not yet
  ## opt into the discriminator.
  result = buildTargetRegistry
  for entry in collectionRegistry:
    result.add(entry)

proc registeredAggregates*(): seq[BuildTargetDef] {.dynOrStatic.} =
  ## Spec-Implementation M5: collections-free view of the legacy
  ## ``BuildTargetDef`` registry. Includes explicit ``target "name",
  ## handle`` registrations and ``aggregate("name", ...)`` rows.
  buildTargetRegistry

proc registeredCollections*(): seq[BuildTargetDef] {.dynOrStatic.} =
  ## Spec-Implementation M5: the parallel registry of build graph
  ## collections (the ``collect("...", ...)`` surface). Distinct from
  ## ``registeredAggregates`` per Build-Graph-Collections.md
  ## §"Persistence and the Target-Export Table".
  collectionRegistry

proc resetBuildPoolRegistry*() {.dynOrStatic.} =
  buildPoolRegistry.setLen(0)

proc registeredBuildPools*(): seq[BuildPoolDef] {.dynOrStatic.} =
  buildPoolRegistry

proc resetDefaultBuildActionRegistry*() {.dynOrStatic.} =
  defaultBuildActionRegistry = ""

proc resetTargetExportRegistry*() {.dynOrStatic.} =
  ## Named-Targets M1: reset the per-package target-export registry.
  ## Called by ``buildPackageFragment`` between package evaluations so
  ## entries don't leak across fragments.
  targetExportRegistry = TargetExportTable()

proc registeredTargetExports*(): TargetExportTable {.dynOrStatic.} =
  ## Named-Targets M1: return the rolled-up target-export table for the
  ## current evaluation.
  targetExportRegistry

proc setCurrentOwningPackageOverride*(name: string) {.dynOrStatic.} =
  ## Named-Targets M1: set the active per-edge ``owningPackage`` while
  ## a package's ``buildProc`` is running. ``buildPackageFragment`` is
  ## the only caller; tests can set the override directly when
  ## exercising the export-table helpers in isolation.
  currentOwningPackageOverride = name

proc clearCurrentOwningPackageOverride*() {.dynOrStatic.} =
  ## Named-Targets M1: clear the override (paired with
  ## ``setCurrentOwningPackageOverride`` around the ``buildProc`` call).
  currentOwningPackageOverride = ""

proc currentOwningPackage*(): string {.dynOrStatic.} =
  ## Named-Targets M1: return the active override, or empty when no
  ## ``buildProc`` is currently running.
  currentOwningPackageOverride

proc beginProviderStartupBody*(packageName: string) {.dynOrStatic.} =
  ## Enter the startup pass over ``packageName``'s ``build:`` body. The
  ## ``package`` macro is the only caller; it pairs this with
  ## ``endProviderStartupBody`` in a ``finally``.
  if providerStartupBodyDepth == 0:
    providerStartupBodyPackageLog.add(packageName)
  inc providerStartupBodyDepth

proc endProviderStartupBody*() {.dynOrStatic.} =
  ## Leave the startup pass (paired with ``beginProviderStartupBody``).
  if providerStartupBodyDepth > 0:
    dec providerStartupBodyDepth

proc providerStartupBodyActive*(): bool {.dynOrStatic.} =
  ## True while a ``build:`` body is running as part of the startup pass.
  ##
  ## A body that cannot do useful work without a request should ask THIS
  ## and return, rather than inferring the pass from an empty
  ## ``activeProviderProjectRoot()``. The two are not the same statement:
  ## an empty project root during a REAL invocation is a planning fault
  ## that must be refused, and a body that treats the two alike turns that
  ## fault into a silently empty graph.
  providerStartupBodyDepth > 0

proc noteProviderStartupBodyFailure*(packageName, message: string)
    {.dynOrStatic.} =
  ## Record that ``packageName``'s body raised during the startup pass.
  providerStartupBodyFailureLog.add(packageName & ": " & message)

proc providerStartupBodyPackages*(): seq[string] {.dynOrStatic.} =
  ## The packages whose body ran during the startup pass, in order.
  providerStartupBodyPackageLog

proc providerStartupBodyFailures*(): seq[string] {.dynOrStatic.} =
  ## ``<package>: <message>`` for every body that raised during the
  ## startup pass. Empty is the only healthy value.
  providerStartupBodyFailureLog

proc activeProviderProjectRoot*(): string {.dynOrStatic.} =
  ## M9.R.12.4: return the active provider's project root (the
  ## ``ProviderGraphRequest.arguments`` slot the dispatcher hands to
  ## ``buildPackageFragment``). Empty when no ``buildProc`` is
  ## currently running OR when the binary was compiled outside provider
  ## mode (the underlying variable lives in the
  ## ``reproProviderMode``-gated block). Stdlib constructors use this
  ## to resolve scratch paths (``.repro/fetch/<hash>.tar`` etc.) the
  ## auto-emitted fetch action writes to.
  when defined(reproProviderMode):
    currentProviderProjectRoot
  else:
    ""

proc dependencyNameFromConstraint*(value: string): string {.dynOrStatic.} =
  ## M9.R.81: strip a package constraint down to the dependency selector
  ## used by install-mirror resolution. Mirrors the existing from-source
  ## tool-ref stripping convention: ``"qt6-base >=6.6"`` becomes
  ## ``"qt6-base"``.
  let stripped = value.strip()
  for i, ch in stripped:
    if ch in {' ', '\t', '>', '<', '=', '~', '^', '!', ',', ';'}:
      return stripped[0 ..< i]
  stripped

proc dependencyRootEnvVarName*(depName: string): string {.dynOrStatic.} =
  ## M9.R.81: deterministic ``DEP_<name>_ROOT`` spelling. The package
  ## selector is uppercased and every non-alphanumeric byte maps to
  ## ``_`` so ``qt6-declarative`` becomes ``DEP_QT6_DECLARATIVE_ROOT``.
  var body = ""
  for ch in depName:
    if ch in {'a' .. 'z'}:
      body.add(toUpperAscii(ch))
    elif ch in {'A' .. 'Z', '0' .. '9'}:
      body.add(ch)
    else:
      body.add('_')
  if body.len == 0:
    body = "X"
  "DEP_" & body & "_ROOT"

const SiblingRecipeFileNames = ["repro.nim", "reprobuild.nim"]
  ## The project files that make `<recipes root>/<name>` a recipe.

proc siblingRecipeExists(recipesRoot, depName: string): bool =
  ## Caching-Architecture.md D5: `<recipesRoot>/<depName>` holds a recipe --
  ## one of its project files exists. In a recipe catalog every dependency
  ## the catalog builds is one; in a standalone project a `uses:` tool the
  ## provisioning supplies (host, Nix, tarball) is not, and naming
  ## `<parent of the project>/<tool>/.repro/output/install` for it put a
  ## path that exists nowhere into every action's environment, and so made
  ## the action's portable key follow the checkout's parent directory.
  ##
  ## Inside a provider each candidate file is recorded as an input of the
  ## graph evaluation (`fileReadInput`, digest `missing` when absent), so a
  ## sibling recipe that appears or disappears re-derives the graph instead
  ## of replaying a cached one that names, or omits, the wrong root.
  for name in SiblingRecipeFileNames:
    let candidate = recipesRoot / depName / name
    when defined(reproProviderMode):
      # Once per evaluation: every action of the package asks again.
      var recorded = false
      for input in providerEvaluationInputRegistry:
        if input.kind == gevFileRead and input.identity == candidate:
          recorded = true
          break
      if not recorded:
        providerEvaluationInputRegistry.add(fileReadInput(candidate))
    if fileExists(extendedPath(candidate)):
      result = true

proc dependencyRootEnvEntries*(recipesRoot: string;
                               depConstraints: openArray[string];
                               onlyExistingSiblings = false):
    seq[(string, string)] {.dynOrStatic.} =
  ## M9.R.81: produce resolver-backed per-dependency install-mirror env
  ## entries in caller-supplied declaration order. Duplicate env var
  ## names are collapsed first-wins so action envs are deterministic
  ## even if two constraint strings select the same dependency.
  ##
  ## ``onlyExistingSiblings`` keeps only a dependency whose sibling
  ## ``<recipesRoot>/<name>`` holds a recipe (``siblingRecipeExists``). The
  ## package action environment (``packageDependencyRootEnvEntries``) asks
  ## for it; the default answers every dependency the resolver names, so a
  ## caller that only wants the resolver's paths is unchanged.
  if recipesRoot.len == 0:
    return
  var seenEnvNames: seq[string] = @[]
  for raw in depConstraints:
    let depName = dependencyNameFromConstraint(raw)
    if depName.len == 0:
      continue
    let envName = dependencyRootEnvVarName(depName)
    if envName in seenEnvNames:
      continue
    let root = packageInstallMirrorRoot(recipesRoot, depName)
    if root.len == 0:
      continue
    if onlyExistingSiblings and not siblingRecipeExists(recipesRoot, depName):
      continue
    seenEnvNames.add(envName)
    result.add((envName, root))

proc packageProjectRoot*(packageName: string): string {.dynOrStatic.} =
  ## Return the recipe project root for ``packageName``. Provider mode
  ## supplies the live project root; test/module-init mode falls back to
  ## the parsed package source file so registry tests observe the same
  ## path shape without requiring a provider process.
  let providerRoot = activeProviderProjectRoot()
  if providerRoot.len > 0 and packageName == currentOwningPackage():
    return providerRoot
  if packageName.len == 0:
    return ""
  for pkg in registry:
    if pkg.packageName == packageName and pkg.sourceFile.len > 0:
      # A recipe-relative provider (`recipeSourceName`) names its recipes
      # relative to the recipe it was compiled from, which is the provider's
      # working directory: resolve against it, so the root is the copy this
      # provider runs beside.
      return parentDir(absolutePath(pkg.sourceFile)).replace("\\", "/")
  ""

proc currentPackageInstallMirrorRoot*(): string {.dynOrStatic.} =
  ## Resolver-backed install-mirror root for the active package's own
  ## recipe directory. Intended for recipe declarations that need a
  ## consumer view. Producer shell/action envs should use
  ## ``currentPackageInstallMirrorStagingRoot`` via ``$OUT_MIRROR``.
  let projectRoot = packageProjectRoot(currentOwningPackage())
  if projectRoot.len == 0:
    return ""
  packageInstallMirrorRoot(parentDir(projectRoot), extractFilename(projectRoot))

proc currentPackageInstallMirrorStagingRoot*(): string {.dynOrStatic.} =
  ## Mutable producer staging root for the active package's own install
  ## mirror. This always resolves to ``<projectRoot>/.repro/output/install``
  ## even when the consumer resolver would follow a hashed sidecar.
  let projectRoot = packageProjectRoot(currentOwningPackage())
  if projectRoot.len == 0:
    return ""
  packageInstallMirrorStagingRoot(parentDir(projectRoot),
    extractFilename(projectRoot))

proc dependencyInstallMirrorRoot*(depName: string;
                                  packageName = currentOwningPackage()):
    string {.dynOrStatic.} =
  ## Resolver-backed install-mirror root for ``depName`` relative to
  ## ``packageName``'s sibling recipe container.
  let projectRoot = packageProjectRoot(packageName)
  if projectRoot.len == 0 or depName.len == 0:
    return ""
  packageInstallMirrorRoot(parentDir(projectRoot), depName)

type
  M9R81IndexedDep = object
    raw: string
    sourceLine: int
    index: int

proc packageDeclaredDependencyConstraints(pkg: PackageDef): seq[string] =
  ## Combine all package-level dependency declarations in source order.
  ## At runtime ``PackageDef.toolUses`` is already the macro-emitted
  ## union of ``uses:``/``buildDeps:``, ``nativeBuildDeps:``, and
  ## ``runtimeDeps:`` (see ``packageLiteral``). Source line metadata
  ## recovers source declaration order across those sections; entries
  ## without a real declaration site are macro-injected defaults and
  ## sort after user-declared entries.
  var indexed: seq[M9R81IndexedDep] = @[]
  var idx = 0
  for use in pkg.allToolUses():
    indexed.add(M9R81IndexedDep(
      raw: use.rawConstraint,
      sourceLine: if use.sourceLine <= pkg.sourceLine: high(int)
                  else: use.sourceLine,
      index: idx))
    inc idx
  indexed.sort(proc(a, b: M9R81IndexedDep): int =
    result = cmp(a.sourceLine, b.sourceLine)
    if result == 0:
      result = cmp(a.index, b.index))
  for item in indexed:
    result.add(item.raw)

proc packageDependencyRootEnvEntries*(packageName, projectRoot: string):
    seq[(string, string)] {.dynOrStatic.} =
  ## M9.R.81: resolver-backed ``DEP_<name>_ROOT`` entries for all deps
  ## declared by ``packageName``. ``projectRoot`` is the package recipe
  ## directory; when omitted, callers should use ``packageProjectRoot``.
  if packageName.len == 0 or projectRoot.len == 0:
    return
  for pkg in registry:
    if pkg.packageName != packageName:
      continue
    return dependencyRootEnvEntries(
      parentDir(projectRoot),
      packageDeclaredDependencyConstraints(pkg),
      onlyExistingSiblings = true)
  return @[]

proc currentPackageDependencyRootEnvEntries*(): seq[(string, string)]
    {.dynOrStatic.} =
  let pkgName = currentOwningPackage()
  if pkgName.len == 0:
    return @[]
  packageDependencyRootEnvEntries(pkgName, packageProjectRoot(pkgName))

proc declareTargetObjectExemption*(path, reason: string) {.dynOrStatic.} =
  ## Declare that the staged ``path`` (relative to the installed prefix)
  ## holds a foreign-architecture object the package ships on purpose, and
  ## why (CLI/build.md §"Cross Targets: `--target`", declared exemptions).
  ## Refused outside a package, after the package has emitted an action, for
  ## a malformed path or an empty reason, and for a duplicate path.
  let state = tryCurrentBuildState()
  if state == nil:
    raise newException(ValueError, "targetObjectExemption('" & path &
      "') outside a package's build: block")
  let pkg = state.packageName
  if packageEmittedAction.getOrDefault(pkg, false):
    raise newException(ValueError, "package '" & pkg &
      "': targetObjectExemption('" & path & "') after the package emitted " &
      "an action; declare exemptions first in the build: block, so every " &
      "action carries them")
  let e = TargetObjectExemption(path: path, reason: reason)
  validateTargetObjectExemption(e)
  var list = packageTargetObjectExemptions.getOrDefault(pkg, @[])
  for existing in list:
    if existing.path == path:
      raise newException(ValueError, "package '" & pkg &
        "': targetObjectExemption('" & path & "') is declared twice")
  list.add(e)
  packageTargetObjectExemptions[pkg] = list

proc currentPackageActionEnvEntries*(): seq[(string, string)]
    {.dynOrStatic.} =
  ## Common package-root env entries injected into every action emitted
  ## while a package build body is active. ``OUT_MIRROR`` keeps typed
  ## shell actions on the mutable producer staging root; DEP_* roots
  ## remain resolver-backed and follow declared dependency order. A
  ## package's declared object-check exemptions ride here too, so the
  ## mirror check and the engine's publication check read the same list,
  ## and the list is part of every action's identity.
  let outMirror = currentPackageInstallMirrorStagingRoot()
  if outMirror.len > 0:
    result.add(("OUT_MIRROR", outMirror))
  for entry in currentPackageDependencyRootEnvEntries():
    result.add(entry)
  let state = tryCurrentBuildState()
  if state != nil:
    let pkg = state.packageName
    packageEmittedAction[pkg] = true
    let exemptions = packageTargetObjectExemptions.getOrDefault(pkg, @[])
    if exemptions.len > 0:
      result.add((TargetObjectExemptionsEnvVar,
        encodeTargetObjectExemptions(exemptions)))

proc mergePackageActionEnv(packageActionEnv, explicitEnv:
    openArray[(string, string)]): seq[(string, string)] {.dynOrStatic.} =
  ## Package defaults are injected ahead of explicit env values, but
  ## an explicit env key owns that name. This keeps action.env free of
  ## duplicate names while preserving the previous "explicit wins"
  ## launch semantics for callers that intentionally override a default.
  var explicitNames: seq[string] = @[]
  for (key, _) in explicitEnv:
    explicitNames.add(key)
  for entry in packageActionEnv:
    if entry[0] notin explicitNames:
      result.add(entry)
  for entry in explicitEnv:
    result.add(entry)

# M9.R.34: recipe-revision fingerprint cache.
#
# Each ``buildAction()`` registered while a ``buildProc`` is running
# stamps the recipe file's content digest onto the action's
# ``recipeRevisionFingerprint`` field. Without a cache that would
# re-read + re-hash the recipe file once per registered action (5..10x
# per recipe for the typical cmake_package / autotools_package /
# meson_package shape, plus the per-recipe install + stage-copy edges).
# The cache key is ``currentProviderProjectRoot``: once a ``buildProc``
# starts evaluating a given recipe, every action it emits sees the same
# digest. ``buildPackageFragment`` clears ``currentProviderProjectRoot``
# at its ``finally:`` boundary; we keyed the cache by the path so a
# subsequent ``buildProc`` for the same recipe re-uses the digest while
# a switch to a different recipe re-computes.
var recipeRevisionCacheRoot = ""
var recipeRevisionCacheValue = ""

proc dslSha256Hex(data: string): string =
  ## Hex-encode the sha256 digest of ``data``. 64 lower-case hex chars.
  ## Mirrors ``dsl_port_runtime.dslPortSha256Hex`` (kept module-local
  ## so the recipe-revision computation here doesn't reach into the
  ## sidecar runtime's private helper).
  var ctx: ncSha2.sha256
  ctx.init()
  if data.len > 0:
    ctx.update(cast[ptr UncheckedArray[byte]](
      data[0].unsafeAddr).toOpenArray(0, data.len - 1))
  let digest = ctx.finish()
  result = newStringOfCap(64)
  const Hex = "0123456789abcdef"
  for i in 0 ..< 32:
    let b = digest.data[i].uint8
    result.add(Hex[int(b shr 4)])
    result.add(Hex[int(b and 0x0f)])

proc resetRecipeRevisionFingerprintCache*() {.dynOrStatic.} =
  ## Drop the cached recipe-revision digest so the next
  ## ``computeRecipeRevisionFingerprint`` call rereads the recipe
  ## file. The ``buildPackageFragment`` per-recipe boundary already
  ## triggers a recompute via the projectRoot-keyed cache, so the
  ## main build flow doesn't need this; the helper exists so
  ## hermetic unit tests can force a fresh read after they mutate
  ## the on-disk recipe file inside a single test invocation.
  recipeRevisionCacheRoot = ""
  recipeRevisionCacheValue = ""

const CanonicalWorkDirVar* = "REPRO_CANONICAL_WORK_DIR"
  ## The variable through which the engine hands a keyed action
  ## (``BuildActionDef.canonicalWorkKey``) its canonical work tree. The same
  ## name as ``repro_core/canonical_work_dir.CanonicalWorkDirEnv``, which the
  ## engine sets; the DSL does not import the engine's module.

proc isValidCanonicalWorkKeyText*(key: string): bool {.dynOrStatic.} =
  ## The engine's rule for a canonical work key (``repro_core/
  ## canonical_work_dir.isValidCanonicalWorkKey``), checked where the edge is
  ## declared so a bad key fails the recipe rather than the build: one path
  ## component of letters, digits, ``-`` and ``_``, at most 80 bytes, not
  ## starting with ``-``.
  if key.len == 0 or key.len > 80 or key[0] == '-':
    return false
  for ch in key:
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_'}:
      return false
  true

proc logicalRecipePath*(projectRoot: string): string {.dynOrStatic.} =
  ## The recipe's location that does not depend on where it was checked out:
  ## ``projectRoot`` relative to the root of the git repository containing it
  ## (the nearest ancestor holding ``.git``), with forward slashes, e.g.
  ## ``packages/source/gemini-cli``. ``.`` for a recipe at a repository's
  ## root. When no repository contains it, the project directory's own name.
  if projectRoot.len == 0:
    return ""
  let start = absolutePath(projectRoot).normalizedPath
  var dir = start
  while true:
    if dirExists(dir / ".git") or fileExists(dir / ".git"):
      let rel = relativePath(start, dir).replace('\\', '/')
      return if rel.len == 0: "." else: rel
    let up = parentDir(dir)
    if up.len == 0 or up == dir:
      break
    dir = up
  extractFilename(start)

proc canonicalWorkKeyFor*(role, package, logicalPath: string): string
    {.dynOrStatic.} =
  ## The canonical work key of a step (Hermetic-Builds-And-Path-
  ## Independence.md §"Canonical work trees"): ``<role>-<16 hex digits>``,
  ## the digits the start of sha256("repro-canonical-work-v1" NUL role NUL
  ## package NUL logicalPath). Location-independent, so two checkouts of one
  ## repository compute the same key; not unique by construction, which is
  ## harmless (a collision only serialises two recipes on one tree, emptied
  ## before each run). ``role`` must itself be valid key text.
  let digest = dslSha256Hex("repro-canonical-work-v1\x00" & role & "\x00" &
    package & "\x00" & logicalPath)
  result = role & "-" & digest[0 ..< 16]
  if not isValidCanonicalWorkKeyText(result):
    raise newException(ValueError, "canonical work role '" & role &
      "' does not make a valid key")

proc computeRecipeRevisionFingerprint*(projectRoot: string): string {.dynOrStatic.} =
  ## Read the recipe file (``repro.nim`` / ``reprobuild.nim``) under
  ## ``projectRoot`` and return its sha256 hex digest, or the empty
  ## string when the file can't be read. Cached per-projectRoot so
  ## repeated calls within a single ``buildProc`` evaluation don't
  ## redo the read + hash.
  ##
  ## Why sha256 (not blake3 like ``providerRevisionHex``): the DSL
  ## runtime already imports ``nimcrypto/sha2`` for the M9.A
  ## ``configFile`` cache-key path; reusing that import keeps the
  ## umbrella's transitive dependency set unchanged. The hash here
  ## feeds only the local action-cache fingerprint (no on-wire
  ## binary-cache key), so byte-equality with ``providerRevisionHex``
  ## is not required.
  if projectRoot.len == 0:
    return ""
  if projectRoot == recipeRevisionCacheRoot:
    return recipeRevisionCacheValue
  const Canonical = "repro.nim"
  const Legacy = "reprobuild.nim"
  let canonicalPath = projectRoot / Canonical
  let legacyPath = projectRoot / Legacy
  var recipePath = ""
  if fileExists(canonicalPath):
    recipePath = canonicalPath
  elif fileExists(legacyPath):
    recipePath = legacyPath
  if recipePath.len == 0:
    recipeRevisionCacheRoot = projectRoot
    recipeRevisionCacheValue = ""
    return ""
  var body = ""
  try:
    body = readFile(recipePath)
  except CatchableError:
    body = ""
  let digest = dslSha256Hex(body)
  recipeRevisionCacheRoot = projectRoot
  recipeRevisionCacheValue = digest
  digest

proc defaultBuildAction*(id: string) {.dynOrStatic.} =
  defaultBuildActionRegistry = id

proc defaultBuildAction*(action: BuildActionDef) {.dynOrStatic.} =
  defaultBuildActionRegistry = action.id

proc defaultBuildAction*(target: BuildTargetDef) {.dynOrStatic.} =
  defaultBuildActionRegistry = target.name

proc defaultTarget*(action: BuildActionDef) {.dynOrStatic.} =
  defaultBuildAction(action)

proc defaultTarget*(target: BuildTargetDef) {.dynOrStatic.} =
  defaultBuildAction(target)

proc registeredDefaultBuildAction*(): string {.dynOrStatic.} =
  defaultBuildActionRegistry

when defined(reproProviderMode):
  proc resetProviderEvaluationInputRegistry() =
    providerEvaluationInputRegistry.setLen(0)

  proc resetDevEnvRegistry() =
    devEnvShellOpsRegistry.setLen(0)
    devEnvToolRegistry.setLen(0)
    devEnvActivityRegistry.setLen(0)
    devEnvTaskRegistry.setLen(0)
    devEnvServiceRegistry.setLen(0)
    devEnvDiagnosticRegistry.setLen(0)

  proc materialProviderPath(path: string): string =
    if path.len == 0 or path.isAbsolute:
      path
    else:
      os.normalizedPath(currentProviderProjectRoot / path)

  proc providerDirectoryInput*(path: string) {.dynOrStatic.} =
    providerEvaluationInputRegistry.add(
      directoryEnumerationInput(materialProviderPath(path), "", ""))

  proc providerDirectoryInput*(path, memberEntryPointId,
                               memberEntryPointBodyHash: string) {.dynOrStatic.} =
    let material = materialProviderPath(path)
    providerEvaluationInputRegistry.add(
      directoryEnumerationInput(material, memberEntryPointId,
        memberEntryPointBodyHash, memberArgumentRoot = material))

  proc providerFileInput*(path: string) {.dynOrStatic.} =
    ## Report a file whose CONTENT shaped the graph this evaluation emits.
    ##
    ## An emitter that reads a committed file at emission time and bakes
    ## what it read into an action (a script, a token, a count) has made
    ## that file an input of the evaluation, not only of the action: the
    ## action re-running does not help when the program it runs is the one
    ## emitted for the old content. Recording a `gevFileRead` here is what
    ## makes an edit to the file invalidate the cached provider graph
    ## (Project-Provider-Graph-Protocol, "Evaluation Input Changes").
    ##
    ## A missing file is recorded too, with the digest `missing`, so a file
    ## that appears later — an optional committed lock — also invalidates.
    providerEvaluationInputRegistry.add(fileReadInput(materialProviderPath(path)))

  proc providerRecordedFileInput*(path, digest: string) {.dynOrStatic.} =
    ## ``providerFileInput`` with the digest the caller took when it decided
    ## what the graph was derived from (``recordedFileReadInput``), so an
    ## edit made after that decision is not recorded against the graph.
    providerEvaluationInputRegistry.add(
      recordedFileReadInput(materialProviderPath(path), digest))

  proc providerRecordedDirectoryInput*(path: string;
                                       members: seq[string]) {.dynOrStatic.} =
    ## ``providerDirectoryInput`` with the members the caller listed when it
    ## decided what the graph was derived from
    ## (``recordedDirectoryEnumerationInput``).
    providerEvaluationInputRegistry.add(
      recordedDirectoryEnumerationInput(materialProviderPath(path), members))

  proc providerEnvironmentInput*(name: string) {.dynOrStatic.} =
    ## Report an environment variable whose value shaped the graph this
    ## evaluation emits: a tool the emitter ran at evaluation time read it.
    ## Changing or unsetting the variable invalidates the cached provider
    ## graph (``environmentInput``; Project-Provider-Graph-Protocol.md
    ## §"Evaluation Inputs", host facts).
    providerEvaluationInputRegistry.add(environmentInput(name))

  proc providerUnobservedInput*(identity: string) {.dynOrStatic.} =
    ## Report that the graph this evaluation emits was derived from reads
    ## that could not be observed completely, so no stored copy of it may be
    ## reused: the fragment is produced again on every refresh
    ## (``unobservedEvaluationInput``; Failure-Semantics.md §"Monitoring
    ## Failures", unknown-scope loss).
    providerEvaluationInputRegistry.add(unobservedEvaluationInput(identity))

  proc registeredProviderEvaluationInputs(): seq[GraphEvaluationInput] =
    providerEvaluationInputRegistry

  proc selectedActivityList*(activity: string): seq[string] {.dynOrStatic.} =
    for item in activity.split(','):
      let stripped = item.strip()
      if stripped.len > 0:
        result.add(stripped)

  proc addUniqueActivity(value: string) =
    let stripped = value.strip()
    if stripped.len > 0 and devEnvActivityRegistry.find(stripped) < 0:
      devEnvActivityRegistry.add(stripped)

  proc addDevEnvShellOp(kind: DevEnvShellOpKind; name, value: string;
                        separator = $PathSep;
                        activities: openArray[string] = []) =
    devEnvShellOpsRegistry.add(DevEnvShellOp(
      kind: kind,
      name: name,
      value: value,
      separator: separator,
      activityRequirements: @activities))

  proc setEnv*(name, value: string; activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskSetEnv, name, value, activities = activities)

  proc unsetEnv*(name: string; activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskUnsetEnv, name, "", activities = activities)

  proc prependPath*(name, value: string; separator = $PathSep;
                    activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskPrependPath, name, value, separator, activities)

  proc appendPath*(name, value: string; separator = $PathSep;
                   activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskAppendPath, name, value, separator, activities)

  proc setPathList*(name: string; values: openArray[string];
                    separator = $PathSep;
                    activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskSetPathList, name, (@values).join(separator),
      separator, activities)

  proc setWorkingDirectory*(path: string; activities: openArray[string] = []) {.dynOrStatic.} =
    addDevEnvShellOp(deskSetWorkingDirectory, "PWD", materialProviderPath(path),
      activities = activities)

  proc useTool*(logicalName: string; packageSelector = "";
                executableName = ""; policyPath: openArray[string] = [];
                activities: openArray[string] = []) {.dynOrStatic.} =
    let selector =
      if packageSelector.len > 0: packageSelector else: logicalName
    devEnvToolRegistry.add(DevEnvToolRequirement(
      logicalName: logicalName,
      packageSelector: selector,
      executableName: if executableName.len > 0: executableName else: logicalName,
      policyPath: @policyPath,
      activityRequirements: @activities))

  proc activity*(name: string) {.dynOrStatic.} =
    addUniqueActivity(name)

  proc task*(name: string; command = ""; description = "";
             activities: openArray[string] = []) {.dynOrStatic.} =
    devEnvTaskRegistry.add(DevEnvTaskMetadata(
      name: name,
      description: description,
      command: command,
      activityRequirements: @activities))

  proc servicePlaceholder*(name: string; metadata = "";
                           activities: openArray[string] = []) {.dynOrStatic.} =
    devEnvServiceRegistry.add(DevEnvServiceMetadata(
      name: name,
      activityRequirements: @activities,
      metadata: metadata))

  proc diagnostic*(message: string; severity = dedsInfo;
                   sourceFile = ""; sourceLine = 0) {.dynOrStatic.} =
    devEnvDiagnosticRegistry.add(DevEnvDiagnostic(
      severity: severity,
      message: message,
      sourceFile: sourceFile,
      sourceLine: sourceLine))

  proc readDevEnvFile*(path: string): string {.dynOrStatic.} =
    let material = materialProviderPath(path)
    providerEvaluationInputRegistry.add(fileReadInput(material))
    readFile(extendedPath(material))

  proc developOverridePath*(dependency: string): string {.dynOrStatic.} =
    ## Return the active local develop-mode path for `dependency`, if one is
    ## present in the local workspace metadata supplied by the engine.
    let metadataPath = getEnv("REPRO_DEVELOP_OVERRIDES_FILE")
    if metadataPath.len == 0 or not fileExists(extendedPath(metadataPath)):
      return ""
    let metadataInput = fileReadInput(metadataPath)
    providerEvaluationInputRegistry.add(metadataInput)
    let metadata = parseFile(extendedPath(metadataPath))
    if metadata.kind != JObject or not metadata.hasKey("overrides"):
      return ""
    for item in metadata["overrides"]:
      if item.kind != JObject:
        continue
      let node =
        if item.hasKey("node"): item["node"].getStr()
        elif item.hasKey("dependency"): item["dependency"].getStr()
        else: ""
      if node == dependency:
        result = item{"path"}.getStr()
        providerEvaluationInputRegistry.add(GraphEvaluationInput(
          kind: gevDevelopModeOverride,
          identity: dependency,
          digest: result))
        return

  proc selectableActivityNames(): seq[string] =
    ## Every activity name a selection can name and have an effect: the
    ## activities the `devEnv:` body declared (`activity "x"` and the
    ## `activity x:` block form, which goes through the same proc), every
    ## name a shell op, tool, task or service record requires (a record
    ## gated on an undeclared name is still switched on by selecting it),
    ## and `default`, the implicit selection of every surface. Read after
    ## the `devEnv:` body ran.
    result = @["default"]
    template addName(name: string) =
      if name.len > 0 and result.find(name) < 0:
        result.add(name)
    for name in devEnvActivityRegistry: addName(name)
    for op in devEnvShellOpsRegistry:
      for name in op.activityRequirements: addName(name)
    for tool in devEnvToolRegistry:
      for name in tool.activityRequirements: addName(name)
    for task in devEnvTaskRegistry:
      for name in task.activityRequirements: addName(name)
    for service in devEnvServiceRegistry:
      for name in service.activityRequirements: addName(name)

  proc reportUnknownActivitySelection(packageName: string;
                                      selected: openArray[string]) =
    ## Record an ERROR diagnostic for every selected activity no record of
    ## this dev-env can be switched on by (reprobuild-pm issue
    ## 2026-10-13-unknown-activity-selector-is-silently-ignored).
    ##
    ## A selector that names nothing used to be accepted, written into the
    ## session record and then select nothing -- the declared-looks-wired-
    ## silently-dropped shape Shared-Development-Services.md §7.2 removes,
    ## and §10's first criterion refuses for the analogous misspelled
    ## service reference. Every activating surface (`exec`, `run`,
    ## `shell`, `tasks`, `dev-env export`, `up`, `dev`) exits non-zero on
    ## an error diagnostic before it starts anything, and the diagnostic
    ## travels in the dev-env artifact, so a cached edge refuses too.
    ##
    ## THE COMPARISON IS THE GATE'S OWN: verbatim. `activityRecordIsActive`
    ## and the typed-service gate compare names exactly, and the provider
    ## runtime checks that the result's selection is the request's, so a
    ## normalizing comparison here would accept `--activity SSO` and then
    ## let it select nothing -- the `desktopkind` trap of the L5 binding
    ## guard, which compared one way and looked up another. A name equal to
    ## a selectable one under Nim's identifier normalization is named as
    ## the likely intent instead.
    let known = selectableActivityNames()
    var listed: seq[string] = @[]
    for candidate in known:
      listed.add("`" & candidate & "`")
    for name in selected:
      if known.find(name) >= 0:
        continue
      var hint = ""
      for candidate in known:
        if candidate.normalize == name.normalize:
          hint = " (did you mean `" & candidate & "`? activity names " &
            "are compared exactly)"
          break
      diagnostic(
        "activity `" & name & "` is not declared by package `" &
        packageName & "`" & hint & "; the activities it declares are: " &
        listed.join(", ") & ". Refused rather " &
        "than ignored: an activity selector that names nothing would " &
        "start nothing and still record the session as selecting it.",
        dedsError)

  proc activityRecordIsActive(requirements, selected: openArray[string]): bool =
    if requirements.len == 0:
      return true
    for requirement in requirements:
      if selected.find(requirement) < 0:
        return false
    true

  proc activeShellOps(selected: openArray[string]): seq[DevEnvShellOp] =
    for op in devEnvShellOpsRegistry:
      if activityRecordIsActive(op.activityRequirements, selected):
        result.add(op)

  proc activeToolRequirements(selected: openArray[string]):
      seq[DevEnvToolRequirement] =
    for tool in devEnvToolRegistry:
      if activityRecordIsActive(tool.activityRequirements, selected):
        result.add(tool)

  proc activeTasks(selected: openArray[string]): seq[DevEnvTaskMetadata] =
    for task in devEnvTaskRegistry:
      if activityRecordIsActive(task.activityRequirements, selected):
        result.add(task)

  proc activeServices(selected: openArray[string]): seq[DevEnvServiceMetadata] =
    for service in devEnvServiceRegistry:
      if activityRecordIsActive(service.activityRequirements, selected):
        result.add(service)

else:
  proc providerDirectoryInput*(path: string) {.dynOrStatic.} =
    discard path

  proc providerFileInput*(path: string) {.dynOrStatic.} =
    discard path

  proc providerRecordedFileInput*(path, digest: string) {.dynOrStatic.} =
    discard path
    discard digest

  proc providerRecordedDirectoryInput*(path: string;
                                       members: seq[string]) {.dynOrStatic.} =
    discard path
    discard members

  proc providerEnvironmentInput*(name: string) {.dynOrStatic.} =
    discard name

  proc providerDirectoryInput*(path, memberEntryPointId,
                               memberEntryPointBodyHash: string) {.dynOrStatic.} =
    discard path
    discard memberEntryPointId
    discard memberEntryPointBodyHash

  proc developOverridePath*(dependency: string): string {.dynOrStatic.} =
    discard dependency
    ""

proc dependencyRoot*(name: string): string {.dynOrStatic.} =
  ## The resolved root of the dependency ``name`` of this recipe's
  ## repository (Cross-Repo-Source-Consumption.md §5.2.1, SC-AREQ2): the
  ## develop checkout when the dependency is in develop mode, else the store
  ## realisation of the revision the repository's own lock pins. It is the
  ## directory `.repro/deps/<name>` names and `REPRO_DEP_<NAME>` holds, so a
  ## recipe that needs a dependency's files as a value never writes
  ## `"../<name>"`, which resolves only beside a sibling checkout.
  ##
  ## Read from `REPRO_DEP_<NAME>`, which the engine sets for the repository
  ## whose recipe it evaluates; that variable is recorded as an input of the
  ## graph, so a develop toggle or a moved pin re-evaluates it. Without the
  ## variable (a recipe evaluated outside the engine), the link
  ## `.repro/deps/<name>` beside the recipe or above it answers. Raises
  ## ``ValueError`` when neither names it: the dependency is not a `uses:`
  ## workspace project or lock-pinned VCS producer of this repository.
  let envName = dependencyEnvVarName(name)
  providerEnvironmentInput(envName)
  let fromEnv = getEnv(envName)
  if fromEnv.len > 0:
    return fromEnv
  var projectRoot = packageProjectRoot(currentOwningPackage())
  if projectRoot.len == 0:
    projectRoot = activeProviderProjectRoot()
  if projectRoot.len == 0:
    projectRoot = getCurrentDir()
  let linked = dependencyRootFromLinks(projectRoot, name)
  if linked.len > 0:
    return linked
  raise newException(ValueError, "dependencyRoot(\"" & name & "\"): " &
    envName & " is not set and " & projectRoot / ".repro" / "deps" / name &
    " is not a link: \"" & name & "\" is not a `uses:` dependency of this " &
    "repository that resolves to a develop checkout or to a revision its " &
    "repro.lock pins. Name it in `uses:` and pin it with `repro lock " &
    "refresh` (or develop it with `repro develop`)")

proc dirListing*(path: string): seq[string] {.dynOrStatic.} =
  if not dirExists(extendedPath(path)):
    return @[]
  # TODO(win-longpath): walk results escape; needs review
  for kind, child in walkDir(path):
    if kind in {pcFile, pcDir}:
      result.add(child)
  result.sort(system.cmp[string])

proc cliArg*(name: string; value: string; kind = cpkFlag; position = 0;
             alias = ""; format = cafSeparate;
             placement = capAfterSubcommand;
             repeated = false): PublicCliArg {.dynOrStatic.} =
  PublicCliArg(name: name, nimType: "string", kind: kind, position: position,
    alias: alias, format: format, placement: placement, repeated: repeated,
    encodedValue: value)

proc cliArg*(name: string; value: int; kind = cpkFlag; position = 0;
             alias = ""; format = cafSeparate;
             placement = capAfterSubcommand;
             repeated = false): PublicCliArg {.dynOrStatic.} =
  PublicCliArg(name: name, nimType: "int", kind: kind, position: position,
    alias: alias, format: format, placement: placement, repeated: repeated,
    encodedValue: $value)

proc cliArg*(name: string; value: bool; kind = cpkFlag; position = 0;
             alias = ""; format = cafSeparate;
             placement = capAfterSubcommand;
             repeated = false): PublicCliArg {.dynOrStatic.} =
  PublicCliArg(name: name, nimType: "bool", kind: kind, position: position,
    alias: alias, format: format, placement: placement, repeated: repeated,
    encodedValue: $value)

proc cliArgSeq*(name: string; value: seq[string]; kind = cpkFlag; position = 0;
                alias = ""; format = cafSeparate;
                placement = capAfterSubcommand;
                repeated = false): PublicCliArg {.dynOrStatic.} =
  PublicCliArg(name: name, nimType: "seq[string]", kind: kind, position: position,
    alias: alias, format: format, placement: placement, repeated: repeated,
    encodedValue: value.join("\x1f"))

proc inputArg*(name: string; value: string; kind = cpkFlag; position = 0;
               alias = ""; format = cafSeparate;
               placement = capAfterSubcommand;
               repeated = false): PublicCliArg {.dynOrStatic.} =
  result = cliArg(name, value, kind, position, alias, format, placement,
    repeated)
  result.role = carInput

proc outputArg*(name: string; value: string; kind = cpkFlag; position = 0;
                alias = ""; format = cafSeparate;
                placement = capAfterSubcommand;
                repeated = false): PublicCliArg {.dynOrStatic.} =
  result = cliArg(name, value, kind, position, alias, format, placement,
    repeated)
  result.role = carOutput

proc inputArgSeq*(name: string; value: seq[string]; kind = cpkFlag; position = 0;
                  alias = ""; format = cafSeparate;
                  placement = capAfterSubcommand;
                  repeated = false): PublicCliArg {.dynOrStatic.} =
  result = cliArgSeq(name, value, kind, position, alias, format, placement,
    repeated)
  result.role = carInput

proc outputArgSeq*(name: string; value: seq[string]; kind = cpkFlag;
                   position = 0; alias = ""; format = cafSeparate;
                   placement = capAfterSubcommand;
                   repeated = false): PublicCliArg {.dynOrStatic.} =
  result = cliArgSeq(name, value, kind, position, alias, format, placement,
    repeated)
  result.role = carOutput

proc publicCliCall*(packageName, executableName, subcommand,
                    providerEntrypointId: string;
                    arguments: openArray[PublicCliArg]): PublicCliCall {.dynOrStatic.} =
  PublicCliCall(
    packageName: packageName,
    executableName: executableName,
    subcommand: subcommand,
    providerEntrypointId: providerEntrypointId,
    arguments: @arguments)

proc selectedExecutable*(packageName, executableName: string): SelectedExecutable {.dynOrStatic.} =
  SelectedExecutable(packageName: packageName, executableName: executableName)

proc defaultDependencyPolicy*(
    ignoredInputPrefixes: openArray[string] = [];
    captureBreadth = mcbFullCapture):
    BuildActionDependencyPolicy {.dynOrStatic.} =
  ## ``captureBreadth`` is DA-6's TOOL-PACKAGE declaration; see
  ## ``MonitorCaptureBreadth`` in ``repro_core/dependency_gathering.nim``. It
  ## defaults to ``mcbFullCapture``, so a tool package that says nothing asks
  ## io-mon for everything.
  ##
  ## It replaces the two ``captureNonDeterminism`` / ``captureIpc`` bools these
  ## constructors used to take. Both were inert; ``captureIpc`` is now
  ## structurally inert (``mrIpcConnect`` is not gate-able at all after DA-5)
  ## and is refused by name in the DSL parser, while
  ## ``captureNonDeterminism = false`` survives THERE as a spelling of
  ## ``captureBreadth = omitAmbientReads``. Measured before changing these
  ## signatures: no caller anywhere in this workspace passed either bool by
  ## name except reprobuild's own tests.
  BuildActionDependencyPolicy(
    kind: bdpDefault,
    ignoredInputPrefixes: @ignoredInputPrefixes,
    captureBreadth: captureBreadth)

proc automaticMonitorPolicy*(
    ignoredInputPrefixes: openArray[string] = [];
    captureBreadth = mcbFullCapture):
    BuildActionDependencyPolicy {.dynOrStatic.} =
  ## ``captureBreadth``: see ``defaultDependencyPolicy`` above.
  BuildActionDependencyPolicy(
    kind: bdpAutomaticMonitor,
    ignoredInputPrefixes: @ignoredInputPrefixes,
    captureBreadth: captureBreadth)

# NOTE: a ``declaredOnlyDependencyPolicy`` constructor used to live here. It
# produced a "track only the statically declared inputs, no runtime
# monitoring, mark the action complete/cacheable anyway" policy — an
# unapproved soundness hole that silently let depended-on files change
# without triggering a rebuild. It has been REMOVED and MUST NOT be
# re-added: opaque tools use ``automaticMonitorPolicy`` (the spec baseline,
# Reprobuild-Development.milestones.org M17); actions that genuinely have no
# monitorable evidence (e.g. a pure network fetch) are made NON-CACHEABLE per
# Monitor-Hook-Shim.md:501, never marked complete-on-declared-inputs.

# NOTE: a ``trustedDeclaredInputsPolicy`` constructor used to live here. It
# produced ``bdpTrustedDeclaredInputs`` — "the author writes the edge's inputs
# inline and the engine trusts them" — which is the same complete-on-declared-
# inputs shape as the three removed mechanisms above, only narrower in its
# stated scope. It has been REMOVED and MUST NOT be re-added. An action that
# genuinely cannot be monitored declares its inputs through a depfile
# (``makeDepfilePolicy``), which is derived, regenerable, and read back as real
# evidence; ``unmonitorableActionDepfile`` below generates one.

proc makeDepfilePolicy*(depfile = "";
                        depfiles: openArray[string] = [];
                        ignoredInputPrefixes: openArray[string] = [];
                        captureBreadth = mcbFullCapture;
                        suppressMonitorShimSeed = false):
    BuildActionDependencyPolicy {.dynOrStatic.} =
  ## MR16: dependency-gathering policy for tools that emit one or
  ## more recognized ``make-depfile`` reports. ``depfile`` (single
  ## path) and ``depfiles`` (multiple paths) are merged into one
  ## ``seq[string]`` carried on the policy; both literal paths and
  ## globs (``*``, ``?``, ``**``) are accepted and the engine
  ## expands globs at evidence-collection time against the action's
  ## cwd. Empty inputs are filtered out so passing
  ## ``depfile = ""`` from default-valued recipe wrappers is safe.
  ##
  ## ``suppressMonitorShimSeed`` (default false, and false is what every
  ## ordinary depfile edge wants) additionally withholds the launch-time
  ## ``REPRO_MONITOR_SHIM_LIB`` environment seed from the action. Only an
  ## action that performs library interposition ITSELF needs it; see the field
  ## docs on ``BuildActionDependencyPolicy`` and ``unmonitorableActionDepfile``
  ## below.
  var merged: seq[string] = @[]
  if depfile.len > 0:
    merged.add(depfile)
  for path in depfiles:
    if path.len > 0 and path notin merged:
      merged.add(path)
  BuildActionDependencyPolicy(
    kind: bdpMakeDepfile,
    depfiles: merged,
    ignoredInputPrefixes: @ignoredInputPrefixes,
    suppressMonitorShimSeed: suppressMonitorShimSeed,
    captureBreadth: captureBreadth)

proc iomonReportPolicy*(depfile: string;
                        captureBreadth = mcbFullCapture):
    BuildActionDependencyPolicy {.dynOrStatic.} =
  ## Dependency-gathering policy for an edge whose command PRODUCES its own
  ## io-mon ``.iomon`` dependency capture at ``depfile`` (e.g. ``ct test``
  ## writing the record set of files it actually read). The engine reads that
  ## file back as the edge's evidence (folded through the monitor-evidence
  ## reader) instead of monitoring the orchestrator process. Modelled on
  ## ``makeDepfilePolicy`` but a distinct kind because the produced file is
  ## io-mon's binary record format, routed to its own engine ``formatName``.
  ## The path may be a literal or a glob (``*``, ``?``, ``**``) expanded at
  ## evidence-collection time against the action's cwd.
  BuildActionDependencyPolicy(
    kind: bdpIomonReport,
    depfiles: (if depfile.len > 0: @[depfile] else: @[]),
    captureBreadth: captureBreadth)

proc defaultActionCachePolicy*(): ActionCacheFingerprintPolicy {.dynOrStatic.} =
  ## No stated policy (Caching-Architecture.md D2): lowering gives the edge
  ## the policy its tools declare, else ``timestamp``. A caller that wants
  ## ``timestamp`` whatever its tools declare says ``acfpTimestamp``.
  acfpUnstated

const
  BuiltinPackageName = "reprobuild.builtin"
  BuiltinFsExecutable = "fs"
  BuiltinHcrExecutable = "hcr"
  BuiltinExecExecutable = "exec"

proc builtinFsCall(command: string; arguments: openArray[PublicCliArg]):
    PublicCliCall =
  publicCliCall(BuiltinPackageName, BuiltinFsExecutable, command,
    BuiltinPackageName & "." & BuiltinFsExecutable & "." & command, arguments)

proc builtinHcrCall(command: string; arguments: openArray[PublicCliArg]):
    PublicCliCall =
  publicCliCall(BuiltinPackageName, BuiltinHcrExecutable, command,
    BuiltinPackageName & "." & BuiltinHcrExecutable & "." & command, arguments)

const
  BuiltinCargoExecutable* = "cargo"
  BuiltinCargoFetch* = "fetch"

proc builtinCargoFetchCall*(name, version, cksum, receipt, storeRoot,
                            originBase: string): PublicCliCall =
  ## The call of a `cargo.fetch/<name>@<version>` edge: one crates.io crate
  ## of a `Cargo.lock`, fetched into the store root (absolute) from
  ## ``originBase`` and verified against ``cksum``, its receipt at
  ## ``receipt``. Lowered to the engine's `bakSourceFetch` edge of
  ## `repro_cargo_fetch` (`crateFetchAction`), which `repro build` executes
  ## itself: no tool is run.
  publicCliCall(BuiltinPackageName, BuiltinCargoExecutable, BuiltinCargoFetch,
    BuiltinPackageName & "." & BuiltinCargoExecutable & "." &
      BuiltinCargoFetch, [
    cliArg("name", name), cliArg("version", version), cliArg("cksum", cksum),
    outputArg("receipt", receipt), cliArg("storeRoot", storeRoot),
    cliArg("originBase", originBase)])

proc inlineExecCall*(argv: openArray[string]; cwd = ""): PublicCliCall {.dynOrStatic.} =
  ## Builds a PublicCliCall that, when lowered by the engine, runs `argv`
  ## directly via the OS spawn primitive without consulting any package
  ## profile or wrapper script. The action's LaunchPlan is fully realized
  ## at provider-compile time and the binary graph cache stores the literal
  ## argv. Intended for generated provider files (such as the one emitted
  ## by the CMake Reprobuild generator) whose upstream build system already
  ## knows the absolute executable path and arguments of one build edge.
  ## Pair this with an `external` block (see Inline External Profiles in
  ## reprobuild-specs/External-Package-Catalog-Adapters.md) when the call
  ## also needs to expose the executable as a typed tool to other call
  ## sites in the same project file.
  var arguments: seq[PublicCliArg] = @[
    cliArgSeq("argv", @argv, cpkPositional, 0)
  ]
  if cwd.len > 0:
    arguments.add(cliArg("cwd", cwd))
  publicCliCall(BuiltinPackageName, BuiltinExecExecutable, "",
    BuiltinPackageName & "." & BuiltinExecExecutable, arguments)
proc builtinActionIdPart(value: string): string =
  for ch in value:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}:
      result.add(ch)
    else:
      result.add("-" & toHex(ord(ch), 2).toLowerAscii())
  if result.len == 0:
    result = "value"

proc defaultBuiltinActionId(command: string; key: string): string =
  "fs-" & builtinActionIdPart(command) & "-" & builtinActionIdPart(key)

proc preserveTreeManifestOutput(actionId: string): string =
  var sanitized = ""
  for ch in actionId:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      sanitized.add(ch)
    else:
      sanitized.add('_')
  if sanitized.len == 0:
    sanitized = "action"
  ".repro/preserve-tree/" & sanitized & ".manifest"

const StdlibFetchHatchTag* = coreFetchHatch.StdlibFetchHatchTag
  ## The reserved prefix of the standard library's shell-fetch hatch
  ## (SEC-866): what a build report groups apart from every other hatch.
  ## Only an edge registered with ``stdlibFetchHatch = true`` carries it.

proc stdlibFetchHatchText*(justification: string; stdlibFetchHatch: bool;
                           actionId: string): string =
  ## The hatch an action is registered with (SEC-866; Sandbox-And-
  ## Monitoring.md, "The hatch belongs to the standard library"). The
  ## standard library's fetch edges pass ``stdlibFetchHatch = true`` and get
  ## ``StdlibFetchHatchTag`` in front of their justification. Any other
  ## registration that spells the tag, or the shell-fetch justification
  ## itself, is refused: a recipe that needs the network declares a hatch
  ## of its own, with its own reason. Hardened in Phase B (see SEC-866).
  if justification.len == 0:
    return ""
  if stdlibFetchHatch:
    return StdlibFetchHatchTag & justification
  if coreFetchHatch.claimsStdlibFetchHatch(justification):
    raise newException(ValueError, "action " & actionId & " declares the " &
      "standard library's shell-fetch network escape hatch, which is " &
      "reserved to its own fetch edges; declare a hatch with your own reason")
  justification

proc buildAction*(id: string; call: PublicCliCall;
                  deps: openArray[string] = [];
                  inputs: openArray[string] = [];
                  outputs: openArray[string] = [];
                  pool = "";
                  poolUnits = 1'u32;
                  depfile = "";
                  dynamicDepsFile = "";
                  cacheable = true;
                  commandStatsId = "";
                  dependencyPolicy = defaultDependencyPolicy();
                  nonDeterminism = ndpUnblessed;
                  nonDeterminismJustification = "";
                  actionCachePolicy = defaultActionCachePolicy();
                  outputTag = "";
                  env: openArray[(string, string)] = [];
                  publishToBinaryCache = false;
                  fixedOutput = false;
                  cacheEntryIdentity = none(CacheEntryIdentity);
                  toolIdentityRefs: openArray[string] = [];
                  toolIdentityRefKinds:
                    openArray[ToolIdentityRefKind] = [];
                  requiresElevation = false;
                  rebootRequired = false;
                  cwdKind = acwdRecipeRoot;
                  cwdCustomPath = "";
                  declaredOutputs: openArray[string] = [];
                  readOnlyRoots: openArray[string] = [];
                  scratchDirs: openArray[string] = [];
                  removeBeforeRun: openArray[string] = [];
                  optionalOutputs: openArray[string] = [];
                  sizedBy = "";
                  width: Slice[int] = 0 .. 0;
                  contentKeyedToolCaches: openArray[string] = [];
                  canonicalWorkKey = "";
                  relocatable = false;
                  isolateHostEnvironment = false;
                  scratchEnv: openArray[string] = [];
                  stateDependentPeak = false;
                  networkEscapeHatch = "";
                  stdlibFetchHatch = false):
    BuildActionDef {.dynOrStatic.} =
  ## ``networkEscapeHatch``: a non-empty justification lets the edge reach
  ## the network, which run-time ``netDenied`` enforcement otherwise refuses
  ## (Sandbox-And-Monitoring.md, "The declared network escape hatch
  ## (SRE-AREQ2)"). Keyed, visible in ``repro graph`` and reported on every
  ## run.
  ## ``stateDependentPeak``: the command's tool keeps state between runs
  ## that decides how much work a run does (an incremental build tool's
  ## output directory), so RunQuota must not cap its memory from the
  ## command's history; see the field in ``types.nim``. A typed call whose
  ## tool is one (``sized_tools.stateDependentPeakFor``: cargo) is marked
  ## whatever this says; a recipe sets it for a command that is not a typed
  ## call.
  ##
  ## ``sizedBy``: the width flag of a command that is not a typed call but
  ## runs a parallel tool (``sized_tools.sizedWidthByFlag``). The edge then
  ## asks for the same width range a typed call gets, and the engine writes the
  ## granted width after that flag. A typed call that is sized already keeps
  ## its own.
  ##
  ## ``width``: the edge's width range in whole slots, ``min..preferred``
  ## (``sized_tools.declaredWidth``). It replaces the default range of
  ## ``sizedBy`` and of a typed sized call, and keeps their flag; ``n..n``
  ## asks for exactly ``n``. The default ``0..0`` keeps the default range.
  ## Refused, naming the action, on an edge with no width flag and outside
  ## ``1 <= min <= preferred <= MaxDeclaredSlots``.
  ##
  ## ``outputTag`` (Recipe-Val M8): which package-output this edge
  ## contributes to. Defaults to the empty string which the closure
  ## walker treats identically to ``"out"`` — preserves legacy
  ## single-output behavior for every recipe that doesn't opt in to
  ## multi-output partitioning.
  ##
  ## ``env`` (MR10): per-edge env-var injection. Each ``(NAME, VALUE)``
  ## entry is added to the action's spawned-process environment by the
  ## CLI's action-realisation path. Empty for legacy recipes.
  ##
  ## ``publishToBinaryCache`` + ``cacheEntryIdentity`` (M9.L.4-refactor
  ## Step B): from-source conventions stamp these on each install +
  ## stage-copy action so the engine's binary-cache publisher hook
  ## fires after success. Conventions that don't opt in leave both at
  ## their inert defaults.
  ##
  ## ``toolIdentityRefs`` (M9.N Batch B): names of ``uses:`` tools the
  ## action invokes (e.g. ``@["meson", "ninja", "gcc"]``). The engine
  ## resolves each ref through ``BuildEngineConfig.toolIdentityResolver``
  ## at fork time and prepends the resolved binary directory to the
  ## action's PATH. Empty (the default) keeps legacy behaviour where
  ## the action's argv must reference absolute paths.
  ##
  ## ``requiresElevation`` (Windows-System-Resources Phase E): when
  ## ``true`` marks the edge as one whose execution must cross the
  ## privileged-operation broker — the engine's
  ## ``reprobuild.builtin.exec`` lowering packages the action into a
  ## ``pokInlineExecCall`` ``PrivilegedOperation`` instead of forking
  ## directly. ``false`` (the default) preserves the existing direct-
  ## fork path so every legacy edge is byte-identical to today.
  ##
  ## ``rebootRequired``: when ``true``, a PROFILE-scope edge that actually
  ## ran this apply raises ``ApplyResult.restartNeeded``, which is the flag
  ## ``repro infra apply``'s "a reboot is required to finish one or more
  ## changes" line reads. It is a parameter here rather than only a field
  ## because a field no caller can set is a declaration nothing consumes:
  ## without this the attribute would be reachable only from a hand-built
  ## ``ProfileBuildAction``, which is not a route any recipe has. A cache
  ## hit does NOT re-raise it, and the versioned payload codec does not
  ## carry it — see the field's own comment in ``types.nim`` for why.
  ##
  ## ``contentKeyedToolCaches``: the content-keyed tool-owned caches the
  ## action reads and shares with other edges (Go's build cache, ccache).
  ## The engine then treats the edge as ``host-bound`` at least, so its
  ## records never leave this host; see the field in ``types.nim``.
  ##
  ## ``canonicalWorkKey``: the key of a per-run work tree the engine places
  ## at a path that names neither the checkout nor the user, and hands to
  ## the action as ``REPRO_CANONICAL_WORK_DIR``. Derive it with
  ## ``canonicalWorkKeyFor``; see the field in ``types.nim``.
  ##
  ## ``isolateHostEnvironment``: launch the action from its declared
  ## environment alone; see the field in ``types.nim``.
  if canonicalWorkKey.len > 0 and not isValidCanonicalWorkKeyText(
      canonicalWorkKey):
    raise newException(ValueError, "action " & id & " declares an invalid " &
      "canonical work key '" & canonicalWorkKey & "': use letters, digits, " &
      "`-` and `_` (derive it with `canonicalWorkKeyFor`)")
  # M9.R.34: stamp the recipe-revision fingerprint at registration
  # time so edits to ``repro.nim`` / ``reprobuild.nim`` bus the local
  # action-cache key. ``computeRecipeRevisionFingerprint`` returns the
  # empty string outside provider mode (unit tests, hand-rolled
  # ``buildAction`` callers) and for recipes whose file can't be read,
  # so unit-test fingerprints stay byte-identical to the pre-M9.R.34
  # encoding aside from the new sentinel byte the v20 codec adds.
  let recipeRevisionFingerprint = computeRecipeRevisionFingerprint(
    activeProviderProjectRoot())
  var packageActionEnv = currentPackageActionEnvEntries()
  if relocatable:
    # ``OUT_MIRROR`` names the package's staging root under the project
    # root, and a declared variable is keyed by value: it would pin a
    # relocatable action to the one location it ran in. A relocatable action
    # computes the same thing anywhere, so it cannot depend on that path,
    # and it is not handed one (a tool that read it would fail visibly
    # rather than be served another location's result).
    var kept: seq[(string, string)] = @[]
    for entry in packageActionEnv:
      if entry[0] != "OUT_MIRROR":
        kept.add(entry)
    packageActionEnv = kept
  if isolateHostEnvironment:
    # An isolated action is launched from what its caller declared and
    # nothing else (the rustc edges taken from cargo's plan, whose variables
    # are the ones cargo set for the unit). The package defaults are for the
    # package's own shell edges: ``OUT_MIRROR`` would name this checkout in
    # the edge's key, and none of them is the caller's.
    packageActionEnv = @[]
  let actionEnv = mergePackageActionEnv(packageActionEnv, env)
  # An action that starts a parallel tool is sized: it asks RunQuota for a
  # width range and names the flag that takes the grant (``sized_tools``).
  var suppliedArguments: seq[string] = @[]
  for arg in call.arguments:
    if arg.encodedValue.len > 0:
      suppliedArguments.add(arg.name)
  var sized = sizedWidthFor(call.packageName, call.executableName,
    call.subcommand, suppliedArguments)
  if sized.flag.len == 0 and sizedBy.len > 0:
    sized = sizedWidthByFlag(sizedBy)
  sized = declaredWidth(sized, id, width)
  let markedStateDependent = stateDependentPeak or stateDependentPeakFor(
    call.packageName, call.executableName, call.subcommand, suppliedArguments)
  result = BuildActionDef(
    id: id,
    call: call,
    deps: @deps,
    inputs: @inputs,
    outputs: @outputs,
    optionalOutputs: @optionalOutputs,
    pool: pool,
    poolUnits: poolUnits,
    cpuMinMilli: sized.minMilli,
    cpuPreferredMilli: sized.preferredMilli,
    widthFlag: sized.flag,
    stateDependentPeak: markedStateDependent,
    networkEscapeHatch: stdlibFetchHatchText(networkEscapeHatch,
      stdlibFetchHatch, id),
    depfile: depfile,
    dynamicDepsFile: dynamicDepsFile,
    cacheable: cacheable,
    commandStatsId: if commandStatsId.len > 0: commandStatsId else: id,
    dependencyPolicy: dependencyPolicy,
    nonDeterminism: nonDeterminism,
    nonDeterminismJustification: nonDeterminismJustification,
    actionCachePolicy: actionCachePolicy,
    outputTag: outputTag,
    env: actionEnv,
    publishToBinaryCache: publishToBinaryCache,
    fixedOutput: fixedOutput,
    cacheEntryIdentity: cacheEntryIdentity,
    toolIdentityRefs: @toolIdentityRefs,
    toolIdentityRefKinds: @toolIdentityRefKinds,
    requiresElevation: requiresElevation,
    rebootRequired: rebootRequired,
    recipeRevisionFingerprint: recipeRevisionFingerprint,
    cwdKind: cwdKind,
    cwdCustomPath: cwdCustomPath,
    declaredOutputs: @declaredOutputs,
    readOnlyRoots: @readOnlyRoots,
    scratchDirs: @scratchDirs,
    removeBeforeRun: @removeBeforeRun,
    contentKeyedToolCaches: @contentKeyedToolCaches,
    canonicalWorkKey: canonicalWorkKey,
    relocatable: relocatable,
    isolateHostEnvironment: isolateHostEnvironment,
    scratchEnv: @scratchEnv)
  buildActionRegistry.add(result)

proc buildPool*(name: string; capacity: uint32): BuildPoolDef {.discardable, dynOrStatic.} =
  result = BuildPoolDef(name: name, capacity: capacity)
  buildPoolRegistry.add(result)

proc addUniqueValue(values: var seq[string]; value: string) =
  if value.len > 0 and values.find(value) < 0:
    values.add(value)

proc actionIds*(actions: openArray[BuildActionDef]): seq[string] {.dynOrStatic.} =
  for action in actions:
    result.addUniqueValue(action.id)

proc effectiveOutputTag*(action: BuildActionDef): string {.dynOrStatic.} =
  ## Recipe-Val M8: normalise the per-edge ``outputTag`` to its
  ## canonical form. An empty string is the legacy default and is
  ## treated identically to the explicit ``"out"`` output, so
  ## v12-and-earlier payloads (and recipes that never declare an
  ## ``outputs:`` section) flow into the same single-output prefix
  ## as before this milestone.
  if action.outputTag.len == 0:
    "out"
  else:
    action.outputTag

proc filterActionsByOutput*(actions: openArray[BuildActionDef];
                            outputName: string): seq[BuildActionDef]
    {.dynOrStatic.} =
  ## Recipe-Val M8 closure walker: select the edges that contribute
  ## to the requested package-output (``"bin"`` / ``"man"`` /
  ## ``"doc"`` / ``"dev"`` / ``"out"``). The runtime closure for a
  ## downstream consumer that ``uses:`` package P's ``bin`` output
  ## is built from the result of this proc — edges tagged for the
  ## ``man`` output are not pulled into the closure, which is what
  ## prevents man-page realizations from cascading into binary-only
  ## consumers.
  let want =
    if outputName.len == 0: "out"
    else: outputName
  for action in actions:
    if effectiveOutputTag(action) == want:
      result.add(action)

proc targetNames*(targets: openArray[BuildTargetDef]): seq[string] {.dynOrStatic.} =
  for target in targets:
    result.addUniqueValue(target.name)

proc combineActionDeps*(deps: openArray[string];
                        after: openArray[BuildActionDef] = []): seq[string] {.dynOrStatic.} =
  for dep in deps:
    result.addUniqueValue(dep)
  for action in after:
    result.addUniqueValue(action.id)

proc registerBuildTarget(target: BuildTargetDef): BuildTargetDef =
  result = target
  buildTargetRegistry.add(result)

proc target*(name: string; action: BuildActionDef): BuildTargetDef
    {.discardable, dynOrStatic.} =
  registerBuildTarget(BuildTargetDef(name: name, actions: @[action.id],
    kind: btkTarget))

proc target*(name: string; actions: openArray[BuildActionDef]): BuildTargetDef
    {.discardable, dynOrStatic.} =
  var actionRefs: seq[string] = @[]
  for action in actions:
    actionRefs.addUniqueValue(action.id)
  registerBuildTarget(BuildTargetDef(name: name, actions: actionRefs,
    kind: btkTarget))

proc exportTarget*(name: string; action: BuildActionDef): BuildTargetDef
    {.discardable, dynOrStatic.} =
  target(name, action)

proc exportTarget*(name: string; actions: openArray[BuildActionDef]):
    BuildTargetDef {.discardable, dynOrStatic.} =
  target(name, actions)

proc aggregate*(name: string; actions: openArray[BuildActionDef] = [];
                targets: openArray[BuildTargetDef] = []): BuildTargetDef
    {.discardable, dynOrStatic.} =
  var actionRefs: seq[string] = @[]
  var targetRefs: seq[string] = @[]
  for action in actions:
    actionRefs.addUniqueValue(action.id)
  for target in targets:
    targetRefs.addUniqueValue(target.name)
  registerBuildTarget(BuildTargetDef(
    name: name,
    actions: actionRefs,
    targets: targetRefs,
    kind: btkAggregate))

# ---------------------------------------------------------------------------
# Spec-Implementation M0 — build graph collections (per
# reprobuild-specs/Build-Graph-Collections.md).
#
# A build graph collection is a named set of build-graph targets that
# ``repro build <name>`` materializes as a unit. Distinct from package
# *shared* collections (which accumulate values during package
# evaluation and get finalized into configs/resources): build graph
# collections live at graph emission time and operate on target
# identities only.
#
# M5 update: the M0 stopgap where ``collect`` was a thin alias over
# ``aggregate`` is retired. ``collect`` now writes to its own parallel
# ``collectionRegistry`` and stamps the returned ``BuildTargetDef``
# with ``kind: btkCollection``; ``aggregate`` keeps writing to
# ``buildTargetRegistry`` and stamps ``kind: btkAggregate``. The
# target-export-table v2 payload (Build-Graph-Collections.md
# §"Persistence and the Target-Export Table") carries the
# ``tekCollection`` / ``tekAggregate`` row kind so downstream consumers
# (``classifyBuildSelector`` callers, ``resolveTargetExportSelector``,
# build report ``targetResolution`` entries) can distinguish them
# end-to-end.
# ---------------------------------------------------------------------------

proc collect*(name: string; actions: openArray[BuildActionDef] = [];
              targets: openArray[BuildTargetDef] = []): BuildTargetDef
    {.discardable, dynOrStatic.} =
  ## Register a build graph collection under ``name`` carrying every
  ## supplied build-edge action and/or sub-target. ``repro build <name>``
  ## materializes the union of their dependency closures in one engine
  ## pass; the conventional collections (``test``, ``bench``, ``lint``,
  ## ``docs``, ``package``) additionally receive CLI verb aliases per
  ## Build-Graph-Collections.md §"Verb Aliases for Conventional
  ## Collections".
  ##
  ## M5: writes to the parallel ``collectionRegistry`` with
  ## ``kind: btkCollection`` so the target-export-table v2 emitter and
  ## the CLI ``resolveTargetExportSelector`` can distinguish a
  ## collection from a plain aggregate row.
  var actionRefs: seq[string] = @[]
  var targetRefs: seq[string] = @[]
  for action in actions:
    actionRefs.addUniqueValue(action.id)
  for target in targets:
    targetRefs.addUniqueValue(target.name)
  result = BuildTargetDef(
    name: name,
    actions: actionRefs,
    targets: targetRefs,
    kind: btkCollection)
  collectionRegistry.add(result)

proc exportTarget*(name: string; target: BuildTargetDef): BuildTargetDef
    {.discardable, dynOrStatic.} =
  registerBuildTarget(BuildTargetDef(name: name, targets: @[target.name]))

proc exportTarget*(name: string; targets: openArray[BuildTargetDef]):
    BuildTargetDef {.discardable, dynOrStatic.} =
  var targetRefs: seq[string] = @[]
  for target in targets:
    targetRefs.addUniqueValue(target.name)
  registerBuildTarget(BuildTargetDef(name: name, targets: targetRefs))

proc addUniquePath(paths: var seq[string]; path: string) =
  let stripped = path.strip()
  if stripped.len > 0 and paths.find(stripped) < 0:
    paths.add(stripped)

proc addRoleValues(paths: var seq[string]; arg: PublicCliArg) =
  if arg.nimType.normalize == "bool":
    return
  if arg.nimType.normalize == "seq[string]":
    if arg.encodedValue.len > 0:
      for item in arg.encodedValue.split("\x1f"):
        paths.addUniquePath(item)
  else:
    paths.addUniquePath(arg.encodedValue)

proc declaredInputPaths*(call: PublicCliCall): seq[string] {.dynOrStatic.} =
  for arg in call.arguments:
    if arg.role == carInput:
      result.addRoleValues(arg)

proc declaredOutputPaths*(call: PublicCliCall): seq[string] {.dynOrStatic.} =
  for arg in call.arguments:
    if arg.role == carOutput:
      result.addRoleValues(arg)

# ---------------------------------------------------------------------------
# Named-Targets M1: implicit-name basename rule + project-scoped exports.
# ---------------------------------------------------------------------------

const
  ## Conventional artifact extensions stripped by the M1 basename rule.
  ## Order matters: ``.so.<ver>`` is detected separately by a regex-free
  ## match inside ``stripArtifactExtension``. The single-token suffixes
  ## below cover the rest.
  artifactSingleExts = [".exe", ".dll", ".dylib", ".lib", ".so", ".a",
    ".o", ".obj", ".d"]

proc isFilesystemShapedValue*(value: string): bool {.dynOrStatic.} =
  ## Named-Targets M1: a value is "filesystem-shaped" — and therefore
  ## eligible for the basename + extension-stripping rule — when it
  ## contains a path separator (``/`` or ``\\``) OR when the last
  ## segment after splitting on path separators contains a ``.``.
  ## Non-filesystem-shaped values pass through verbatim per the spec.
  if value.len == 0:
    return false
  for ch in value:
    if ch == '/' or ch == '\\':
      return true
  # No separators: only filesystem-shaped if the value itself looks
  # like a file (last segment contains a dot).
  '.' in value

proc lastPathSegment(value: string): string =
  var i = value.len
  while i > 0:
    let ch = value[i - 1]
    if ch == '/' or ch == '\\':
      break
    dec i
  if i >= value.len:
    return value
  value[i ..< value.len]

proc stripArtifactExtension(name: string): string =
  ## Apply the M1 basename rule's extension-stripping step. Handles the
  ## ``.so.<ver>`` form (e.g. ``libfoo.so.1.2``) by matching a ``.so.``
  ## marker and dropping everything from that point. The single-token
  ## suffixes (``.exe``, ``.dll``, ``.dylib``, ``.lib``, ``.so``,
  ## ``.a``, ``.o``, ``.obj``) are stripped if they appear at the end.
  result = name
  let lower = result.toLowerAscii()
  # ``.so.<ver>`` — handle before ``.so`` so ``libfoo.so.1.2`` collapses
  # to ``libfoo`` rather than ``libfoo.so.1``.
  let soVerMarker = ".so."
  let soVerPos = lower.find(soVerMarker)
  if soVerPos > 0:
    return result[0 ..< soVerPos]
  for ext in artifactSingleExts:
    if lower.endsWith(ext):
      return result[0 ..< result.len - ext.len]

proc applyImplicitTargetNameBasenameRule*(value: string): string {.dynOrStatic.} =
  ## Named-Targets M1 §"Basename Rule" canonicalisation. Non-path values
  ## pass through verbatim; filesystem-shaped values are reduced to
  ## their basename, with conventional artifact extensions stripped.
  if not isFilesystemShapedValue(value):
    return value
  stripArtifactExtension(lastPathSegment(value))

proc callArgEncodedValue*(call: PublicCliCall; flagName: string):
    tuple[present: bool; value: string] {.dynOrStatic.} =
  ## Look up a flag (or positional) by ``name`` on a ``PublicCliCall``
  ## and return its encoded value. ``present`` is false when the call
  ## did not supply a value for the flag (the macro elides the arg in
  ## that case). ``seq[string]``-typed args report their join-encoded
  ## form; M1 does not consume those in the canonical-name slot
  ## (multiple names would be ambiguous), but auxiliary names from
  ## ``outputs`` lists may still produce one entry per element.
  for arg in call.arguments:
    if arg.name == flagName:
      return (present: true, value: arg.encodedValue)
  (present: false, value: "")

var implicitTargetNamesSuppressed = 0
  ## Depth of ``withoutImplicitTargetNames`` blocks currently open. While
  ## it is above zero, a typed-tool call emits an anonymous edge.

proc beginSuppressingImplicitTargetNames*() {.dynOrStatic.} =
  ## Open a ``withoutImplicitTargetNames`` block (use the template).
  inc implicitTargetNamesSuppressed

proc endSuppressingImplicitTargetNames*() {.dynOrStatic.} =
  ## Close a ``withoutImplicitTargetNames`` block (use the template).
  if implicitTargetNamesSuppressed > 0:
    dec implicitTargetNamesSuppressed

template withoutImplicitTargetNames*(body: untyped) =
  ## Emit the edges of ``body`` without the implicit target names the
  ## basename rule gives them. A tool's ``implicitTargetName`` hook still
  ## names its edge, so use the block only around tools that have none
  ## (binutils ``ar``, ``zig ar`` and ``nim c`` have none).
  ##
  ## For a second variant of an artifact whose primary edge already
  ## carries the name. ``c_library`` under ``linkKind both`` writes
  ## ``lib<n>.a`` beside the shared library, and a recipe may build
  ## ``test-bin/ct`` beside ``bin/ct``: the basename rule gives both edges
  ## of each pair one name, which is an error within one package. The
  ## anonymous edge stays in the graph and can still be named with
  ## ``target "name", handle``.
  ##
  ## The block settles the name only. Two ``nim c`` edges whose outputs
  ## share a basename also default to one nimcache, so give the variant a
  ## ``nimcache`` of its own. An executable with a ``cli:`` section still
  ## refuses a second Nim compile of its basename, anonymous or not.
  beginSuppressingImplicitTargetNames()
  try:
    body
  finally:
    endSuppressingImplicitTargetNames()

proc computeImplicitTargetNames*(call: PublicCliCall;
                                  outputFlags: openArray[string]):
    seq[string] {.dynOrStatic.} =
  ## Named-Targets M1: walk the call's ``outputFlags`` set in declaration
  ## order, read each flag's value from ``call.arguments``, and apply
  ## the basename + extension-stripping rule. Flags whose values were
  ## not supplied at the call site contribute no entry. ``seq[string]``
  ## flags expand to one entry per element (in declaration order).
  ##
  ## Inside ``withoutImplicitTargetNames`` the result is empty: the edge
  ## is anonymous.
  if implicitTargetNamesSuppressed > 0:
    return
  for flagName in outputFlags:
    var matched = false
    for arg in call.arguments:
      if arg.name != flagName:
        continue
      matched = true
      if arg.nimType.normalize == "seq[string]":
        if arg.encodedValue.len == 0:
          break
        for item in arg.encodedValue.split("\x1f"):
          if item.len > 0:
            result.add(applyImplicitTargetNameBasenameRule(item))
      elif arg.nimType.normalize == "bool":
        break
      else:
        if arg.encodedValue.len > 0:
          result.add(applyImplicitTargetNameBasenameRule(arg.encodedValue))
      break
    if not matched:
      discard

proc raiseTargetCollision(name, owningPackage: string;
                          existing, addition: TargetExportEntry) {.noreturn.} =
  raise newException(ValueError,
    "duplicate implicit target name '" & name & "' within package '" &
      owningPackage & "': first registered for action '" & existing.actionId &
      "' at " & existing.sourceFile & ":" & $existing.sourceLine &
      "; re-registered for action '" & addition.actionId & "' at " &
      addition.sourceFile & ":" & $addition.sourceLine)

proc qualifiedExportName(owningPackage, name: string): string =
  owningPackage & ":" & name

proc registerTargetExportEntry(entry: TargetExportEntry) =
  ## Append one entry to ``targetExportRegistry.entries``, applying the
  ## same-package collision rule (raise) and the cross-package
  ## ambiguity rule (record in ``ambiguities``).
  for existing in targetExportRegistry.entries:
    if existing.name == entry.name and
        existing.owningPackage == entry.owningPackage and
        existing.actionId != entry.actionId:
      raiseTargetCollision(entry.name, entry.owningPackage, existing, entry)

  targetExportRegistry.entries.add(entry)

  # Cross-package ambiguity bookkeeping: collect every package that
  # has registered ``entry.name`` so far. When two or more distinct
  # packages share the name, surface it under the unqualified form.
  var packages: seq[string] = @[]
  for existing in targetExportRegistry.entries:
    if existing.name == entry.name:
      if packages.find(existing.owningPackage) < 0:
        packages.add(existing.owningPackage)
  if packages.len >= 2:
    var candidates: seq[string] = @[]
    for pkg in packages:
      candidates.add(qualifiedExportName(pkg, entry.name))
    var foundExisting = false
    for i in 0 ..< targetExportRegistry.ambiguities.len:
      if targetExportRegistry.ambiguities[i].name == entry.name:
        targetExportRegistry.ambiguities[i].candidates = candidates
        foundExisting = true
        break
    if not foundExisting:
      targetExportRegistry.ambiguities.add(TargetExportAmbiguity(
        name: entry.name,
        candidates: candidates))

proc registerImplicitTargetExports*(actionId, owningPackage: string;
                                    names: openArray[string];
                                    sourceFile: string;
                                    sourceLine: int) {.dynOrStatic.} =
  ## Named-Targets M1: register one ``TargetExportEntry`` per implicit
  ## name on the edge. Multi-name edges (auxiliary outputs) contribute
  ## multiple rows pointing at the same ``actionId``. Same-name
  ## within-package collisions raise. Cross-package collisions are
  ## recorded as ambiguities consumed by the M2 resolver.
  ##
  ## ``actionId`` and the call-site source location are passed
  ## explicitly so the emit-site macro can supply them without the
  ## helper having to walk the action registry. The effective owning
  ## package is the active ``buildPackageFragment`` override when set
  ## (the call site's package); otherwise the literal ``owningPackage``
  ## the macro baked into the wrapper at expansion time (the tool's
  ## package — fallback for direct DSL helpers and tests).
  let effectiveOwner =
    if currentOwningPackageOverride.len > 0:
      currentOwningPackageOverride
    else:
      owningPackage
  for name in names:
    if name.len == 0:
      continue
    registerTargetExportEntry(TargetExportEntry(
      name: name,
      kind: tekImplicit,
      owningPackage: effectiveOwner,
      actionId: actionId,
      sourceFile: sourceFile,
      sourceLine: sourceLine))

proc registerExplicitTargetExport*(target: BuildTargetDef;
                                   owningPackage: string) {.dynOrStatic.} =
  ## Named-Targets M1 / Spec-Implementation M5: surface a build-target
  ## registration in the target-export table. M0 / M1 wrote a single
  ## ``tekExplicit`` row regardless of whether the underlying
  ## ``BuildTargetDef`` was an ``aggregate("...", ...)``, a
  ## ``collect("...", ...)``, or a plain ``target "name", handle``;
  ## M5 fans the discriminator out per Build-Graph-Collections.md
  ## §"Persistence and the Target-Export Table" so v2 payloads carry
  ## ``tekCollection`` / ``tekAggregate`` for the matching call-site
  ## shapes. Plain ``target "name", handle`` registrations still
  ## resolve to ``tekExplicit`` (their ``kind`` field reads
  ## ``btkAggregate`` because ``BuildTargetKind`` zero-defaults to
  ## that value, but ``actions``/``targets`` shape distinguishes them:
  ## explicit targets have exactly one action handle and no nested
  ## targets, while ``aggregate``/``collect`` carry the union shape).
  ##
  ## The ``actionId`` is the first action handle the target references
  ## (most explicit targets attach to exactly one action; the
  ## aggregate-over-many form falls back to the target's own name as
  ## the handle). Collision/ambiguity logic matches the implicit case.
  if target.name.len == 0:
    return
  let handle =
    if target.actions.len > 0: target.actions[0] else: target.name
  # Spec-Implementation M5: select the export-row kind from the
  # build-target's discriminator. ``target "name", handle`` now stamps
  # ``btkTarget`` directly; ``aggregate("...", ...)`` and
  # ``collect("...", ...)`` carry their own discriminators.
  let exportKind =
    case target.kind
    of btkCollection: tekCollection
    of btkTarget: tekExplicit
    of btkAggregate:
      # RETAINED FOR DECODED PAYLOADS, not for freshly registered ones.
      # ``BuildTargetKind`` zero-defaults to ``btkAggregate``, so a v1 /
      # v2 build-target payload — written before the ``kind`` byte
      # existed — decodes as ``btkAggregate`` whether it came from
      # ``target`` or from ``aggregate``. The shape test is what still
      # classifies those correctly: only ``aggregate`` produces the
      # union shape. M5's structural rule is preserved verbatim here so
      # replaying an older snapshot keeps its previous row kinds.
      if target.actions.len > 1 or target.targets.len > 0: tekAggregate
      else: tekExplicit
  registerTargetExportEntry(TargetExportEntry(
    name: target.name,
    kind: exportKind,
    owningPackage: owningPackage,
    actionId: handle,
    sourceFile: target.sourceFile,
    sourceLine: target.sourceLine))

proc registerRunEdgeExport*(name, owningPackage, actionId: string;
                            runArgs: openArray[string] = [];
                            consumes: openArray[RunEdgeLease] = [];
                            sourceFile = "";
                            sourceLine = 0) {.dynOrStatic.} =
  ## Named-Runnable-Edges N0: register a ``run "name", ...`` run-target as
  ## a ``tekRunEdge`` row in the project-scoped target-export table,
  ## reusing the Named-Targets M1 collision/ambiguity machinery
  ## (``registerTargetExportEntry``). ``actionId`` is the build handle
  ## whose closure produces the runnable artifact (the ``build =`` edge);
  ## ``runArgs`` + ``consumes`` are carried on the row so N1 (CLI routing)
  ## and N2 (lease bridge) can read them back without re-parsing the DSL.
  ##
  ## ``repro_resources``'s ``run`` surface calls this after converting its
  ## ``seq[LeasedDep]`` into ``seq[RunEdgeLease]`` (the DSL-layer
  ## projection). The owning-package override applied to implicit exports
  ## applies here too so a run-edge authored in one package but declared
  ## from another's ``build:`` body attributes correctly.
  if name.len == 0:
    return
  let effectiveOwner =
    if currentOwningPackageOverride.len > 0:
      currentOwningPackageOverride
    else:
      owningPackage
  registerTargetExportEntry(TargetExportEntry(
    name: name,
    kind: tekRunEdge,
    owningPackage: effectiveOwner,
    actionId: actionId,
    sourceFile: sourceFile,
    sourceLine: sourceLine,
    runArgs: @runArgs,
    consumes: @consumes))

# ---------------------------------------------------------------------------
# Test-Certificates TC-9a — ``certificate "<name>", <handle>``.
#
# Test-Certificates.md §"Marking a node": a build-graph node is marked as
# producing a NAMED certificate. The name is a target name in the same
# namespace as ``target "<name>", <handle>``, so it is exported into the
# target-export table, and the marking itself travels in a separate
# certificate-export table so the engine can ask "does this plan contain a
# certificate-producing node?" from the stored graph alone.
#
# The declarations are collected while the ``build:`` body runs and resolved
# by ``resolveCertificateExports`` when the package's fragment is assembled,
# because only then are every target and every implicit name known.
# ---------------------------------------------------------------------------

proc resetCertificateRegistry*() {.dynOrStatic.} =
  ## Clear the per-package certificate declarations. Called by
  ## ``buildPackageFragment`` between package evaluations.
  certificateDeclarationRegistry.setLen(0)

proc registeredCertificateDeclarations*(): seq[CertificateExportEntry]
    {.dynOrStatic.} =
  ## The declarations recorded so far, in declaration order, before
  ## resolution (``owningPackage`` is still empty).
  certificateDeclarationRegistry

proc registerCertificateDeclaration*(name: string;
                                     nodeKind: CertificateNodeKind;
                                     node, sourceFile: string;
                                     sourceLine: int) {.dynOrStatic.} =
  ## Record one ``certificate "<name>", <handle>`` declaration. The
  ## ``certificate`` templates below call this with the call site, so a
  ## collision diagnostic can name it. The site's file is recorded as every
  ## DSL site is (``recipeSourceName``): relative to the recipe in a
  ## recipe-relative provider compile, which is the provider's working
  ## directory, so the provider stays shareable between copies of the
  ## recipe; the engine resolves it against the project root
  ## (``aggregateCertificateExportTable``).
  certificateDeclarationRegistry.add(CertificateExportEntry(
    name: name,
    nodeKind: nodeKind,
    node: node,
    sourceFile: sourceFile,
    sourceLine: sourceLine))

template certificate*(certName: string; handle: BuildActionDef) =
  ## Mark a build edge as producing the named certificate
  ## (Test-Certificates.md §"Marking a node"). ``certName`` becomes a target
  ## name exactly as ``target certName, handle`` would make it, so
  ## ``repro test <certName>`` and ``repro build <certName>`` select the edge.
  block:
    const reproCertificateSite = instantiationInfo(-1, fullPaths = true)
    const reproCertificateFile =
      recipeSourceName(reproCertificateSite.filename)
    registerCertificateDeclaration(certName, cnkAction, handle.id,
      reproCertificateFile, reproCertificateSite.line)

template certificate*(certName: string; handle: BuildTargetDef) =
  ## Mark a build target — a ``target``, an ``aggregate`` or a ``collect``
  ## — as producing the named certificate. The usual form names the
  ## aggregate after the certificate:
  ## ``certificate "unit-suite", aggregate("unit-suite", @[unit, integration])``.
  block:
    const reproCertificateSite = instantiationInfo(-1, fullPaths = true)
    const reproCertificateFile =
      recipeSourceName(reproCertificateSite.filename)
    registerCertificateDeclaration(certName, cnkTarget, handle.name,
      reproCertificateFile, reproCertificateSite.line)

const implicitCertificateName* = "test"
  ## Operator decision D15 (Test-Certificates TC-9a): whatever a plain
  ## ``repro test`` builds in a package — the node the selector ``test``
  ## resolves to — is marked ``certificate "test"`` with no declaration.

proc certificateDeclarationSite(file: string; line: int): string =
  if file.len == 0:
    "an unrecorded source location"
  else:
    file & ":" & $line

proc implicitTestCertificate(owningPackage: string;
                             targets: openArray[BuildTargetDef]):
    CertificateExportEntry =
  ## D15: the node a plain ``repro test`` builds in this package, marked
  ## ``certificate "test"``; an empty ``name`` when the package has none.
  ##
  ## ``repro test`` is ``repro build test``, and nothing synthesises a
  ## ``test`` selection from test edges: a project with no ``test`` name
  ## gets the ordinary unknown-target error. So the marking follows the
  ## selector ``test`` through the order ``lowerProviderSnapshot``
  ## (``resolveSelectorToActionId`` in ``repro_cli_support``) resolves it:
  ## an edge whose action id is ``test``, then a build target named
  ## ``test`` (``target``, ``aggregate`` or ``collect``), then a row of the
  ## target-export table named ``test`` — an edge whose implicit name is
  ## ``test``, for instance. Keep the two orders in step.
  for action in buildActionRegistry:
    if action.id == implicitCertificateName:
      return CertificateExportEntry(name: implicitCertificateName,
        owningPackage: owningPackage, nodeKind: cnkAction, node: action.id,
        implicit: true)
  for target in targets:
    if target.name == implicitCertificateName:
      return CertificateExportEntry(name: implicitCertificateName,
        owningPackage: owningPackage, nodeKind: cnkTarget, node: target.name,
        implicit: true, sourceFile: target.sourceFile,
        sourceLine: target.sourceLine)
  for row in targetExportRegistry.entries:
    if row.name != implicitCertificateName or
        row.owningPackage != owningPackage:
      continue
    var isTarget = false
    for target in targets:
      if target.name == row.actionId:
        isTarget = true
        break
    return CertificateExportEntry(name: implicitCertificateName,
      owningPackage: owningPackage,
      nodeKind: (if isTarget: cnkTarget else: cnkAction),
      node: row.actionId, implicit: true, sourceFile: row.sourceFile,
      sourceLine: row.sourceLine)

proc resolveCertificateExports*(owningPackage: string;
                                targets: var seq[BuildTargetDef]):
    CertificateExportTable {.dynOrStatic.} =
  ## Resolve this package's certificate declarations into its
  ## certificate-export table, and export each certificate name into the
  ## target-export table. Called by ``buildPackageFragment`` after the
  ## ``build:`` body ran and the explicit target rows were registered.
  ##
  ## * A name that already selects the marked node needs no new target: the
  ##   ``aggregate("unit-suite", ...)`` a ``certificate "unit-suite"`` wraps,
  ##   or the edge an implicit or ``target`` name already points at.
  ## * Otherwise the name is exported over the handle, appended to
  ##   ``targets`` as ``target`` (one edge) or as a one-member ``aggregate``
  ##   (a target), so the package's fragment emits it like any other.
  ## * A name declared twice, or one another export already uses for a
  ##   different node, raises naming both sites. ``test`` is the exception
  ##   to the second rule: an explicit ``certificate "test", h`` replaces the
  ##   implicit marking of the ``test`` target instead of colliding with it.
  ## * With no ``certificate "test", ...`` declaration, the node the
  ##   selector ``test`` resolves to is marked implicitly (D15; see
  ##   ``implicitTestCertificate``).
  ##
  ## The compile-time check in the ``package`` macro reports the literal
  ## cases first, at the declarations; this is the check for names and
  ## handles that are only known when the body runs.
  var declaredTest = false
  for i in 0 ..< certificateDeclarationRegistry.len:
    var entry = certificateDeclarationRegistry[i]
    entry.owningPackage = owningPackage
    let site = certificateDeclarationSite(entry.sourceFile, entry.sourceLine)
    if entry.name.len == 0:
      raise newException(ValueError,
        "certificate declared with an empty name at " & site)
    for j in 0 ..< i:
      let earlier = certificateDeclarationRegistry[j]
      if earlier.name == entry.name:
        raise newException(ValueError,
          "certificate name '" & entry.name & "' is declared twice in " &
            "package '" & owningPackage & "': first at " &
            certificateDeclarationSite(earlier.sourceFile,
              earlier.sourceLine) & ", again at " & site)
    if entry.name == implicitCertificateName:
      declaredTest = true
    var selectsNode = entry.nodeKind == cnkTarget and entry.node == entry.name
    var hasOther = false
    var other: TargetExportEntry
    if not selectsNode:
      for row in targetExportRegistry.entries:
        if row.name != entry.name or row.owningPackage != owningPackage:
          continue
        if entry.nodeKind == cnkAction and row.actionId == entry.node and
            row.kind in {tekImplicit, tekExplicit}:
          selectsNode = true
        elif not hasOther:
          hasOther = true
          other = row
    if hasOther and not selectsNode:
      if entry.name == implicitCertificateName:
        # D15: the explicit handle replaces the implicit marking; the
        # ``test`` target itself is left as declared.
        discard
      else:
        raise newException(ValueError,
          "certificate name '" & entry.name & "' declared at " & site &
            " collides with the target '" & entry.name & "' declared at " &
            certificateDeclarationSite(other.sourceFile, other.sourceLine) &
            " in package '" & owningPackage & "': a certificate name is a " &
            "target name, so it must name the same node or a new name")
    elif not selectsNode:
      let exported =
        case entry.nodeKind
        of cnkAction:
          BuildTargetDef(name: entry.name, actions: @[entry.node],
            kind: btkTarget, sourceFile: entry.sourceFile,
            sourceLine: entry.sourceLine)
        of cnkTarget:
          BuildTargetDef(name: entry.name, targets: @[entry.node],
            kind: btkAggregate, sourceFile: entry.sourceFile,
            sourceLine: entry.sourceLine)
      targets.add(exported)
      registerExplicitTargetExport(exported, owningPackage)
    result.entries.add(entry)
  if not declaredTest:
    let implicitEntry = implicitTestCertificate(owningPackage, targets)
    if implicitEntry.name.len > 0:
      result.entries.add(implicitEntry)

# ---------------------------------------------------------------------------
# Test-Certificates TC-9b — ``enactCertificatePolicy <policy>``.
#
# Test-Certificates.md §"The policy declaration": a repository adopts a shared
# branch policy by enacting it in its ``repro.nim``. The ``package`` macro
# lowers the statement to ``registerEnactedCertificatePolicy`` at module
# initialisation (and checks the policy's literal requirements at compile
# time, ``emitEnactedCertificatePolicy``). What is registered here reaches the
# CLI two ways, both carrying ``renderCertificatePolicyEmission``'s text:
#
# * written to ``$REPRO_EMIT_CERTIFICATE_POLICY`` when the recipe runs as the
#   main module of a provider, which is how ``repro lock refresh`` and the
#   staleness checks read it without building anything;
# * as a ``reprobuild.certificate-policy.v1`` metadata node of the package's
#   graph fragment (``buildPackageFragment``), which is how a certifying run's
#   lock-update node reads it from the graph it already evaluated.
# ---------------------------------------------------------------------------

var enactedCertificatePolicies: seq[tuple[packageName: string;
                                          policy: BranchCertificatePolicy]]
  ## Every policy enacted by a package compiled into this provider, keyed by
  ## the enacting package.
var emittedCertificatePolicyPackage = ""
  ## The main-module package whose policy was written to the emission file.

proc registerEnactedCertificatePolicy*(packageName: string;
                                       policy: BranchCertificatePolicy;
                                       mainModule: bool) {.dynOrStatic.} =
  ## Record ``packageName``'s enacted policy and, for the provider's main
  ## module only, write it to ``$REPRO_EMIT_CERTIFICATE_POLICY``. A recipe
  ## imported from a sibling (``uses:``) is not the main module, so a
  ## sibling's own policy never reaches this repository's lock.
  ##
  ## The write is EAGER, at registration, for the reason
  ## ``LockFilesEmitEnvVar`` documents: an exit proc that reads module
  ## globals runs after they are destroyed.
  for entry in enactedCertificatePolicies:
    if entry.packageName == packageName:
      raise newException(ValueError, "package '" & packageName &
        "' enacts a certificate policy twice")
  enactedCertificatePolicies.add((packageName: packageName, policy: policy))
  if not mainModule:
    return
  let path = getEnv(CertificatePolicyEmitEnvVar)
  if path.len == 0:
    return
  if emittedCertificatePolicyPackage.len > 0 and
      emittedCertificatePolicyPackage != packageName:
    # repro.lock carries one policy per repository; two enacting packages
    # in one recipe would make which one it records an accident of order.
    raise newException(ValueError, "packages '" &
      emittedCertificatePolicyPackage & "' and '" & packageName &
      "' both enact a certificate policy in one recipe; repro.lock " &
      "records one policy per repository, so enact it in one package")
  emittedCertificatePolicyPackage = packageName
  writeFile(path, renderCertificatePolicyEmission(policy, packageName))

proc enactedCertificatePolicy*(packageName: string;
                               policy: var BranchCertificatePolicy): bool
    {.dynOrStatic.} =
  ## The policy ``packageName`` enacts, if any.
  for entry in enactedCertificatePolicies:
    if entry.packageName == packageName:
      policy = entry.policy
      return true
  false

proc resetStateGroupRegistry*() {.dynOrStatic.} =
  ## Named-Runnable-Edges N0: test / re-evaluation seam — clear the
  ## collected named resource subgraphs.
  stateGroupRegistry.setLen(0)

proc registerStateGroup*(group: StateGroupDef) {.dynOrStatic.} =
  ## Named-Runnable-Edges N0: append one ``stateGroup "name":`` record.
  ## Called by ``repro_resources``'s ``stateGroup`` surface after it has
  ## captured the member resource addresses declared inside the block.
  stateGroupRegistry.add(group)

proc registeredStateGroups*(): seq[StateGroupDef] {.dynOrStatic.} =
  ## Named-Runnable-Edges N0: the named resource subgraphs collected so
  ## far, in declaration order.
  stateGroupRegistry

proc stateGroupMembers*(name: string): seq[string] {.dynOrStatic.} =
  ## Named-Runnable-Edges N0: resolve a ``stateGroup`` name to exactly its
  ## member resource addresses (declaration order). Empty seq when the
  ## name is unknown — the resolver seam N2 consults for reconcile.
  for group in stateGroupRegistry:
    if group.name == name:
      return group.members
  @[]

# Named-Runnable-Edges N2: the resource-lane graph the CLI's leased-consumes
# bridge reconciles lives ONLY in the recipe-evaluation process (the provider
# child) — ``collectedResources()`` + ``registeredStateGroups()`` are populated
# while ``buildProc()`` runs, and the provider fragment the CLI reads back
# carries only build-lane nodes. To carry the ``stateGroup`` resource subgraph
# to the CLI, ``buildPackageFragment`` emits it as a ``gnkMetadata`` node — but
# ``repro_project_dsl`` cannot import ``repro_resources`` (the layering runs the
# other way, see ``run_edge.nim``). This hook inverts the dependency: at module
# init ``repro_resources`` registers an encoder that serializes the collected
# resource graph + state-group membership; the fragment builder invokes it (if
# set) and attaches the returned payload. Unset (a project that links no
# ``repro_resources``) ⇒ empty payload ⇒ no node ⇒ byte-identical to pre-N2.
var resourceGraphHarvestHook: proc(): string {.gcsafe.} = nil

proc setResourceGraphHarvestHook*(hook: proc(): string {.gcsafe.}) =
  ## Named-Runnable-Edges N2: install the resource-graph encoder
  ## ``repro_resources`` provides (``encodeCollectedResourceGraphPayload``).
  ## Idempotent — the last writer wins; ``repro_resources`` sets it once at
  ## module init.
  resourceGraphHarvestHook = hook

proc harvestResourceGraphPayload*(): string =
  ## Named-Runnable-Edges N2: the encoded resource-lane graph payload for the
  ## current package's ``buildProc()`` evaluation, or ``""`` when no
  ## ``repro_resources`` encoder is linked / no resources were declared.
  if resourceGraphHarvestHook == nil: ""
  else: resourceGraphHarvestHook()

proc recordCommandAction*(id: string; call: PublicCliCall;
                          deps: openArray[string] = [];
                          extraInputs: openArray[string] = [];
                          extraOutputs: openArray[string] = [];
                          pool = "";
                          poolUnits = 1'u32;
                          depfile = "";
                          cacheable = true;
                          commandStatsId = "";
                          dependencyPolicy = defaultDependencyPolicy();
                          nonDeterminism = ndpUnblessed;
                          nonDeterminismJustification = "";
                          actionCachePolicy = defaultActionCachePolicy();
                          extraEnv: openArray[(string, string)] = []):
    BuildActionDef {.dynOrStatic.} =
  var inputs = declaredInputPaths(call)
  var outputs = declaredOutputPaths(call)
  for item in extraInputs:
    inputs.addUniquePath(item)
  for item in extraOutputs:
    outputs.addUniquePath(item)
  buildAction(
    id,
    call,
    deps = deps,
    inputs = inputs,
    outputs = outputs,
    pool = pool,
    poolUnits = poolUnits,
    depfile = depfile,
    cacheable = cacheable,
    commandStatsId = commandStatsId,
    dependencyPolicy = dependencyPolicy,
    nonDeterminism = nonDeterminism,
    nonDeterminismJustification = nonDeterminismJustification,
    actionCachePolicy = actionCachePolicy,
    env = extraEnv)

proc setRegisteredActionTargetNames*(actionId: string;
                                     names: openArray[string]) {.dynOrStatic.} =
  ## Named-Targets M1: write the computed implicit target names back
  ## onto the registry's ``BuildActionDef`` so that downstream consumers
  ## (graph emission, ``repro graph``, ``repro why``) see the same names
  ## as the per-package target-export table. The lookup walks the
  ## registry in registration order; on hit the entry is updated in
  ## place. No-op when the id is not present (defensive — the wrapper
  ## always calls this immediately after ``recordToolInvocation``).
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].targetNames = @names
      return

proc withStateDependentPeak*(action: BuildActionDef): BuildActionDef
    {.discardable, dynOrStatic.} =
  ## Mark an already-registered action as one whose tool keeps state that
  ## decides its peak memory (``BuildActionDef.stateDependentPeak``), so
  ## RunQuota never caps it from the command's history. For a recipe whose
  ## edge comes from a typed call or constructor that has no parameter for
  ## it, e.g. ``withStateDependentPeak(sh(command = "cargo build ..."))``.
  ## The registry entry is updated in place and the marked action returned.
  ## An action that is not registered is returned marked and nothing else
  ## changes.
  result = action
  result.stateDependentPeak = true
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == action.id:
      buildActionRegistry[i].stateDependentPeak = true
      return

proc withNetworkEscapeHatch*(action: BuildActionDef;
                             justification: string): BuildActionDef
    {.discardable, dynOrStatic.} =
  ## Declare the network escape hatch (``BuildActionDef.networkEscapeHatch``)
  ## on an already-registered action whose constructor has no parameter
  ## for it, as ``buildAction(networkEscapeHatch = ...)`` does for its own
  ## edges. ``justification`` must say why the step has to reach the
  ## network; run-time ``netDenied`` enforcement refuses the step's
  ## connections otherwise. The registry entry is updated in place and the
  ## marked action returned; an action that is not registered is returned
  ## marked and nothing else changes. Like ``buildAction``, a blank
  ## justification is not filtered here: the engine refuses it when it
  ## lowers the edge.
  result = action
  # SEC-866: the standard library's shell-fetch hatch is not for recipes.
  let declared = stdlibFetchHatchText(justification, false, action.id)
  result.networkEscapeHatch = declared
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == action.id:
      buildActionRegistry[i].networkEscapeHatch = declared
      return

proc appendRegisteredActionToolIdentityRefs*(actionId: string;
                                             refs: openArray[string]) {.dynOrStatic.} =
  ## DSL-port M9.R.14e.5 — append the given ``refs`` to the registry
  ## entry's ``toolIdentityRefs`` seq, in source-declaration order,
  ## deduping against the existing entries. Used by
  ## ``meson_package`` / ``autotools_package`` / ``cmake_package``
  ## constructors to fold the recipe's ``nativeBuildDeps`` +
  ## ``buildDeps`` into the typed-tool setup/configure/install action's
  ## ``toolIdentityRefs`` AFTER the typed-tool wrapper has already
  ## registered the action with the legacy ``toolIdentityRefs = @[]``.
  ##
  ## Without this, the M9.R.14e.1 from-source resolver's
  ## ``pkgConfigSearchList`` etc. never make it into the meson/cmake/
  ## autotools action's env at fork time because the typed-tool wrapper
  ## doesn't auto-add the recipe's deps to the action's refs. No-op
  ## when the id is not present (defensive — same shape as
  ## ``setRegisteredActionTargetNames``).
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      for refName in refs:
        if refName.len == 0: continue
        var found = false
        for existing in buildActionRegistry[i].toolIdentityRefs:
          if existing == refName:
            found = true
            break
        if not found:
          buildActionRegistry[i].toolIdentityRefs.add(refName)
      return

proc setRegisteredActionPackageToolIdentityRefs*(
    actionId: string;
    refs: openArray[string];
    kinds: openArray[ToolIdentityRefKind]) {.dynOrStatic.} =
  ## Record, on an already-registered action, the tool references it takes
  ## from its package's declaration (``BuildActionDef.packageToolIdentityRefs``)
  ## with their parallel platform roles. Replaces whatever was recorded:
  ## the list is a function of the package declaration, so a second call
  ## states the same thing again rather than adding to it. ``kinds`` must be
  ## as long as ``refs``. No-op when the id is absent (same shape as
  ## ``appendRegisteredActionToolIdentityRefs``).
  if refs.len != kinds.len:
    raise newException(ValueError,
      "setRegisteredActionPackageToolIdentityRefs: " & $refs.len &
      " refs but " & $kinds.len & " kinds for action " & actionId)
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].packageToolIdentityRefs = @refs
      buildActionRegistry[i].packageToolIdentityRefKinds = @kinds
      return

proc appendRegisteredActionRemoveBeforeRun*(actionId: string;
                                            call: PublicCliCall;
                                            flags: openArray[string]) {.dynOrStatic.} =
  ## Record, on an already-registered action, the output paths a typed tool
  ## declared with ``cli: removeBeforeRun <flag>...``: the values the call
  ## supplied for those flags, in declaration order, deduplicated. A flag
  ## the call did not supply contributes nothing. The generated typed-tool
  ## wrapper calls this right after ``recordToolInvocation``; the macro has
  ## already checked that each flag is an output (``role = output``), so
  ## every path recorded here is one of the action's declared outputs. No-op
  ## when the id is absent.
  var paths: seq[string] = @[]
  for flagName in flags:
    for arg in call.arguments:
      if arg.name == flagName:
        paths.addRoleValues(arg)
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      for path in paths:
        if path.len > 0 and path notin buildActionRegistry[i].removeBeforeRun:
          buildActionRegistry[i].removeBeforeRun.add(path)
      return

proc markRegisteredActionOptionalOutputs*(action: var BuildActionDef;
                                           call: PublicCliCall;
                                           flags: openArray[string]) {.dynOrStatic.} =
  ## Reclassify only tool-declared output parameters; present candidates
  ## remain owned cache artifacts, while an absent candidate is no promise.
  var paths: seq[string] = @[]
  for flagName in flags:
    for arg in call.arguments:
      if arg.name == flagName:
        paths.addRoleValues(arg)
  # The wrapper calls this right after registering ``action``, so the
  # entry is the LAST one with its id. Searching from the front would find
  # an earlier registration that reused the id (a typed call repeated with
  # the same arguments, as in one process's successive package
  # evaluations) and hand back that entry -- without this call's ``env``
  # and other fields -- in place of the caller's action.
  for i in countdown(buildActionRegistry.len - 1, 0):
    if buildActionRegistry[i].id == action.id:
      for path in paths:
        if path.len == 0:
          continue
        if path notin buildActionRegistry[i].optionalOutputs:
          buildActionRegistry[i].optionalOutputs.add(path)
        var required: seq[string] = @[]
        for output in buildActionRegistry[i].outputs:
          if output != path:
            required.add(output)
        buildActionRegistry[i].outputs = required
      action = buildActionRegistry[i]
      return

proc appendRegisteredActionSubToolRefs*(actionId: string;
                                        refs: openArray[string]) {.dynOrStatic.} =
  ## Record the typed tool's own bare-name sub-tools (``cli: subTools``) on
  ## an already-registered action, in declaration order, deduplicated. The
  ## generated typed-tool wrapper calls this right after
  ## ``recordToolInvocation``; see ``BuildActionDef.subToolRefs`` for how
  ## these differ from ``toolIdentityRefs``. No-op when the id is absent.
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      for refName in refs:
        if refName.len > 0 and
            refName notin buildActionRegistry[i].subToolRefs:
          buildActionRegistry[i].subToolRefs.add(refName)
      return

proc envPassthroughNameProblem*(name: string): string =
  ## Why ``name`` cannot be declared environment passthrough by a tool's
  ## ``cli:`` block (``envPassthrough``), or "" when it can. One rule for the
  ## three places that check a declared name: the directive's string literals
  ## (refused while the macro expands), the names of a ``const`` list the
  ## directive references (refused by the check the typed wrapper generates,
  ## ``envPassthroughNamesProblem``), and nowhere else -- an edge-level
  ## ``appendRegisteredActionEnvPassthrough`` keeps its own runtime refusal.
  ##
  ## Deliberately NOT ``{.dynOrStatic.}``: the generated check evaluates it at
  ## compile time, which a proc whose body is replaced by an import cannot do.
  ##
  ## ``PATH`` is refused in any letter case (Windows treats environment names
  ## case-insensitively): an action's PATH class is decided by its tool
  ## references, and a declared passthrough would take a hermetic ``PATH`` out
  ## of the edge's key while the edge is still counted as hermetic (the same
  ## rule ``withEdgeEnvPassthrough`` enforces where the edge is lowered).
  if name.len == 0:
    "envPassthrough cannot name an empty variable: a passthrough entry " &
      "is keyed by its NAME, and an empty name keys nothing"
  elif cmpIgnoreCase(name, "PATH") == 0:
    "envPassthrough cannot name `" & name & "`: an action's PATH class is " &
      "decided by its tool references, and a passthrough PATH would take " &
      "a hermetic PATH out of the edge's key"
  else:
    ""

proc envPassthroughNamesProblem*(names: openArray[string];
                                 site: string): string =
  ## The first ``envPassthroughNameProblem`` among ``names``, prefixed with
  ## ``site`` (which declaration it came from), or "" when every name is
  ## acceptable. The typed wrapper generated for a ``cli:`` scope that
  ## references a const list by name evaluates this at compile time and turns
  ## a non-empty answer into a compile error.
  for name in names:
    let problem = envPassthroughNameProblem(name)
    if problem.len > 0:
      return site & ": " & problem
  ""

proc appendRegisteredActionEnvPassthrough*(actionId: string;
                                           names: openArray[string]) {.dynOrStatic.} =
  ## Name, on an already-registered action, environment variables whose HOST
  ## value it reads (``BuildActionDef.envPassthrough``): keyed by name only,
  ## never by value. Appended in the given order, deduplicated, empty names
  ## skipped. A TOOL that reads such a variable declares it once, with
  ## ``envPassthrough`` in its ``cli:`` block, and the typed wrapper the block
  ## generates calls this on every edge it records (the ``nim`` tool's ``c``
  ## subcommand and the temp-directory names). Call it directly for an
  ## edge-specific name, or for an edge that is not recorded through a typed
  ## wrapper (the ``ct_test_nim_unittest`` compile). No-op when the id is
  ## absent.
  ##
  ## Searches from the END, like ``markRegisteredActionOptionalOutputs``: a
  ## typed call repeated with the same arguments registers a second entry
  ## under the same id, and the caller's edge is the one it just registered.
  ##
  ## ``PATH`` is refused here, at recipe evaluation, and again where the
  ## edge is lowered (``withEdgeEnvPassthrough``): whether an edge's
  ## ``PATH`` is the host's is decided from its tool references, and a
  ## declared passthrough would take a hermetic ``PATH`` out of its key.
  for name in names:
    if cmpIgnoreCase(name, "PATH") == 0:
      raise newException(ValueError,
        "action " & actionId & " cannot declare `" & name & "` as " &
          "environment passthrough: an action's PATH class is decided by " &
          "its tool references")
  for i in countdown(buildActionRegistry.len - 1, 0):
    if buildActionRegistry[i].id == actionId:
      for name in names:
        if name.len > 0 and name notin buildActionRegistry[i].envPassthrough:
          buildActionRegistry[i].envPassthrough.add(name)
      return

proc appendRegisteredActionEnvPassthrough*(action: var BuildActionDef;
                                           names: openArray[string]) {.dynOrStatic.} =
  ## As above, for a constructor holding the handle it was returned: the
  ## names go on the registry entry the graph is built from AND on
  ## ``action``, so the handle the constructor returns agrees with the edge.
  appendRegisteredActionEnvPassthrough(action.id, names)
  for name in names:
    if name.len > 0 and name notin action.envPassthrough:
      action.envPassthrough.add(name)

proc scratchEnvNameProblem*(name: string): string =
  ## Why ``name`` cannot be declared a scratch-directory variable
  ## (``scratchEnv`` in a tool's ``cli:`` block, or ``buildAction``'s
  ## ``scratchEnv``), or "" when it can: an empty name, a name holding ``=``,
  ## and ``PATH`` in any letter case (a search path, never a place for an
  ## action's own files). The engine applies the same rule when the graph is
  ## built (``scratchEnvProblem``), with the conflicts against ``env`` and
  ## ``envPassthrough``. Not ``{.dynOrStatic.}``: the ``cli:`` macro
  ## evaluates it at compile time.
  if name.len == 0:
    "scratchEnv cannot name an empty variable"
  elif '=' in name:
    "scratchEnv cannot name `" & name & "`: a variable name holds no `=`"
  elif cmpIgnoreCase(name, "PATH") == 0:
    "scratchEnv cannot name `" & name & "`: PATH is a search path, not a " &
      "place for the action's own files"
  else:
    ""

proc appendRegisteredActionScratchEnv*(actionId: string;
                                       names: openArray[string]) {.dynOrStatic.} =
  ## Name, on an already-registered action, environment variables the engine
  ## gives a fresh directory of its own (``BuildActionDef.scratchEnv``;
  ## Edge-Derived-Identities.md §3.4, decision 20). A TOOL declares them
  ## once, with ``scratchEnv`` in its ``cli:`` block, and the typed wrapper
  ## the block generates calls this on every edge it records. The union
  ## applies: names are appended in the given order and deduplicated, so a
  ## call site adds to its tool's names and can never drop one. No-op when
  ## the id is absent. Searches from the END, as
  ## ``appendRegisteredActionEnvPassthrough`` does.
  for name in names:
    let problem = scratchEnvNameProblem(name)
    if problem.len > 0:
      raise newException(ValueError, "action " & actionId & ": " & problem)
  for i in countdown(buildActionRegistry.len - 1, 0):
    if buildActionRegistry[i].id == actionId:
      for name in names:
        if name notin buildActionRegistry[i].scratchEnv:
          buildActionRegistry[i].scratchEnv.add(name)
      return

proc appendRegisteredActionScratchEnv*(action: var BuildActionDef;
                                       names: openArray[string]) {.dynOrStatic.} =
  ## As above, for a constructor holding the handle it was returned.
  appendRegisteredActionScratchEnv(action.id, names)
  for name in names:
    if name notin action.scratchEnv:
      action.scratchEnv.add(name)

proc classifyRegisteredActionToolIdentityRefs*(
    actionId: string;
    buildRefs: openArray[string];
    runtimeRefs: openArray[string] = []) {.dynOrStatic.} =
  ## Populate the platform-role list parallel to an already-registered
  ## action's tool refs. Typed-tool refs and native build dependencies are
  ## BUILD-platform tools; explicit build/runtime dependencies target the
  ## HOST platform. Build classification wins when a selector appears in
  ## both lists because its headers and libraries must precede the native
  ## toolchain's transitive sysroot.
  proc containsRef(refs: openArray[string]; name: string): bool =
    for candidate in refs:
      if candidate == name:
        return true

  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id != actionId:
      continue
    buildActionRegistry[i].toolIdentityRefKinds.setLen(0)
    for refName in buildActionRegistry[i].toolIdentityRefs:
      if containsRef(buildRefs, refName):
        buildActionRegistry[i].toolIdentityRefKinds.add(tirkBuild)
      elif containsRef(runtimeRefs, refName):
        buildActionRegistry[i].toolIdentityRefKinds.add(tirkRuntime)
      else:
        buildActionRegistry[i].toolIdentityRefKinds.add(tirkNative)
    return

proc appendRegisteredActionTypedOutput*(actionId: string;
                                        fieldName: string;
                                        types: openArray[string];
                                        path: string) {.dynOrStatic.} =
  ## Typed-Outputs M1: append one ``BuildActionTypedOutput`` row to the
  ## registry entry's ``typedOutputs`` list. The typed-tool wrapper
  ## proc calls this once per ``TypedOutputDef`` immediately after
  ## ``recordToolInvocation`` so the engine artifact carries the
  ## resolved (fieldName, types, path) triple. No-op when the id is
  ## not present (defensive — same shape as
  ## ``setRegisteredActionTargetNames``).
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].typedOutputs.add(BuildActionTypedOutput(
        fieldName: fieldName,
        types: @types,
        path: path))
      return

proc setRegisteredActionDeclaredOutputs*(actionId: string;
                                         outputs: openArray[string])
    {.dynOrStatic.} =
  ## DSL-port M9.R.79.2 — set the registry entry's ``declaredOutputs``
  ## seq in place.  Used by ``meson_package`` / ``autotools_package`` /
  ## ``cmake_package`` constructors to declare the write-root scope for
  ## typed-tool edges AFTER the typed-tool wrapper has already
  ## registered the action with the default empty seq.  Mirrors the
  ## ``appendRegisteredActionToolIdentityRefs`` pattern (M9.R.14e.5)
  ## but uses set-semantics because each edge has one write scope
  ## known at construction time.
  ##
  ## The engine's ``validateGraph`` R7 pairwise-overlap pass grades
  ## ``declaredOutputs`` at graph-time; missing entries no-op per the
  ## R7 relaxation for empty seqs (M9.R.75 Phase B).  No-op when
  ## ``actionId`` is not present (defensive — same shape as the
  ## rest of the ``setRegisteredAction*`` family).
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].declaredOutputs = @outputs
      return

proc setRegisteredActionDependencyPolicy*(
    actionId: string;
    policy: BuildActionDependencyPolicy) {.dynOrStatic.} =
  ## Replace the dependency policy on an action that a typed-tool wrapper has
  ## already registered. Package constructors use this when an upstream build
  ## emits a recognized dependency report and therefore does not need the
  ## wrapper's opaque-tool monitoring default.
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].dependencyPolicy = policy
      return

proc setRegisteredActionInputs*(actionId: string;
                                inputs: openArray[string]) {.dynOrStatic.} =
  ## Replace role-derived inputs on an already-registered typed-tool action.
  ## Multi-stage package constructors use this when a command consumes and
  ## mutates the same build tree: the immutable phase stamp is the declared
  ## input, while the automatic monitor continues to discover source and tool
  ## inputs outside that mutable tree.
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].inputs = @inputs
      return

proc setRegisteredActionPublish*(actionId: string;
                                 publishToBinaryCache: bool;
                                 cacheEntryIdentity: Option[CacheEntryIdentity])
    {.dynOrStatic.} =
  ## L3 PUBLISH-SCOPE (public-interface tagging for hand-authored
  ## ``build:`` blocks). Stamp the binary-cache publish tag +
  ## ``cacheEntryIdentity`` onto an already-registered action IN PLACE.
  ##
  ## The typed-tool wrapper procs (e.g. ``nim.c``) register their
  ## ``BuildActionDef`` through ``recordToolInvocation`` /
  ## ``recordCommandAction``, neither of which forwards the publish
  ## fields (only the from-source conventions, which call ``buildAction``
  ## directly, do). Rather than thread two more params through the whole
  ## macro-generated typed-tool surface, the ``nim.c`` alias records the
  ## action first, then calls this helper to tag the artifact whose
  ## output IS a declared public-interface member of the package.
  ##
  ## Mirrors the ``setRegisteredAction*`` family: walk the registry in
  ## registration order, update the first entry whose id matches, no-op
  ## when the id is absent (defensive — the alias always calls this
  ## immediately after the wrapper registered the action).
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].publishToBinaryCache = publishToBinaryCache
      buildActionRegistry[i].cacheEntryIdentity = cacheEntryIdentity
      return

proc setRegisteredActionReadOnlyRoots*(actionId: string;
                                       roots: openArray[string])
    {.dynOrStatic.} =
  ## DSL-port M9.R.79.2 — set the registry entry's ``readOnlyRoots``
  ## seq in place.  Used by ``meson_package`` / ``autotools_package`` /
  ## ``cmake_package`` constructors to declare the nominally-read-only
  ## source scope for typed-tool edges AFTER the typed-tool wrapper
  ## has already registered the action with the default empty seq.
  ## Mirrors ``setRegisteredActionDeclaredOutputs`` (see there for the
  ## full rationale).
  ##
  ## The engine's ``detectSourceWrites`` / ``collectEvidence`` R6
  ## post-hoc monitor check grades ``readOnlyRoots`` at execution
  ## time; missing entries no-op per the R6 fetch-carve-out (M9.R.75
  ## Phase C).  No-op when ``actionId`` is not present.
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].readOnlyRoots = @roots
      return

proc setRegisteredActionCwd*(actionId: string; kind: ActionCwdKind;
                             customPath: string) {.dynOrStatic.} =
  ## M9.R.84 — set the registry entry's canonical execution root in
  ## place. Used by higher-level constructors when a typed tool's argv
  ## has a build-directory concept but monitor evidence must be folded
  ## against the actual process cwd. Mirrors the write-scope mutators
  ## above: generated typed-tool wrappers register the action first,
  ## then constructors stamp the more precise policy fields.
  for i in 0 ..< buildActionRegistry.len:
    if buildActionRegistry[i].id == actionId:
      buildActionRegistry[i].cwdKind = kind
      buildActionRegistry[i].cwdCustomPath = customPath
      return

proc recordToolInvocation*(id: string; call: PublicCliCall;
                           deps: openArray[string] = [];
                           extraInputs: openArray[string] = [];
                           extraOutputs: openArray[string] = [];
                           pool = "";
                           poolUnits = 1'u32;
                           depfile = "";
                           cacheable = true;
                           commandStatsId = "";
                           dependencyPolicy = defaultDependencyPolicy();
                           nonDeterminism = ndpUnblessed;
                           nonDeterminismJustification = "";
                           actionCachePolicy = defaultActionCachePolicy();
                           extraEnv: openArray[(string, string)] = []):
    BuildActionDef {.dynOrStatic.} =
  ## MR10: ``extraEnv`` carries per-edge env-var additions. Each entry
  ## is appended to the spawned process's env table by the CLI's
  ## action-realisation path (``repro_cli_support`` lowering of the
  ## ``BuildActionDef`` payload to ``BuildAction.env``). The engine
  ## inherits the parent process env unconditionally; ``extraEnv``
  ## extends rather than replaces.
  recordCommandAction(
    id,
    call,
    deps = deps,
    extraInputs = extraInputs,
    extraOutputs = extraOutputs,
    pool = pool,
    poolUnits = poolUnits,
    depfile = depfile,
    cacheable = cacheable,
    commandStatsId = commandStatsId,
    dependencyPolicy = dependencyPolicy,
    nonDeterminism = nonDeterminism,
    nonDeterminismJustification = nonDeterminismJustification,
    actionCachePolicy = actionCachePolicy,
    extraEnv = extraEnv)

proc prepareObject*(tool: ReproHcr; input, output: string;
                    functionName = ""; segmentName = "__HCR"; actionId = "";
                    deps: openArray[string] = [];
                    after: openArray[BuildActionDef] = [];
                    cacheable = true; commandStatsId = "";
                    actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinHcrCall("prepareObject", [
    inputArg("input", input),
    outputArg("output", output),
    cliArg("function", functionName),
    cliArg("segment", segmentName)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("hcr-prepareObject", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

proc machoSegmentLinkFlags*(tool: ReproHcr; segmentName = "__HCR"): string {.dynOrStatic.} =
  discard tool
  when defined(macosx):
    "-Wl,-segprot," & segmentName & ",rwx,rwx"
  else:
    ""

proc patchableFunctionEntryFlag*(tool: ReproHcr; entryBytes = 16;
                                 entryOffset = 0): string {.dynOrStatic.} =
  discard tool
  "-fpatchable-function-entry=" & $entryBytes & "," & $entryOffset

proc buildIdLinkFlag*(tool: ReproHcr; style = "sha1"): string {.dynOrStatic.} =
  ## HLX-M1. ``HCR/Linux-ELF-Provider.md`` §7.3 makes build-id verification
  ## mandatory: the provider reads symbols from the object's file on disk and
  ## must prove that file still describes the bytes in memory, because in a
  ## hot-reload workflow a rebuild is exactly what just happened. Without a
  ## ``.note.gnu.build-id`` there is nothing to compare and the object is
  ## refused with ``elf-build-id-absent``.
  ##
  ## The design calls ``--build-id`` "the default on all mainstream Linux
  ## toolchains". MEASURED, IT IS NOT: the GCC/binutils in this repo's dev
  ## shell emits no build-id unless asked, and the real Godot engine build this
  ## campaign targets has none either. So the flag is asserted here rather than
  ## assumed — it is the difference between a patchable target and one the
  ## provider must decline.
  ##
  ## Mach-O has its own UUID load command and needs no equivalent flag, so this
  ## is empty off Linux.
  discard tool
  when defined(linux):
    "-Wl,--build-id=" & style
  else:
    ""

proc functionAlignmentFlag*(tool: ReproHcr;
                            alignment = 16): string {.dynOrStatic.} =
  ## HLX-M0. Alignment is a PRECONDITION of atomic publication, not an
  ## assumption, and it does not hold by default: measured, GCC 15.2 with
  ## ``-O2 -fpatchable-function-entry=8,4`` and no ``-falign-functions`` puts
  ## the second function of a TU at section offset ``0x14``, which is not even
  ## 4-byte aligned. See ``HCR/Linux-ELF-Provider.md`` §4.2. The provider still
  ## COMPUTES the window and refuses a site that has none, so this flag makes
  ## the check pass by construction rather than substituting for it.
  discard tool
  "-falign-functions=" & $alignment

proc patchableCompileFlags*(tool: ReproHcr; entryBytes = 0;
                            entryOffset = 0;
                            alignment = 16): seq[string] {.dynOrStatic.} =
  ## The patchable-TU compile profile for the host architecture.
  ##
  ## ``HCR/Linux-ELF-Provider.md`` §4.3 settles the operand, which three
  ## documents previously disagreed about: ``-fpatchable-function-entry=N[,M]``
  ## counts NOP *instructions*, and ``M`` moves the entry label, so the M25
  ## fixture's ``=8,4`` leaves only four usable bytes after the entry — not
  ## enough for a five-byte ``E9 rel32``, let alone the eight-byte aligned
  ## window this provider requires. The profile is therefore ``=16,0`` on
  ## x86_64 (16 single-byte NOPs) and ``=4,0`` on aarch64 (4 x 4 = 16 bytes),
  ## plus ``-falign-functions=16``.
  ##
  ## ``entryBytes = 0`` means "use the architecture default"; pass a value to
  ## override.
  when defined(windows):
    ## HWG-M0 / HX-W-0. MSVC x86_64 does not use an in-function GCC/Clang
    ## sled. The linked PE gets its six pre-entry bytes from LINK's
    ## `/FUNCTIONPADMIN:6`; the compile half supplies the full PDB and forbids
    ## whole-program code generation so a private function remains resolvable
    ## and independently patchable. ICF is a linker decision below.
    discard tool
    discard entryBytes
    discard entryOffset
    discard alignment
    result = @["/Zi", "/GL-"]
  else:
    let nopCount =
      if entryBytes > 0: entryBytes
      elif hostCPU == "arm64": 4
      else: 16
    result = @[
      patchableFunctionEntryFlag(tool, nopCount, entryOffset),
      functionAlignmentFlag(tool, alignment)
    ]
    when defined(linux):
      ## HLX-M8, ``HCR/Linux-ELF-Provider.md`` §9. TLS is the hard case: a
      ## patch body that references a *new* thread-local cannot get a slot,
      ## because initial-exec and local-exec offsets are assigned at link time
      ## out of the module's ``PT_TLS`` and a running process has no room to
      ## extend it. The provider therefore REFUSES patches that introduce new
      ## TLS variables (``elf-new-tls-variable``, raised by the ELF analyzer).
      ##
      ## What this flag changes is the other half — which *existing* TLS
      ## variables a patch may reference. Under global-dynamic every access
      ## goes through ``__tls_get_addr`` with a relocation the in-memory linker
      ## can resolve at patch time; under initial-exec or local-exec the offset
      ## is baked in, and a patch compiled against one module layout is
      ## silently wrong against another. §9: "the patchable build profile
      ## should prefer ``-ftls-model=global-dynamic`` for patchable TUs to
      ## widen what is accepted."
      ##
      ## Linux-only: the model names are an ELF TLS concept. Mach-O and PE use
      ## different mechanisms and GCC/Clang reject the flag's premise there.
      result.add "-ftls-model=global-dynamic"

proc patchableLinkFlags*(tool: ReproHcr; segmentName = "__HCR";
                         buildIdStyle = "sha1"): seq[string] {.dynOrStatic.} =
  ## The patchable-TU LINK profile, as distinct from the compile profile.
  ##
  ## HLX-M1 adds ``--build-id`` here, because design §7.3's verification is a
  ## link-time requirement and not a compile-time one: the note is produced by
  ## the linker. Without it every object this provider is pointed at is refused
  ## with ``elf-build-id-absent`` — correctly, but uselessly.
  ##
  ## The macOS segment-protection flag is carried alongside so that a target
  ## has one place to ask for "the flags the HCR provider needs at link time"
  ## on either platform.
  when defined(windows):
    ## The Windows v1 profile is PDB-centered and quiescence-only. These are
    ## deliberately emitted here rather than repeated in SCons/CMake recipes:
    ## `/FUNCTIONPADMIN:6` is the declaration the provider validates in the
    ## linked image, while DEBUG/NOICF/non-incremental linking preserve the
    ## one-to-one PDB RVA and function-entry contract.
    discard tool
    discard segmentName
    discard buildIdStyle
    result = @[
      "/DEBUG:FULL",
      "/FUNCTIONPADMIN:6",
      "/INCREMENTAL:NO",
      "/OPT:NOICF"
    ]
  else:
    result = @[]
    let segment = machoSegmentLinkFlags(tool, segmentName)
    if segment.len > 0:
      result.add segment
    let buildId = buildIdLinkFlag(tool, buildIdStyle)
    if buildId.len > 0:
      result.add buildId

proc copyFile*(tool: ReproFs; source, output: string; actionId = "";
               deps: openArray[string] = [];
               after: openArray[BuildActionDef] = [];
               cacheable = true; commandStatsId = "";
               actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinFsCall("copyFile", [
    inputArg("source", source),
    outputArg("output", output)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("copyFile", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

proc ensureDir*(tool: ReproFs; path: string; actionId = "";
                deps: openArray[string] = [];
                after: openArray[BuildActionDef] = [];
                commandStatsId = ""):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinFsCall("ensureDir", [
    outputArg("path", path)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("ensureDir", path)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy())

proc writeText*(tool: ReproFs; output, text: string; actionId = "";
                deps: openArray[string] = [];
                after: openArray[BuildActionDef] = [];
                cacheable = true; commandStatsId = "";
                actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinFsCall("writeText", [
    outputArg("output", output),
    cliArg("text", text)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("writeText", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

proc escapeMakeDepfilePath(path: string): string =
  ## Escape one path for the make-format depfile grammar
  ## ``repro_depfile.parseMakeLikeText`` accepts: a backslash escapes the
  ## Make meta-characters (space, tab, ``:``, ``#``, ``$``, ``\``) and is a
  ## literal character otherwise, and ``$`` doubles.
  result = newStringOfCap(path.len + 8)
  for ch in path:
    case ch
    of ' ', '\t', ':', '#', '\\':
      result.add('\\')
      result.add(ch)
    of '$':
      result.add("$$")
    else:
      result.add(ch)

proc unmonitorableActionDepfileText*(output: string;
                                     inputs: openArray[string];
                                     reason: string): string =
  ## The make-format depfile text ``unmonitorableActionDepfile`` writes, and
  ## the guards it enforces. Separated from the edge-emitting proc so the
  ## guards and the generated syntax can be exercised without a ``build:``
  ## block; see that proc for what this route means.
  var declared: seq[string] = @[]
  for path in inputs:
    if path.len > 0 and path notin declared:
      declared.add(path)
  if output.len == 0:
    raise newException(ValueError,
      "unmonitorableActionDepfile requires an output path for the depfile " &
        "it generates")
  if declared.len == 0:
    raise newException(ValueError,
      "unmonitorableActionDepfile requires at least one input: a depfile " &
        "with no prerequisites gives the consuming edge no evidence at all, " &
        "which is the declared-only shape this route exists to avoid")
  if reason.strip().len == 0:
    raise newException(ValueError,
      "unmonitorableActionDepfile requires a reason explaining why the " &
        "consuming action cannot be monitored; it is written into the " &
        "generated depfile so the justification travels with the artefact")
  # The output path is checked alongside the inputs: it is the rule TARGET, so
  # a newline in it splits the rule and the engine reads back a depfile whose
  # target names something that was never written.
  for path in @[output] & declared:
    if '\n' in path or '\r' in path:
      raise newException(ValueError,
        "unmonitorableActionDepfile cannot express a path containing a " &
          "newline in the make-depfile grammar: " & path.escape())
  result = "# generated by unmonitorableActionDepfile — this action is not\n"
  result.add("# monitored; the paths below are its ONLY dependency evidence.\n")
  for line in reason.strip().splitLines():
    # Trailing backslashes are dropped: the make grammar splices a
    # backslash-terminated line into the next one, so a reason ending in one
    # would swallow the rule that follows.
    result.add("# reason: " & line.strip(leading = false, chars = {'\\'}) & "\n")
  result.add(escapeMakeDepfilePath(output) & ":")
  for path in declared:
    result.add(" \\\n  " & escapeMakeDepfilePath(path))
  result.add("\n")

proc unmonitorableActionDepfile*(tool: ReproFs; output: string;
                                 inputs: openArray[string];
                                 reason: string;
                                 actionId = ""; deps: openArray[string] = [];
                                 after: openArray[BuildActionDef] = []):
    BuildActionDef {.discardable, dynOrStatic.} =
  ## ESCAPE HATCH — read this whole docstring before using it.
  ##
  ## Emits a graph edge whose single output is a make-format depfile at
  ## ``output`` listing ``inputs``. Pair it with
  ## ``makeDepfilePolicy(output, suppressMonitorShimSeed = true)`` on the edge
  ## that cannot be monitored, and order that edge after this one:
  ##
  ## .. code-block:: nim
  ##   let depsEdge = fs.unmonitorableActionDepfile(
  ##     output = "build/deps/thing.d",
  ##     inputs = @["build/bin/thing", "build/lib/helper.so"],
  ##     reason = "<why this action cannot be monitored>")
  ##   thing.run(
  ##     after = @[depsEdge],
  ##     dependencyPolicy = makeDepfilePolicy(
  ##       "build/deps/thing.d", suppressMonitorShimSeed = true))
  ##
  ## WHAT IT DISABLES. ``makeDepfilePolicy`` lowers to a recognized-format
  ## dependency-gathering kind, which is outside the engine's
  ## ``MonitorPolicyKinds``: the action is not wrapped in the io-monitor and
  ## nothing observes what it really reads. ``suppressMonitorShimSeed``
  ## additionally withholds the ``REPRO_MONITOR_SHIM_LIB`` launch-time
  ## environment seed, so the action cannot hand our shim down to its own
  ## children either. The only dependency evidence the edge then has is this
  ## file.
  ##
  ## WHY AN ACTION MIGHT NOT BE MONITORABLE. The action may perform library
  ## interposition ITSELF, so the
  ## engine's interposer and the action's re-enter each other on the same libc
  ## entry points and the pair livelocks. A recorder-backed test can also
  ## require an unchanged recorded address space: injecting the monitor
  ## changes executable mappings and maps mutable shared-memory files, which
  ## the recorder must refuse. Such a test must additionally be non-cacheable,
  ## since this declaration-derived depfile cannot observe its runtime input
  ## closure (Sandbox-And-Monitoring.md, "Tests that record their own children").
  ## "Monitoring is inconvenient", "the
  ## action is slow", and "the evidence looks noisy" are NOT reasons — those
  ## keep ``automaticMonitorPolicy()``, which is the baseline and the thing
  ## that keeps the action cache sound.
  ##
  ## THE LIST IS ONLY AS GOOD AS ITS GENERATOR. Everything the engine will
  ## treat as this action's inputs is what ``inputs`` says it is. The engine
  ## does hash those paths and does re-run the edge when their content
  ## changes — that part is real evidence, not an assertion — but a path the
  ## generator never names is a dependency the build does not have. An
  ## incomplete list produces stale cache hits, silently, for as long as it
  ## stays incomplete.
  ##
  ## BE CLEAR ABOUT WHAT IS DERIVED AND WHAT IS NOT. A depfile emitted by a
  ## real tool is an OBSERVATION — the tool reports what it actually opened.
  ## This one is not. Its text is a literal built from ``inputs`` here in the
  ## recipe and carried on the generating edge's command line; nothing looked
  ## at the action to produce it. What the graph-output form buys is that the
  ## file is a build artefact rather than a side effect of evaluating the
  ## recipe: it is written on the same terms as any other output, and it is
  ## still written on a build whose graph came from cache, where an
  ## evaluation-time write would simply not happen. What it does NOT buy is a
  ## list that maintains itself.
  ##
  ## SO IT MUST BE UPDATED BY HAND WHEN THE ACTION'S INPUTS CHANGE. Whoever
  ## adds a runtime dependency to the action is responsible for adding it to
  ## ``inputs``; nothing will report the omission. The better shape — which
  ## this helper is a stopgap for — is a depfile produced by the step that
  ## actually knows the answer (a compile lifted into its own edge emits one
  ## for free, observed rather than asserted).
  ##
  ## ``reason`` is mandatory. It is written into the depfile as a comment, so
  ## the justification travels with the artefact and shows up in a diff of it
  ## rather than only in the recipe.
  let text = unmonitorableActionDepfileText(output, inputs, reason)
  let selectedActionId =
    if actionId.len > 0: actionId
    else: defaultBuiltinActionId("unmonitorableActionDepfile", output)
  tool.writeText(output = output, text = text,
    actionId = selectedActionId, deps = deps, after = after)

proc stamp*(tool: ReproFs; output, title: string;
            entries: openArray[string] = []; inputs: openArray[string] = [];
            actionId = ""; deps: openArray[string] = [];
            after: openArray[BuildActionDef] = [];
            cacheable = true; commandStatsId = "";
            actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinFsCall("stamp", [
    outputArg("output", output),
    cliArg("title", title),
    cliArgSeq("entries", @entries)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("stamp", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    extraInputs = inputs, cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

proc normalizedRelPath(path: string): string =
  path.replace('\\', '/')

type
  PreserveTreeSymlink = tuple[path: string; target: string]

proc collectPreserveTree(root: string):
    tuple[dirs: seq[string]; files: seq[string]; symlinks: seq[PreserveTreeSymlink]] =
  if not dirExists(extendedPath(root)):
    return
  var pending = @[root]
  while pending.len > 0:
    let dir = pending.pop()
    result.dirs.add(dir)
    # TODO(win-longpath): walk results escape; needs review
    for kind, child in walkDir(dir):
      case kind
      of pcDir:
        pending.add(child)
      of pcFile:
        result.files.add(child)
      of pcLinkToFile, pcLinkToDir:
        result.symlinks.add((path: child, target: readSymlinkTarget(child)))
      else:
        discard
  result.dirs.sort(system.cmp[string])
  result.files.sort(system.cmp[string])
  result.symlinks.sort(proc(a, b: PreserveTreeSymlink): int =
    system.cmp(a.path, b.path))

proc encodePreserveTreeFile(relative: string): string =
  "file\t" & relative

proc encodePreserveTreeSymlink(relative, target: string): string =
  "symlink\t" & relative & "\t" & target

proc shouldExcludePreserveTreeEntry(relative: string;
                                    excludePrefixes: openArray[string]): bool =
  let normalized = normalizedRelPath(relative)
  for prefix in excludePrefixes:
    let normalizedPrefix = normalizedRelPath(prefix).strip(chars = {'/'})
    if normalizedPrefix.len == 0:
      continue
    if normalized == normalizedPrefix or normalized.startsWith(
        normalizedPrefix & "/"):
      return true

proc normalizedDeclaredProjectPath*(projectRoot, path: string): string {.dynOrStatic.} =
  result = path.replace('\\', '/').strip()
  while result.startsWith("./"):
    result = result.substr(2)
  while result.endsWith("/") and result.len > 1:
    result.setLen(result.len - 1)
  if result.len == 0:
    return
  if projectRoot.len > 0 and path.isAbsolute:
    let normalizedRoot = normalizedPath(projectRoot).replace('\\', '/')
    let normalizedPathValue = normalizedPath(path).replace('\\', '/')
    if normalizedPathValue == normalizedRoot:
      return "."
    let prefix = normalizedRoot & "/"
    if normalizedPathValue.startsWith(prefix):
      return normalizedPathValue.substr(prefix.len)
    result = normalizedPathValue

proc refuseGeneratedPreserveTreeSource(sourceRoot, outputRoot, actionId: string;
                                       deps: openArray[string];
                                       after: openArray[BuildActionDef]) =
  ## ``fs.preserveTree`` mirrors a SOURCE tree -- Tup's ``!tup_preserve``
  ## (Typed-Tool-Definitions.md §Built-In File Operations) -- and it lists
  ## that tree HERE, when the recipe is evaluated, not when the action runs.
  ## A tree that an action of the same build generates is read before its
  ## producer runs, so the mirror is a snapshot of the PREVIOUS build's tree:
  ## on a fresh checkout it stages nothing and "succeeds", and once the
  ## producer drops a file the build fails with ``preserveTree source file
  ## disappeared before execution`` (seen staging CodeTracer's macOS dmg
  ## from the ``.app`` the same build generates). Refuse it while the
  ## producer is in hand: one of the actions the call is ordered after
  ## (``after``, or ``deps`` by id) declares an output that is the source
  ## root, lies under it, or contains it.
  ##
  ## A producer the call is NOT ordered after is not looked for: that graph
  ## is already wrong for a second reason (the mirror may run first), and
  ## the registry seen here holds only the actions registered so far.
  let projectRoot = activeProviderProjectRoot()
  let source = normalizedDeclaredProjectPath(projectRoot, sourceRoot)
  if source.len == 0:
    return
  proc overlaps(output: string): bool =
    let produced = normalizedDeclaredProjectPath(projectRoot, output)
    if produced.len == 0:
      return false
    produced == source or source == "." or produced == "." or
      produced.startsWith(source & "/") or source.startsWith(produced & "/")
  var producers: seq[BuildActionDef] = @[]
  for action in after:
    producers.add(action)
  for id in deps:
    for action in buildActionRegistry:
      if action.id == id:
        producers.add(action)
        break
  for producer in producers:
    # The registry entry is authoritative: a typed-tool wrapper appends to the
    # registered action after it returned the value the caller holds.
    var current = producer
    for action in buildActionRegistry:
      if action.id == producer.id:
        current = action
        break
    for output in current.outputs & current.optionalOutputs & current.declaredOutputs:
      if overlaps(output):
        let caller =
          if actionId.len > 0: "fs.preserveTree '" & actionId & "'"
          else: "fs.preserveTree"
        raise newException(ValueError,
          caller & " cannot mirror '" & sourceRoot & "' into '" &
            outputRoot & "': action '" & current.id &
            "', which it runs after, declares the output '" & output &
            "', so that tree is generated in this build. preserveTree " &
            "mirrors SOURCE trees and lists its source when the recipe is " &
            "evaluated, before '" & current.id & "' runs, so it would stage " &
            "the previous build's tree (or nothing). Stage a generated tree " &
            "in the action that produces it, or in a process action that " &
            "declares the staging directory as its output.")

proc preserveTree*(tool: ReproFs; sourceRoot, outputRoot: string;
                   actionId = ""; deps: openArray[string] = [];
                   after: openArray[BuildActionDef] = [];
                   excludePrefixes: openArray[string] = [];
                   commandStatsId = ""):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  refuseGeneratedPreserveTreeSource(sourceRoot, outputRoot, actionId, deps,
    after)
  providerDirectoryInput(sourceRoot)
  let tree = collectPreserveTree(sourceRoot)
  for dirPath in tree.dirs:
    providerDirectoryInput(normalizedRelPath(dirPath))
  var entries: seq[string] = @[]
  var inputs: seq[string] = @[]
  var outputs: seq[string] = @[]
  for sourcePath in tree.files:
    let relative = normalizedRelPath(relativePath(sourcePath, sourceRoot))
    if shouldExcludePreserveTreeEntry(relative, excludePrefixes):
      continue
    entries.add(encodePreserveTreeFile(relative))
    inputs.add(normalizedRelPath(sourcePath))
    outputs.add(normalizedRelPath(outputRoot / relative))
  for symlink in tree.symlinks:
    let relative = normalizedRelPath(relativePath(symlink.path, sourceRoot))
    if shouldExcludePreserveTreeEntry(relative, excludePrefixes):
      continue
    entries.add(encodePreserveTreeSymlink(relative, symlink.target))
    inputs.add(normalizedRelPath(symlink.path))
    outputs.add(normalizedRelPath(outputRoot / relative))
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("preserveTree", outputRoot)
  outputs.add(preserveTreeManifestOutput(selectedActionId))
  let call = builtinFsCall("preserveTree", [
    cliArg("sourceRoot", normalizedRelPath(sourceRoot)),
    outputArg("outputRoot", normalizedRelPath(outputRoot)),
    cliArgSeq("entries", entries)
  ])
  recordCommandAction(selectedActionId, call,
    deps = combineActionDeps(deps, after),
    extraInputs = inputs,
    extraOutputs = outputs,
    commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy())

proc declaredOutputProjectPath(projectRoot: string; action: BuildActionDef;
                               output: string): string {.dynOrStatic.} =
  ## The engine resolves a relative declared output against the action's
  ## working directory (``normalizedDeclaredActionPath`` in
  ## ``repro_build_engine``), so an edge that runs in its own directory --
  ## ``nim.c(runInSourceDir = true)`` -- spells its outputs relative to that
  ## directory. Index them by the same file here. Inputs are not re-spelled:
  ## they are materialized against the recipe root.
  let cwd =
    if action.cwdKind == acwdRecipeRoot: ""
    else: action.cwdCustomPath.replace('\\', '/')
  if cwd.len == 0 or output.len == 0 or output.isAbsolute:
    return normalizedDeclaredProjectPath(projectRoot, output)
  normalizedDeclaredProjectPath(projectRoot,
    normalizedPath(cwd / output).replace('\\', '/'))

proc inferDeclaredActionDeps*(actions: openArray[BuildActionDef];
                              projectRoot = ""): seq[BuildActionDef] {.dynOrStatic.} =
  result = @actions
  var outputProducer = initTable[string, string]()
  for action in actions:
    for output in action.outputs & action.optionalOutputs:
      let normalized = declaredOutputProjectPath(projectRoot, action, output)
      if normalized.len > 0 and not outputProducer.hasKey(normalized):
        outputProducer[normalized] = action.id
  for i in 0 ..< result.len:
    var knownDeps = result[i].deps
    for input in result[i].inputs:
      let normalized = normalizedDeclaredProjectPath(projectRoot, input)
      if normalized.len == 0:
        continue
      if outputProducer.hasKey(normalized):
        let producerId = outputProducer[normalized]
        if producerId != result[i].id and knownDeps.find(producerId) < 0:
          knownDeps.add(producerId)
    result[i].deps = knownDeps

proc writeByte(outp: var seq[byte]; value: byte) =
  outp.add(value)

proc raisePayload(message: string) {.noreturn.} =
  raise newException(BuildActionPayloadError, message)

proc readByte(bytes: openArray[byte]; pos: var int): byte =
  if pos >= bytes.len:
    raisePayload("truncated build action payload byte")
  result = bytes[pos]
  inc pos

proc writeU16Le(outp: var seq[byte]; value: uint16) =
  outp.add(byte(value and 0xff'u16))
  outp.add(byte((value shr 8) and 0xff'u16))

proc writeU32Le(outp: var seq[byte]; value: uint32) =
  for shift in [0, 8, 16, 24]:
    outp.add(byte((value shr shift) and 0xff'u32))

proc readU16Le(bytes: openArray[byte]; pos: var int): uint16 =
  if pos + 2 > bytes.len:
    raisePayload("truncated uint16 in build action payload")
  result = uint16(bytes[pos]) or (uint16(bytes[pos + 1]) shl 8)
  pos += 2

proc readU32Le(bytes: openArray[byte]; pos: var int): uint32 =
  if pos + 4 > bytes.len:
    raisePayload("truncated uint32 in build action payload")
  for i in 0 ..< 4:
    result = result or (uint32(bytes[pos + i]) shl (8 * i))
  pos += 4

proc writeU64Le(outp: var seq[byte]; value: uint64) =
  for i in 0 ..< 8:
    outp.add(byte((value shr (8 * i)) and 0xff'u64))

proc readU64Le(bytes: openArray[byte]; pos: var int): uint64 =
  if pos + 8 > bytes.len:
    raisePayload("truncated uint64 in build action payload")
  for i in 0 ..< 8:
    result = result or (uint64(bytes[pos + i]) shl (8 * i))
  pos += 8

proc writeString(outp: var seq[byte]; value: string) =
  outp.writeU32Le(uint32(value.len))
  for ch in value:
    outp.add(byte(ord(ch)))

const
  # Smallest encoding of one element of each count-prefixed list, used by
  # ``readElementCount``. Each is a LOWER bound: a field a later version
  # appends only makes the element longer, so a bound that is not raised on a
  # version bump stays safe and merely admits a larger bogus count.
  StringMinBytes = 4            # u32 length prefix of an empty string
  StringPairMinBytes = 2 * StringMinBytes
  CliArgMinBytes = 3 * StringMinBytes  # name, nimType, encodedValue (v1+)
  TypedOutputMinBytes = 3 * StringMinBytes  # fieldName, types count, path
  ToolIdentityRefKindMinBytes = 1
  RunEdgeLeaseMinBytes = 2 * StringMinBytes + 1 + 8
  TargetExportEntryMinBytes = 4 * StringMinBytes + 1 + 4  # v1 shape
  CertificateExportEntryMinBytes = 4 * StringMinBytes + 1 + 1 + 4

proc readElementCount(bytes: openArray[byte]; pos: var int;
                      minElementBytes: int; what: string): int =
  ## Read the u32 element count of a list and refuse it when the bytes left
  ## in the payload cannot hold that many elements of at least
  ## ``minElementBytes`` each.
  ##
  ## The check runs BEFORE anything is sized by the count. A corrupted count
  ## is otherwise trusted up to ``high(uint32)``: ``newSeq`` then asks for
  ## gigabytes (~68 GB for a string list) and the process dies in the
  ## allocator or the OOM killer instead of raising the payload error every
  ## other malformed shape raises. With the check, every allocation a count
  ## drives is bounded by the payload's own length.
  assert minElementBytes >= 1
  let count = readU32Le(bytes, pos)
  # uint64 arithmetic: a u32 count times a small element size cannot
  # overflow it, where ``int`` on a 32-bit target could.
  if uint64(count) * uint64(minElementBytes) > uint64(bytes.len - pos):
    raisePayload(what & " count exceeds remaining payload bytes")
  int(count)

proc readString(bytes: openArray[byte]; pos: var int): string =
  let length = readU32Le(bytes, pos)
  # Compared as uint64 against the bytes left, so a length near
  # ``high(uint32)`` can neither overflow ``pos + length`` nor turn negative
  # when converted to a 32-bit ``int``.
  if uint64(length) > uint64(bytes.len - pos):
    raisePayload("truncated string in build action payload")
  result = newString(int(length))
  for i in 0 ..< int(length):
    result[i] = char(bytes[pos + i])
  pos += int(length)

proc fromBytes(bytes: openArray[byte]): string =
  result = newString(bytes.len)
  for i, b in bytes:
    result[i] = char(b)

proc writeStringSeq(outp: var seq[byte]; values: openArray[string]) =
  outp.writeU32Le(uint32(values.len))
  for value in values:
    outp.writeString(value)

proc writeU32(outp: var seq[byte]; value: uint32) =
  outp.writeU32Le(value)

proc readStringSeq(bytes: openArray[byte]; pos: var int): seq[string] =
  let count = readElementCount(bytes, pos, StringMinBytes, "string list")
  result = newSeq[string](count)
  for i in 0 ..< count:
    result[i] = readString(bytes, pos)

proc writeCliArg(outp: var seq[byte]; arg: PublicCliArg; version: uint16) =
  # Every gate here mirrors one in ``readCliArg`` and exists for the same
  # reason: see the note on ``encodeBuildActionPayloadAtVersion``.
  outp.writeString(arg.name)
  outp.writeString(arg.nimType)
  if version >= 2'u16:
    outp.writeByte(byte(ord(arg.kind)))
    outp.writeU32Le(uint32(arg.position))
    outp.writeString(arg.alias)
  if version >= 4'u16:
    outp.writeByte(byte(ord(arg.role)))
  if version >= 5'u16:
    outp.writeByte(byte(ord(arg.format)))
    outp.writeByte(if arg.repeated: 1'u8 else: 0'u8)
  if version >= 6'u16:
    outp.writeByte(byte(ord(arg.placement)))
  outp.writeString(arg.encodedValue)

proc readCliArg(bytes: openArray[byte]; pos: var int; version: uint16):
    PublicCliArg =
  result.name = readString(bytes, pos)
  result.nimType = readString(bytes, pos)
  if version >= 2'u16:
    let kind = readByte(bytes, pos)
    if kind > byte(ord(cpkFlag)):
      raisePayload("invalid CLI argument kind in build action payload")
    result.kind = CliParamKind(kind)
    result.position = int(readU32Le(bytes, pos))
    result.alias = readString(bytes, pos)
  else:
    result.kind = cpkFlag
  if version >= 4'u16:
    let role = readByte(bytes, pos)
    if role > byte(ord(carOutput)):
      raisePayload("invalid CLI argument role in build action payload")
    result.role = CliArgRole(role)
  else:
    result.role = carOrdinary
  if version >= 5'u16:
    let format = readByte(bytes, pos)
    if format > byte(ord(cafEquals)):
      raisePayload("invalid CLI argument format in build action payload")
    result.format = CliArgFormat(format)
    result.repeated = readByte(bytes, pos) == 1'u8
  else:
    result.format = cafSeparate
    result.repeated = false
  if version >= 6'u16:
    let placement = readByte(bytes, pos)
    if placement > byte(ord(capBeforeSubcommand)):
      raisePayload("invalid CLI argument placement in build action payload")
    result.placement = CliArgPlacement(placement)
  else:
    result.placement = capAfterSubcommand
  result.encodedValue = readString(bytes, pos)

proc writeCliCall(outp: var seq[byte]; call: PublicCliCall; version: uint16) =
  outp.writeString(call.packageName)
  outp.writeString(call.executableName)
  outp.writeString(call.subcommand)
  outp.writeString(call.providerEntrypointId)
  outp.writeU32Le(uint32(call.arguments.len))
  for arg in call.arguments:
    outp.writeCliArg(arg, version)

proc readCliCall(bytes: openArray[byte]; pos: var int; version: uint16):
    PublicCliCall =
  result.packageName = readString(bytes, pos)
  result.executableName = readString(bytes, pos)
  result.subcommand = readString(bytes, pos)
  result.providerEntrypointId = readString(bytes, pos)
  let count = readElementCount(bytes, pos, CliArgMinBytes, "CLI argument")
  result.arguments = newSeq[PublicCliArg](count)
  for i in 0 ..< count:
    result.arguments[i] = readCliArg(bytes, pos, version)

proc writeDependencyPolicy(outp: var seq[byte];
                           policy: BuildActionDependencyPolicy;
                           version: uint16) =
  outp.writeByte(byte(ord(policy.kind)))
  if version >= 15'u16:
    outp.writeStringSeq(policy.depfiles)
  else:
    # MR16: v14-and-earlier carried a single ``depfile`` string here. The
    # read side lifts it back into a one-element seq.
    outp.writeString(if policy.depfiles.len > 0: policy.depfiles[0] else: "")
  if version >= 10'u16:
    outp.writeStringSeq(policy.ignoredInputPrefixes)
  if version == 24'u16:
    # v24 alone carried the removed ``bdpTrustedDeclaredInputs`` payload here
    # (an input seq then a reason string). The fields are gone from the type,
    # so a v24 image reproduces them as the empty values every surviving
    # policy kind carried. ``readDependencyPolicy`` consumes and discards
    # them, and this is the only way to produce bytes it can consume.
    outp.writeStringSeq(newSeq[string]())
    outp.writeString("")
  if version >= 25'u16:
    # v25: appended LAST within the policy record so a v24 reader, which
    # stops after ``ignoredInputPrefixes`` + the two trusted fields, is
    # unaffected. False for every edge that does not explicitly ask for the
    # seed to be withheld.
    #
    # NOTE that "last in the policy record" is NOT "last in the payload":
    # everything from the action-cache policy onward follows it. That is why
    # a legacy payload cannot be forged by trimming a current-version one
    # from the tail — see ``encodeBuildActionPayloadAtVersion``.
    outp.writeByte(if policy.suppressMonitorShimSeed: 1'u8 else: 0'u8)
  if version >= 27'u16:
    # v27: the tool package's capture-breadth declaration. Appended AFTER the
    # v25 shim-seed byte, so it is again last in the policy record and a v25 or
    # v26 reader — which stops after that byte — is unaffected.
    #
    # THIS IS THE BYTE THAT MAKES THE DECLARATION REACHABLE. Without it the
    # field is dropped on the DSL->engine hop and `monitorInterest` reads the
    # zero value for every action, so a tool package's narrowing compiles, is
    # compile-checked against `ReprobuildConsumedInterest`, round-trips through
    # the lowered-graph cache, and still never reaches io-mon.
    outp.writeByte(byte(ord(policy.captureBreadth)))

proc readDependencyPolicy(bytes: openArray[byte]; pos: var int; version: uint16):
    BuildActionDependencyPolicy =
  let kind = readByte(bytes, pos)
  # ``bdpIomonReport`` is the highest valid ordinal now that the removed
  # ``bdpDeclaredOnly`` and ``bdpTrustedDeclaredInputs`` cases are gone
  # (Reprobuild-Development M17). Both removals only dropped the LAST enum
  # case at the time, so no surviving ordinal shifts and the on-wire encoding
  # of the surviving kinds is unchanged. A v24 record that carried a
  # ``bdpTrustedDeclaredInputs`` (ordinal 4) edge is now refused here rather
  # than silently re-decoded as something else.
  if kind > byte(ord(bdpIomonReport)):
    raisePayload("invalid dependency policy kind in build action payload")
  result.kind = BuildActionDependencyPolicyKind(kind)
  if version >= 15'u16:
    result.depfiles = readStringSeq(bytes, pos)
  else:
    # MR16: v14 and earlier payloads carried a single ``depfile``
    # string; lift it into a one-element ``depfiles`` seq (empty
    # string -> empty seq) so older artifacts decode without a
    # source-level fallback elsewhere.
    let legacy = readString(bytes, pos)
    if legacy.len > 0:
      result.depfiles = @[legacy]
  if version >= 10'u16:
    result.ignoredInputPrefixes = readStringSeq(bytes, pos)
  if version == 24'u16:
    # v24 alone carried the removed ``bdpTrustedDeclaredInputs`` payload here
    # (an input seq then a reason string). The fields are gone, but the BYTES
    # are still on disk in v24 records and must be consumed or every later
    # field in the payload misparses.
    discard readStringSeq(bytes, pos)
    discard readString(bytes, pos)
  if version >= 25'u16:
    result.suppressMonitorShimSeed = readByte(bytes, pos) == 1'u8
  if version >= 27'u16:
    # v27's capture-breadth byte. An out-of-range ordinal is REFUSED rather
    # than clamped, matching the dependency-policy KIND check above and the
    # lowered-graph cache's reader: bytes that do not decode as this vocabulary
    # were written by something whose vocabulary this build does not know, and a
    # build that reinterprets them silently has stopped being able to say what
    # an edge asked for.
    #
    # A v26-or-earlier payload leaves the field at its zero value,
    # `mcbFullCapture` — see the note on `BuildActionPayloadVersion`.
    let breadth = readByte(bytes, pos)
    if breadth > byte(ord(mcbOmitAmbientReads)):
      raisePayload("invalid monitor capture breadth in build action payload")
    result.captureBreadth = MonitorCaptureBreadth(breadth)

proc writeActionCachePolicy(outp: var seq[byte];
                            policy: ActionCacheFingerprintPolicy;
                            version: uint16) =
  if version >= 34'u16:
    outp.writeByte(byte(ord(policy)))
  else:
    # A legacy image (v9..v33) has no unstated value: it carried the
    # resolved default, timestamp.
    let legacy =
      case policy
      of acfpUnstated, acfpTimestamp: 0'u8
      of acfpChecksum: 1'u8
      of acfpHybrid: 2'u8
    outp.writeByte(legacy)

proc readActionCachePolicy(bytes: openArray[byte]; pos: var int;
                           version: uint16): ActionCacheFingerprintPolicy =
  let policy = readByte(bytes, pos)
  if version >= 34'u16:
    if policy > byte(ord(high(ActionCacheFingerprintPolicy))):
      raisePayload("invalid action cache policy in build action payload")
    return ActionCacheFingerprintPolicy(policy)
  case policy
  of 0'u8: acfpTimestamp
  of 1'u8: acfpChecksum
  of 2'u8: acfpHybrid
  else:
    raisePayload("invalid action cache policy in build action payload")

proc writeCacheEntryIdentity(outp: var seq[byte]; idy: CacheEntryIdentity) =
  ## M9.L.4-refactor Step B v16 codec — encode the
  ## ``CacheEntryIdentity`` tuple field-by-field. The shape mirrors
  ## ``deriveCacheEntryKey`` so the lowering side can reconstruct the
  ## same identity without re-running the BLAKE3 fold over deps.
  ## ``selectedOptions`` may be nil (newly-constructed value) — encode
  ## the empty-table case as a zero count.
  outp.writeString(idy.packageName)
  outp.writeString(idy.packageVersion)
  if idy.selectedOptions.isNil:
    outp.writeU32Le(0'u32)
  else:
    outp.writeU32Le(uint32(idy.selectedOptions.len))
    # Sort by key so the canonical bytes are stable across hosts whose
    # ``Table`` insertion-order randomisation differs.
    var keys: seq[string] = @[]
    for name in idy.selectedOptions.keys:
      keys.add(name)
    keys.sort(cmp)
    for name in keys:
      outp.writeString(name)
      outp.writeString(idy.selectedOptions[name])
  outp.writeString(idy.platform.cpu)
  outp.writeString(idy.platform.os)
  outp.writeString(idy.platform.abi)
  outp.writeString(idy.platform.libcVariant)
  outp.writeString(idy.toolchain.name)
  outp.writeString(idy.toolchain.version)
  outp.writeString(idy.toolchain.hostLdSoAbi)
  outp.writeString(idy.toolchain.extraFingerprint)
  outp.writeStringSeq(idy.depClosure)
  outp.writeString(idy.providerRevision)

proc readCacheEntryIdentity(bytes: openArray[byte]; pos: var int):
    CacheEntryIdentity =
  ## v16 codec counterpart of ``writeCacheEntryIdentity``.
  result.packageName = readString(bytes, pos)
  result.packageVersion = readString(bytes, pos)
  # Nothing is pre-sized here, but a bogus count would still spin the loop
  # below until a string read runs off the end; refuse it up front instead.
  let optionCount = readElementCount(bytes, pos, StringPairMinBytes,
    "selected option")
  result.selectedOptions = newTable[string, string]()
  for _ in 0 ..< optionCount:
    let name = readString(bytes, pos)
    let value = readString(bytes, pos)
    result.selectedOptions[name] = value
  result.platform.cpu = readString(bytes, pos)
  result.platform.os = readString(bytes, pos)
  result.platform.abi = readString(bytes, pos)
  result.platform.libcVariant = readString(bytes, pos)
  result.toolchain.name = readString(bytes, pos)
  result.toolchain.version = readString(bytes, pos)
  result.toolchain.hostLdSoAbi = readString(bytes, pos)
  result.toolchain.extraFingerprint = readString(bytes, pos)
  result.depClosure = readStringSeq(bytes, pos)
  result.providerRevision = readString(bytes, pos)

proc encodeBuildActionPayloadAtVersion*(action: BuildActionDef;
                                        version: uint16): seq[byte]
                                       {.dynOrStatic.} =
  ## Encode ``action`` in the wire shape of payload version ``version``.
  ##
  ## Production callers want ``encodeBuildActionPayload``, which is this proc
  ## at ``BuildActionPayloadVersion``. The parameter exists so the
  ## backward-compatibility tests can produce a GENUINE image of an older
  ## version instead of fabricating one, and every ``if version >=`` below is
  ## the exact mirror of a gate in ``decodeBuildActionPayload`` /
  ## ``readCliArg`` / ``readDependencyPolicy``. Keeping the two sides in one
  ## file, gate for gate, is the point: a new field that is added to the
  ## reader and not to the writer breaks the round-trip at its own version,
  ## which is a red test rather than a silent format fork.
  ##
  ## WHY FABRICATION DOES NOT WORK. The obvious alternative — encode at the
  ## current version, patch the version word down, and trim the trailing
  ## bytes the newer versions appended — assumes every bump APPENDS at the
  ## END OF THE PAYLOAD. Not every one does. v25 appended
  ## ``suppressMonitorShimSeed`` at the end of the DEPENDENCY POLICY record,
  ## which sits a dozen fields from the tail, and v24 carried two fields there
  ## that v25 removed. A trimmed image therefore keeps a byte no v11 / v16 /
  ## v23 reader consumes, every field after the policy is read one byte off,
  ## and the decode dies on a garbage string length or on trailing bytes. That
  ## is a defect in the forgery, not in the decoder, but it reads exactly like
  ## a back-compat regression — which is how it was reported.
  ##
  ## Encoding at an older version DROPS the fields that version predates
  ## (a v11 image carries no ``typedOutputs``, and so on). That is what makes
  ## it a legacy image; it is not a lossless round-trip and must not be used
  ## to persist an action.
  if version < 1'u16 or version > BuildActionPayloadVersion:
    raisePayload("unsupported build action payload version")
  var payload: seq[byte] = @[]
  payload.writeString(action.id)
  payload.writeCliCall(action.call, version)
  payload.writeStringSeq(action.deps)
  payload.writeStringSeq(action.inputs)
  payload.writeStringSeq(action.outputs)
  # v7: pool + poolUnits.
  if version >= 7'u16:
    payload.writeString(action.pool)
    payload.writeU32(action.poolUnits)
  payload.writeString(action.depfile)
  # v8: dynamicDepsFile.
  if version >= 8'u16:
    payload.writeString(action.dynamicDepsFile)
  payload.writeByte(if action.cacheable: 1'u8 else: 0'u8)
  payload.writeString(action.commandStatsId)
  # v3: the dependency-policy record. Its own internal gates live in
  # ``writeDependencyPolicy``.
  if version >= 3'u16:
    payload.writeDependencyPolicy(action.dependencyPolicy, version)
  # v9: action cache policy.
  if version >= 9'u16:
    payload.writeActionCachePolicy(action.actionCachePolicy, version)
  # v11: Named-Targets M1 implicit target names.
  if version >= 11'u16:
    payload.writeStringSeq(action.targetNames)
  # v12: Typed-Outputs M1 per-output typed entries.
  if version >= 12'u16:
    payload.writeU32Le(uint32(action.typedOutputs.len))
    for typedOutput in action.typedOutputs:
      payload.writeString(typedOutput.fieldName)
      payload.writeStringSeq(typedOutput.types)
      payload.writeString(typedOutput.path)
  # v13: Recipe-Val M8 — Nix-style package-output discriminator.
  if version >= 13'u16:
    payload.writeString(action.outputTag)
  # v14: MR10 — per-edge env-var injections.
  if version >= 14'u16:
    payload.writeU32Le(uint32(action.env.len))
    for entry in action.env:
      payload.writeString(entry[0])
      payload.writeString(entry[1])
  # v16: M9.L.4-refactor Step B — passive binary-cache publish wiring.
  if version >= 16'u16:
    payload.writeByte(if action.publishToBinaryCache: 1'u8 else: 0'u8)
    if action.cacheEntryIdentity.isSome:
      payload.writeByte(1'u8)
      payload.writeCacheEntryIdentity(action.cacheEntryIdentity.get())
    else:
      payload.writeByte(0'u8)
  # v17: M9.N Batch B — tool-identity refs the engine resolves at fork
  # time. Each ref names a ``uses:`` tool whose ``ToolActionIdentity``
  # contributes its binary directory to the action's ``PATH``. Encoded
  # as a length-prefixed string seq so empty lists round-trip with no
  # behaviour change on hosts that supply no resolver.
  if version >= 17'u16:
    payload.writeU32Le(uint32(action.toolIdentityRefs.len))
    for refName in action.toolIdentityRefs:
      payload.writeString(refName)
  # v19: Windows-System-Resources Phase E — a single sentinel byte
  # carrying the ``requiresElevation`` edge attribute. v18-and-earlier
  # payloads decode with ``false`` so the engine's exec lowering
  # continues to fork every legacy edge directly.
  if version >= 19'u16:
    payload.writeByte(if action.requiresElevation: 1'u8 else: 0'u8)
  # v20: M9.R.34 — length-prefixed recipe-file digest. Empty for
  # actions registered outside provider mode (unit tests, hand-rolled
  # ``buildAction`` callers, recipes whose file can't be read); the
  # engine's lowering treats an empty payload as "no per-recipe
  # invalidation" so legacy artefacts still fingerprint the same way
  # they did under v19.
  if version >= 20'u16:
    payload.writeString(action.recipeRevisionFingerprint)
  # v21: M9.R.74 — canonical execution root (R2) declaration. One byte
  # for the ``ActionCwdKind`` ordinal followed by a length-prefixed
  # ``cwdCustomPath`` string. The kind byte is strict 0..ord(high) so
  # a mutated payload fails closed on decode instead of silently
  # picking a default kind. Empty ``cwdCustomPath`` is legal for every
  # kind; the resolver treats it as "fall back to the recipe root."
  if version >= 21'u16:
    payload.writeByte(byte(ord(action.cwdKind)))
    payload.writeString(action.cwdCustomPath)
  # v22: M9.R.75 — R6 + R7 per-action write-scope declaration. Two
  # length-prefixed string seqs. Empty seqs (the default for legacy
  # actions that don't opt in) reduce to no-op enforcement in the
  # engine's validateGraph pass + spawn wrapper, preserving pre-M9.R.75
  # behaviour byte-for-byte.
  if version >= 22'u16:
    payload.writeStringSeq(action.declaredOutputs)
    payload.writeStringSeq(action.readOnlyRoots)
  # v23: one strict enum byte per tool-identity ref. The decoder accepts
  # an empty list for legacy/manual actions and the engine applies its
  # historical build-dependency default in that case.
  if version >= 23'u16:
    payload.writeU32Le(uint32(action.toolIdentityRefKinds.len))
    for kind in action.toolIdentityRefKinds:
      payload.writeByte(byte(ord(kind)))
  # v26: Windows-Build-Correctness M6 — the tool's entropy blessing. One
  # strict enum byte plus the justification the DSL required before it
  # would accept the blessing, so the engine's diagnostic can quote the
  # reason rather than merely asserting that one exists.
  if version >= 26'u16:
    payload.writeByte(byte(ord(action.nonDeterminism)))
    payload.writeString(action.nonDeterminismJustification)
  # v28: Cache-Scope P3.4 — a fixed-output (declared-and-verified content)
  # action. One strict sentinel byte.
  if version >= 28'u16:
    payload.writeByte(if action.fixedOutput: 1'u8 else: 0'u8)
  # v29: the typed tool's own sub-tools (``cli: subTools``).
  if version >= 29'u16:
    payload.writeStringSeq(action.subToolRefs)
  # v30: the action's scratch directories.
  if version >= 30'u16:
    payload.writeStringSeq(action.scratchDirs)
  # v31: declared outputs the engine removes before the action runs.
  if version >= 31'u16:
    payload.writeStringSeq(action.removeBeforeRun)
  if version >= 32'u16:
    payload.writeStringSeq(action.optionalOutputs)
  if version >= 33'u16:
    payload.writeU32Le(action.cpuMinMilli)
    payload.writeU32Le(action.cpuPreferredMilli)
    payload.writeString(action.widthFlag)
  # v35: the content-keyed tool-owned caches the action reads.
  if version >= 35'u16:
    payload.writeStringSeq(action.contentKeyedToolCaches)
  # v36: the environment variables passed through by name.
  if version >= 36'u16:
    payload.writeStringSeq(action.envPassthrough)
  # v37: the key of the action's canonical work tree.
  if version >= 37'u16:
    payload.writeString(action.canonicalWorkKey)
  # v38: the action is relocatable.
  if version >= 38'u16:
    payload.writeByte(if action.relocatable: 1'u8 else: 0'u8)
  # v39: the tool references the edge takes from its package's declaration.
  if version >= 39'u16:
    payload.writeStringSeq(action.packageToolIdentityRefs)
    payload.writeU32Le(uint32(action.packageToolIdentityRefKinds.len))
    for kind in action.packageToolIdentityRefKinds:
      payload.writeByte(byte(ord(kind)))
  # v40: the action is launched from its declared environment alone.
  if version >= 40'u16:
    payload.writeByte(if action.isolateHostEnvironment: 1'u8 else: 0'u8)
  # v41: the scratch-directory environment variables.
  if version >= 41'u16:
    payload.writeStringSeq(action.scratchEnv)
  # v42: the action's peak depends on state outside the command.
  if version >= 42'u16:
    payload.writeByte(if action.stateDependentPeak: 1'u8 else: 0'u8)
  # v43: the declared network escape hatch.
  if version >= 43'u16:
    payload.writeString(action.networkEscapeHatch)

  result.add(BuildActionPayloadMagic)
  result.writeU16Le(version)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc encodeBuildActionPayload*(action: BuildActionDef): seq[byte] {.dynOrStatic.} =
  encodeBuildActionPayloadAtVersion(action, BuildActionPayloadVersion)

proc readBuildActionPayloadHeader(bytes: openArray[byte]; pos: var int):
    uint16 =
  ## Validate the envelope's magic and return its version word, leaving
  ## ``pos`` on the payload-length field. The one reader of the header, so
  ## the decoder and ``buildActionPayloadVersion`` cannot disagree on it.
  if bytes.len < 10:
    raisePayload("truncated build action payload envelope")
  for i in 0 ..< BuildActionPayloadMagic.len:
    if bytes[i] != BuildActionPayloadMagic[i]:
      raisePayload("unknown build action payload magic")
  pos = BuildActionPayloadMagic.len
  readU16Le(bytes, pos)

proc buildActionPayloadVersion*(bytes: openArray[byte]): uint16 {.dynOrStatic.} =
  ## The envelope version of an encoded action payload, read from its
  ## header alone. Raises ``BuildActionPayloadError`` when ``bytes`` does not
  ## start with a payload envelope.
  ##
  ## For a cache reader that must decide whether an entry was written by a
  ## NEWER build before it serves it: checking the version of every action in
  ## a cached graph costs a header read each, where a full decode would cost
  ## the decode twice over (once here and once when the graph is lowered).
  var pos = 0
  readBuildActionPayloadHeader(bytes, pos)

proc decodeBuildActionPayload*(bytes: openArray[byte]): BuildActionDef {.dynOrStatic.} =
  var pos = 0
  let version = readBuildActionPayloadHeader(bytes, pos)
  # Every version from 1 up to the current one is readable: each bump either
  # APPENDS a field gated on its own ``version >=`` check below, or — as at
  # v25, which dropped two fields a removed policy kind had carried — REPLACES
  # one, in which case the superseded bytes get an exact-``version ==`` arm
  # that consumes and discards them. Either way the cursor stays in step for
  # every version, which is the property this range depends on: a field that
  # was written but is not consumed leaves ``pos`` short and misparses
  # everything after it rather than failing. Written as a RANGE rather than a
  # hand-listed
  # set because the set form silently dropped the previous version each time
  # the constant was bumped — a v24 binary then rejected every graph a v23
  # binary had cached, with "unsupported build action payload version", and
  # the only way back was deleting the cache.
  #
  # The top of the range is closed, and has to be: a newer version may
  # REPLACE a field, so no prefix of its bytes is safe to read. That refusal
  # is a different fact from corruption, though -- the bytes are a valid
  # payload of another reprobuild -- so it raises its own subtype carrying
  # both versions. A cache reader maps exactly that to a miss
  # (``BuildActionPayloadTooNewError``); everything else stays an error.
  if version > BuildActionPayloadVersion:
    var err = newException(BuildActionPayloadTooNewError,
      "unsupported build action payload version " & $version &
        " (newer than version " & $BuildActionPayloadVersion &
        ", the newest this build reads)")
    err.foundVersion = version
    err.supportedVersion = BuildActionPayloadVersion
    raise err
  if version < 1'u16:
    raisePayload("unsupported build action payload version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raisePayload("build action payload length mismatch")

  result.id = readString(bytes, pos)
  result.call = readCliCall(bytes, pos, version)
  result.deps = readStringSeq(bytes, pos)
  result.inputs = readStringSeq(bytes, pos)
  result.outputs = readStringSeq(bytes, pos)
  if version >= 7'u16:
    result.pool = readString(bytes, pos)
    result.poolUnits = readU32Le(bytes, pos)
  else:
    result.poolUnits = 1'u32
  result.depfile = readString(bytes, pos)
  if version >= 8'u16:
    result.dynamicDepsFile = readString(bytes, pos)
  result.cacheable = readByte(bytes, pos) == 1'u8
  result.commandStatsId = readString(bytes, pos)
  if version >= 3'u16:
    result.dependencyPolicy = readDependencyPolicy(bytes, pos, version)
  else:
    result.dependencyPolicy = defaultDependencyPolicy()
  if version >= 9'u16:
    result.actionCachePolicy = readActionCachePolicy(bytes, pos, version)
  else:
    # A v1..v8 payload carries no policy: it was written when every edge was
    # `timestamp` (the policy it named, as for v9..v33), not "unstated".
    result.actionCachePolicy = acfpTimestamp
  if version >= 11'u16:
    result.targetNames = readStringSeq(bytes, pos)
  if version >= 12'u16:
    let typedOutputCount = readElementCount(bytes, pos, TypedOutputMinBytes,
      "typed output")
    result.typedOutputs = newSeq[BuildActionTypedOutput](typedOutputCount)
    for i in 0 ..< typedOutputCount:
      result.typedOutputs[i].fieldName = readString(bytes, pos)
      result.typedOutputs[i].types = readStringSeq(bytes, pos)
      result.typedOutputs[i].path = readString(bytes, pos)
  if version >= 13'u16:
    result.outputTag = readString(bytes, pos)
  # Older payloads (v1..v12) decode with an empty ``outputTag``, which
  # the closure walker normalises to the default ``"out"`` output —
  # preserving legacy single-output behavior byte-for-byte.
  if version >= 14'u16:
    let envCount = readElementCount(bytes, pos, StringPairMinBytes, "env")
    result.env = newSeq[(string, string)](envCount)
    for i in 0 ..< envCount:
      let name = readString(bytes, pos)
      let value = readString(bytes, pos)
      result.env[i] = (name, value)
  # v1..v13 payloads decode with an empty ``env`` list; the CLI's
  # action-realisation path treats an empty list as "no per-edge env
  # injections," preserving pre-MR10 behavior for older artifacts.
  if version >= 16'u16:
    # M9.L.4-refactor Step B v16: passive binary-cache publish wiring.
    # Both sentinel bytes are strict 0-or-1; anything else fails closed
    # so a mutation / encoding-drift surfaces as a structured payload
    # error instead of silently picking a default.
    let publishByte = readByte(bytes, pos)
    if publishByte > 1'u8:
      raisePayload("invalid publishToBinaryCache sentinel in build " &
        "action payload")
    result.publishToBinaryCache = publishByte == 1'u8
    let hasIdentityByte = readByte(bytes, pos)
    if hasIdentityByte > 1'u8:
      raisePayload("invalid cacheEntryIdentity sentinel in build " &
        "action payload")
    if hasIdentityByte == 1'u8:
      result.cacheEntryIdentity = some(readCacheEntryIdentity(bytes, pos))
    else:
      result.cacheEntryIdentity = none(CacheEntryIdentity)
  else:
    # v15-and-earlier payloads: keep both fields at the inert defaults
    # so the engine's binary-cache publisher hook stays a no-op.
    result.publishToBinaryCache = false
    result.cacheEntryIdentity = none(CacheEntryIdentity)
  if version >= 17'u16:
    # M9.N Batch B v17: length-prefixed string array of
    # ``toolIdentityRefs``. v16-and-earlier payloads decode with an
    # empty seq — the engine's resolver block is a no-op when the
    # action carries no refs.
    let refCount = readElementCount(bytes, pos, StringMinBytes,
      "tool identity ref")
    result.toolIdentityRefs = newSeq[string](refCount)
    for i in 0 ..< refCount:
      result.toolIdentityRefs[i] = readString(bytes, pos)
  else:
    result.toolIdentityRefs = @[]
  if version >= 19'u16:
    # Windows-System-Resources Phase E v19: ``requiresElevation``
    # sentinel byte. Strict 0-or-1; anything else fails closed so a
    # mutation / encoding-drift surfaces as a structured payload error
    # instead of silently picking a default — matches the strictness
    # the v16 publish + identity sentinel bytes use.
    let elevByte = readByte(bytes, pos)
    if elevByte > 1'u8:
      raisePayload("invalid requiresElevation sentinel in build " &
        "action payload")
    result.requiresElevation = elevByte == 1'u8
  else:
    # v18-and-earlier payloads predate the Phase E edge attribute;
    # legacy artefacts decode with ``requiresElevation = false`` so
    # the engine's exec lowering keeps every legacy edge on the
    # direct-fork path.
    result.requiresElevation = false
  if version >= 20'u16:
    # M9.R.34 v20: recipe-file content digest the engine mixes into
    # the action's local cache fingerprint via ``node.payload``.
    # Empty when the action was emitted outside provider mode or
    # when no recipe file resolved under the active project root —
    # in either case the engine's fingerprintText behaviour is
    # equivalent to the pre-M9.R.34 state for that action.
    result.recipeRevisionFingerprint = readString(bytes, pos)
  else:
    # v19-and-earlier payloads predate per-recipe invalidation;
    # legacy artefacts decode with the field empty so the engine's
    # fingerprint reverts to the pre-M9.R.34 composition for them.
    result.recipeRevisionFingerprint = ""
  if version >= 21'u16:
    # M9.R.74 v21: canonical execution root (R2) declaration. Strict
    # 0..ord(high(ActionCwdKind)) sentinel; anything else fails closed
    # (same strictness as v16's publish + identity sentinels + v19's
    # requiresElevation sentinel) so a mutated payload surfaces as a
    # structured error instead of silently picking a default kind.
    let cwdKindByte = readByte(bytes, pos)
    if cwdKindByte > byte(ord(high(ActionCwdKind))):
      raisePayload("invalid cwdKind ordinal in build action payload")
    result.cwdKind = ActionCwdKind(cwdKindByte)
    result.cwdCustomPath = readString(bytes, pos)
  else:
    # v20-and-earlier payloads predate the R2 declaration; legacy
    # artefacts decode with ``cwdKind = acwdRecipeRoot`` (the enum's
    # zero value) and ``cwdCustomPath = ""`` so the engine's
    # spawn-time CWD is byte-identical to the pre-M9.R.74 hardcoded
    # ``cwd = projectRoot`` on every non-``inlineExecCall`` path.
    result.cwdKind = acwdRecipeRoot
    result.cwdCustomPath = ""
  if version >= 22'u16:
    # M9.R.75 v22: R6 + R7 per-action write-scope declaration. Two
    # length-prefixed string seqs — ``declaredOutputs`` (write roots
    # the engine's validateGraph pairwise-intersection pass grades
    # against R7) followed by ``readOnlyRoots`` (nominally-read-only
    # roots the engine's R6 enforcement layer grades writes against).
    result.declaredOutputs = readStringSeq(bytes, pos)
    result.readOnlyRoots = readStringSeq(bytes, pos)
  else:
    # v21-and-earlier payloads predate the R6/R7 declaration; legacy
    # artefacts decode with both seqs empty so the engine's
    # validateGraph pairwise-intersection pass + R6 enforcement layer
    # no-op for them.
    result.declaredOutputs = @[]
    result.readOnlyRoots = @[]
  if version >= 23'u16:
    let refKindCount = readElementCount(bytes, pos,
      ToolIdentityRefKindMinBytes, "tool identity ref kind")
    result.toolIdentityRefKinds =
      newSeq[ToolIdentityRefKind](refKindCount)
    for i in 0 ..< refKindCount:
      let rawKind = readByte(bytes, pos)
      if rawKind > byte(ord(high(ToolIdentityRefKind))):
        raisePayload(
          "invalid toolIdentityRefKind ordinal in build action payload")
      result.toolIdentityRefKinds[i] = ToolIdentityRefKind(rawKind)
  else:
    result.toolIdentityRefKinds = @[]
  if version >= 26'u16:
    # M6 v26: the tool's entropy blessing. Strict 0..ord(high) sentinel —
    # same strictness as v19's requiresElevation and v21's cwdKind — so a
    # mutated payload fails closed with a structured error instead of
    # decoding to whichever ordinal the corrupted byte happens to name.
    # That matters more here than for the other sentinels: one of the two
    # ordinals SUPPRESSES a cache-publication guard.
    let blessingByte = readByte(bytes, pos)
    if blessingByte > byte(ord(high(NonDeterminismPolicy))):
      raisePayload("invalid nonDeterminism ordinal in build action payload")
    result.nonDeterminism = NonDeterminismPolicy(blessingByte)
    result.nonDeterminismJustification = readString(bytes, pos)
  else:
    # v25-and-earlier payloads predate the blessing. Decode as UNBLESSED:
    # absence of the field is absence of a blessing, never the reverse.
    result.nonDeterminism = ndpUnblessed
    result.nonDeterminismJustification = ""
  if version >= 28'u16:
    # P3.4 v28: strict 0-or-1, like every other sentinel here. A corrupt
    # byte must not decode to "fixed output": that would let the portable
    # lookup resolve a network action by its description alone.
    let fixedByte = readByte(bytes, pos)
    if fixedByte > 1'u8:
      raisePayload("invalid fixedOutput sentinel in build action payload")
    result.fixedOutput = fixedByte == 1'u8
  else:
    result.fixedOutput = false
  if version >= 29'u16:
    result.subToolRefs = readStringSeq(bytes, pos)
  else:
    result.subToolRefs = @[]
  if version >= 30'u16:
    result.scratchDirs = readStringSeq(bytes, pos)
  else:
    result.scratchDirs = @[]
  if version >= 31'u16:
    result.removeBeforeRun = readStringSeq(bytes, pos)
  else:
    # Absence of the list is absence of the request: the engine then removes
    # nothing, which is what every action did before the field existed.
    result.removeBeforeRun = @[]
  if version >= 32'u16:
    result.optionalOutputs = readStringSeq(bytes, pos)
  if version >= 33'u16:
    result.cpuMinMilli = readU32Le(bytes, pos)
    result.cpuPreferredMilli = readU32Le(bytes, pos)
    result.widthFlag = readString(bytes, pos)
  else:
    # An older payload carries no width: the action is the one-slot default
    # it always was.
    result.cpuMinMilli = 0'u32
    result.cpuPreferredMilli = 0'u32
    result.widthFlag = ""
  if version >= 35'u16:
    result.contentKeyedToolCaches = readStringSeq(bytes, pos)
  else:
    # An older payload names no cache: absence of the list is absence of the
    # declaration, which is what every action said before the field existed.
    result.contentKeyedToolCaches = @[]
  if version >= 36'u16:
    result.envPassthrough = readStringSeq(bytes, pos)
  else:
    # An older payload passes nothing through by name: every variable the
    # action is observed to read stays keyed by value, as it always was.
    result.envPassthrough = @[]
  if version >= 37'u16:
    result.canonicalWorkKey = readString(bytes, pos)
  else:
    # An older payload declares no canonical work tree: the action runs
    # where it always did.
    result.canonicalWorkKey = ""
  if version >= 38'u16:
    let relocatableByte = readByte(bytes, pos)
    if relocatableByte > 1'u8:
      raisePayload("invalid build action relocatable sentinel")
    result.relocatable = relocatableByte == 1'u8
  else:
    result.relocatable = false
  if version >= 39'u16:
    result.packageToolIdentityRefs = readStringSeq(bytes, pos)
    let packageRefKindCount = readElementCount(bytes, pos,
      ToolIdentityRefKindMinBytes, "package tool identity ref kind")
    result.packageToolIdentityRefKinds =
      newSeq[ToolIdentityRefKind](packageRefKindCount)
    for i in 0 ..< packageRefKindCount:
      let rawKind = readByte(bytes, pos)
      if rawKind > byte(ord(high(ToolIdentityRefKind))):
        raisePayload("invalid packageToolIdentityRefKind ordinal in " &
          "build action payload")
      result.packageToolIdentityRefKinds[i] = ToolIdentityRefKind(rawKind)
  else:
    # An older payload carries no package-derived refs: the edge named
    # everything it declared itself.
    result.packageToolIdentityRefs = @[]
    result.packageToolIdentityRefKinds = @[]
  if version >= 40'u16:
    let isolateByte = readByte(bytes, pos)
    if isolateByte > 1'u8:
      raisePayload("invalid build action isolate-host-environment sentinel")
    result.isolateHostEnvironment = isolateByte == 1'u8
  else:
    result.isolateHostEnvironment = false
  if version >= 41'u16:
    result.scratchEnv = readStringSeq(bytes, pos)
  else:
    # An older payload declares no scratch-directory variable: every
    # variable reaches the action as it always did.
    result.scratchEnv = @[]
  if version >= 42'u16:
    let stateByte = readByte(bytes, pos)
    if stateByte > 1'u8:
      raisePayload("invalid build action state-dependent-peak sentinel")
    result.stateDependentPeak = stateByte == 1'u8
  else:
    # An older payload asks nothing of the memory cap: the action is capped
    # as every action was before the field.
    result.stateDependentPeak = false
  if version >= 43'u16:
    result.networkEscapeHatch = readString(bytes, pos)
  else:
    # An older payload declares no network escape hatch.
    result.networkEscapeHatch = ""
  if pos != bytes.len:
    raisePayload("trailing build action payload bytes")

proc actionPayload*(action: BuildActionDef): string {.dynOrStatic.} =
  fromBytes(encodeBuildActionPayload(action))

proc encodeBuildTargetPayload*(target: BuildTargetDef): seq[byte] {.dynOrStatic.} =
  var payload: seq[byte] = @[]
  payload.writeString(target.name)
  payload.writeStringSeq(target.actions)
  payload.writeStringSeq(target.targets)
  payload.writeString(target.sourceFile)
  payload.writeU32Le(uint32(max(target.sourceLine, 0)))
  # Spec-Implementation M5: v3 ``kind`` discriminator.
  payload.writeByte(byte(ord(target.kind)))

  # Version 4: extensions serialization
  payload.writeU32Le(uint32(target.extensions.len))
  for box in target.extensions:
    payload.writeString(box.typeId)
    let jsonStr = extensionRegistry[box.typeId].marshal(box)
    payload.writeString(jsonStr)

  result.add(BuildTargetPayloadMagic)
  result.writeU16Le(BuildTargetPayloadVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodeBuildTargetPayload*(bytes: openArray[byte]): BuildTargetDef {.dynOrStatic.} =
  if bytes.len < 10:
    raisePayload("truncated build target payload envelope")
  for i in 0 ..< BuildTargetPayloadMagic.len:
    if bytes[i] != BuildTargetPayloadMagic[i]:
      raisePayload("unknown build target payload magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version notin {1'u16, 2'u16, 3'u16, 4'u16, BuildTargetPayloadVersion}:
    raisePayload("unsupported build target payload version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raisePayload("build target payload length mismatch")
  result.name = readString(bytes, pos)
  result.actions = readStringSeq(bytes, pos)
  result.targets = readStringSeq(bytes, pos)
  if version >= 2'u16:
    result.sourceFile = readString(bytes, pos)
    result.sourceLine = int(readU32Le(bytes, pos))
  if version >= 3'u16:
    # Spec-Implementation M5: v3 discriminator. v1 / v2 payloads decode
    # with ``btkAggregate`` (the zero value of ``BuildTargetKind``) per
    # the backward-compat rule in Build-Graph-Collections.md
    # §"Persistence and the Target-Export Table".
    let kindByte = readByte(bytes, pos)
    if kindByte > byte(ord(btkTarget)):
      raisePayload("invalid build target kind in build target payload")
    result.kind = BuildTargetKind(kindByte)
  if version >= 4'u16:
    let extLen = readElementCount(bytes, pos, StringPairMinBytes,
      "build target extension")
    for _ in 0 ..< extLen:
      let typeId = readString(bytes, pos)
      let jsonStr = readString(bytes, pos)
      if extensionRegistry.contains(typeId):
        let box = extensionRegistry[typeId].unmarshal(jsonStr)
        result.extensions.add(box)
      else:
        discard
  if pos != bytes.len:
    raisePayload("trailing build target payload bytes")

proc targetPayload*(target: BuildTargetDef): string {.dynOrStatic.} =
  fromBytes(encodeBuildTargetPayload(target))

proc encodeBuildPoolPayload*(pool: BuildPoolDef): seq[byte] {.dynOrStatic.} =
  var payload: seq[byte] = @[]
  payload.writeString(pool.name)
  payload.writeU32Le(pool.capacity)

  result.add(BuildPoolPayloadMagic)
  result.writeU16Le(BuildPoolPayloadVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodeBuildPoolPayload*(bytes: openArray[byte]): BuildPoolDef {.dynOrStatic.} =
  if bytes.len < 10:
    raisePayload("truncated build pool payload envelope")
  for i in 0 ..< BuildPoolPayloadMagic.len:
    if bytes[i] != BuildPoolPayloadMagic[i]:
      raisePayload("unknown build pool payload magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version != BuildPoolPayloadVersion:
    raisePayload("unsupported build pool payload version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raisePayload("build pool payload length mismatch")
  result.name = readString(bytes, pos)
  result.capacity = readU32Le(bytes, pos)
  if pos != bytes.len:
    raisePayload("trailing build pool payload bytes")

proc poolPayload*(pool: BuildPoolDef): string {.dynOrStatic.} =
  fromBytes(encodeBuildPoolPayload(pool))

proc writeRunEdgeLease(outp: var seq[byte]; lease: RunEdgeLease) =
  outp.writeString(lease.address)
  outp.writeString(lease.consumerId)
  outp.writeByte(byte(ord(lease.policyKind)))
  outp.writeU64Le(cast[uint64](lease.ttlSeconds))

proc readRunEdgeLease(bytes: openArray[byte]; pos: var int): RunEdgeLease =
  result.address = readString(bytes, pos)
  result.consumerId = readString(bytes, pos)
  let kindByte = readByte(bytes, pos)
  if kindByte > byte(ord(relDelayed)):
    raisePayload("invalid run-edge lease policy kind")
  result.policyKind = RunEdgeLeaseKind(kindByte)
  result.ttlSeconds = cast[int64](readU64Le(bytes, pos))

proc writeTargetExportEntry(outp: var seq[byte]; entry: TargetExportEntry) =
  outp.writeString(entry.name)
  outp.writeByte(byte(ord(entry.kind)))
  outp.writeString(entry.owningPackage)
  outp.writeString(entry.actionId)
  outp.writeString(entry.sourceFile)
  outp.writeU32Le(uint32(max(entry.sourceLine, 0)))
  # Named-Runnable-Edges N0 (v3): trailing run-edge fields. Non-run-edge
  # rows carry two empty seqs, so a table with no ``run "name", ...`` row
  # encodes the same logical shape it did at v2.
  outp.writeStringSeq(entry.runArgs)
  outp.writeU32Le(uint32(entry.consumes.len))
  for lease in entry.consumes:
    outp.writeRunEdgeLease(lease)

proc readTargetExportEntry(bytes: openArray[byte]; pos: var int;
                           version: uint16):
    TargetExportEntry =
  result.name = readString(bytes, pos)
  let kindByte = readByte(bytes, pos)
  let maxKind =
    if version >= 3'u16: byte(ord(tekRunEdge))
    elif version >= 2'u16: byte(ord(tekCollection))
    else: byte(ord(tekExplicit))
  if kindByte > maxKind:
    raisePayload("invalid target export entry kind")
  result.kind = TargetExportKind(kindByte)
  result.owningPackage = readString(bytes, pos)
  result.actionId = readString(bytes, pos)
  result.sourceFile = readString(bytes, pos)
  result.sourceLine = int(readU32Le(bytes, pos))
  # v1/v2 payloads have no run-edge trailers — leave the fields empty so
  # legacy artifacts decode byte-compatibly.
  if version >= 3'u16:
    result.runArgs = readStringSeq(bytes, pos)
    let consumeCount = readElementCount(bytes, pos, RunEdgeLeaseMinBytes,
      "run-edge lease")
    result.consumes = newSeq[RunEdgeLease](consumeCount)
    for i in 0 ..< consumeCount:
      result.consumes[i] = readRunEdgeLease(bytes, pos)

proc writeTargetExportAmbiguity(outp: var seq[byte];
                                ambiguity: TargetExportAmbiguity) =
  outp.writeString(ambiguity.name)
  outp.writeStringSeq(ambiguity.candidates)

proc readTargetExportAmbiguity(bytes: openArray[byte]; pos: var int):
    TargetExportAmbiguity =
  result.name = readString(bytes, pos)
  result.candidates = readStringSeq(bytes, pos)

proc encodeTargetExportTablePayload*(table: TargetExportTable):
    seq[byte] {.dynOrStatic.} =
  ## Named-Targets M1: SSZ-style frame around the project-scoped
  ## target-export table. The table travels as the payload of a single
  ## ``gnkMetadata`` node on the GraphFragment (stableName
  ## ``reprobuild.target-export-table.v1``) so ``repro graph`` and the
  ## M2 CLI resolver consume one source of truth.
  var payload: seq[byte] = @[]
  payload.writeU32Le(uint32(table.entries.len))
  for entry in table.entries:
    payload.writeTargetExportEntry(entry)
  payload.writeU32Le(uint32(table.ambiguities.len))
  for ambiguity in table.ambiguities:
    payload.writeTargetExportAmbiguity(ambiguity)

  result.add(TargetExportTablePayloadMagic)
  result.writeU16Le(TargetExportTablePayloadVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodeTargetExportTablePayload*(bytes: openArray[byte]):
    TargetExportTable {.dynOrStatic.} =
  ## Decode the SSZ-style framed target-export-table payload.
  ## Spec-Implementation M5: v1 and v2 payloads both decode through
  ## this proc per the backward-compatibility rule in
  ## Build-Graph-Collections.md §"Persistence and the Target-Export
  ## Table". v1 entries' ``kind`` byte is restricted to
  ## ``{tekImplicit, tekExplicit}``; v2 entries additionally accept
  ## ``{tekAggregate, tekCollection}``.
  if bytes.len < 10:
    raisePayload("truncated target export table envelope")
  for i in 0 ..< TargetExportTablePayloadMagic.len:
    if bytes[i] != TargetExportTablePayloadMagic[i]:
      raisePayload("unknown target export table payload magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version notin {1'u16, 2'u16, TargetExportTablePayloadVersion}:
    raisePayload("unsupported target export table payload version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raisePayload("target export table payload length mismatch")
  let entryCount = readElementCount(bytes, pos, TargetExportEntryMinBytes,
    "target export entry")
  result.entries = newSeq[TargetExportEntry](entryCount)
  for i in 0 ..< entryCount:
    result.entries[i] = readTargetExportEntry(bytes, pos, version)
  let ambiguityCount = readElementCount(bytes, pos, StringPairMinBytes,
    "target export ambiguity")
  result.ambiguities = newSeq[TargetExportAmbiguity](ambiguityCount)
  for i in 0 ..< ambiguityCount:
    result.ambiguities[i] = readTargetExportAmbiguity(bytes, pos)
  if pos != bytes.len:
    raisePayload("trailing target export table payload bytes")

proc targetExportTablePayload*(table: TargetExportTable): string {.dynOrStatic.} =
  fromBytes(encodeTargetExportTablePayload(table))

proc encodeCertificateExportTablePayload*(table: CertificateExportTable):
    seq[byte] {.dynOrStatic.} =
  ## Test-Certificates TC-9a: SSZ-style frame around a package's
  ## certificate-export table, the payload of the
  ## ``reprobuild.certificate-export-table.v1`` metadata node. Same framing
  ## as the target-export table (magic, u16 version, u32 length).
  var payload: seq[byte] = @[]
  payload.writeU32Le(uint32(table.entries.len))
  for entry in table.entries:
    payload.writeString(entry.name)
    payload.writeString(entry.owningPackage)
    payload.writeByte(byte(ord(entry.nodeKind)))
    payload.writeString(entry.node)
    payload.writeByte(if entry.implicit: 1'u8 else: 0'u8)
    payload.writeString(entry.sourceFile)
    payload.writeU32Le(uint32(max(entry.sourceLine, 0)))
  result.add(CertificateExportTablePayloadMagic)
  result.writeU16Le(CertificateExportTablePayloadVersion)
  result.writeU32Le(uint32(payload.len))
  result.add(payload)

proc decodeCertificateExportTablePayload*(bytes: openArray[byte]):
    CertificateExportTable {.dynOrStatic.} =
  ## Decode ``encodeCertificateExportTablePayload``. Every malformed shape
  ## raises; nothing is repaired.
  if bytes.len < 10:
    raisePayload("truncated certificate export table envelope")
  for i in 0 ..< CertificateExportTablePayloadMagic.len:
    if bytes[i] != CertificateExportTablePayloadMagic[i]:
      raisePayload("unknown certificate export table payload magic")
  var pos = 4
  let version = readU16Le(bytes, pos)
  if version != CertificateExportTablePayloadVersion:
    raisePayload("unsupported certificate export table payload version")
  let payloadLength = int(readU32Le(bytes, pos))
  if pos + payloadLength != bytes.len:
    raisePayload("certificate export table payload length mismatch")
  let entryCount = readElementCount(bytes, pos,
    CertificateExportEntryMinBytes, "certificate export entry")
  result.entries = newSeq[CertificateExportEntry](entryCount)
  for i in 0 ..< entryCount:
    var entry: CertificateExportEntry
    entry.name = readString(bytes, pos)
    entry.owningPackage = readString(bytes, pos)
    let kindByte = readByte(bytes, pos)
    if kindByte > byte(ord(high(CertificateNodeKind))):
      raisePayload("invalid certificate export node kind")
    entry.nodeKind = CertificateNodeKind(kindByte)
    entry.node = readString(bytes, pos)
    let implicitByte = readByte(bytes, pos)
    if implicitByte > 1'u8:
      raisePayload("invalid certificate export implicit flag")
    entry.implicit = implicitByte == 1'u8
    entry.sourceFile = readString(bytes, pos)
    entry.sourceLine = int(readU32Le(bytes, pos))
    result.entries[i] = entry
  if pos != bytes.len:
    raisePayload("trailing certificate export table payload bytes")

proc certificateExportTablePayload*(table: CertificateExportTable): string
    {.dynOrStatic.} =
  fromBytes(encodeCertificateExportTablePayload(table))

proc callIdentity*(call: PublicCliCall): string {.dynOrStatic.} =
  var parts = @[call.packageName, call.executableName, call.subcommand,
                call.providerEntrypointId]
  for arg in call.arguments:
    parts.add(arg.name & ":" & arg.nimType & ":" & $arg.role & ":" &
      $arg.format & ":" & $arg.placement & ":" & $arg.repeated & "=" &
      arg.encodedValue)
  parts.join("|")

proc stableHashHex(value: string): string =
  var hash = 0xcbf29ce484222325'u64
  for ch in value:
    hash = hash xor uint64(ord(ch))
    hash = hash * 0x100000001b3'u64
  hash.toHex(16).toLowerAscii()

proc actionIdPart(value: string): string =
  for ch in value:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}:
      result.add(ch.toLowerAscii())
    elif ch in {' ', '/', '\\', ':'}:
      if result.len == 0 or result[^1] != '-':
        result.add('-')
    else:
      result.add(toHex(ord(ch), 2).toLowerAscii())
  while result.len > 0 and result[^1] == '-':
    result.setLen(result.len - 1)
  if result.len == 0:
    result = "tool"

proc defaultToolActionId*(call: PublicCliCall): string {.dynOrStatic.} =
  var base = actionIdPart(call.executableName)
  if call.subcommand.len > 0:
    base.add("-" & actionIdPart(call.subcommand))
  base & "-" & stableHashHex(callIdentity(call))

# --- Graph Extensions API ---

proc extensionTypeId*[T](): string =
  when T is NimPackageExtension:
    "NimPackageExtension"
  elif T is GeneratedFileExtension:
    "GeneratedFileExtension"
  else:
    {.error: "Type is not registered as a graph extension".}

proc storeExtension*[T](obj: var BuildActionDef; val: T) =
  let id = extensionTypeId[T]()
  var found = false
  for box in obj.extensions:
    if box.typeId == id:
      cast[TypedExtensionBox[T]](box).val = val
      found = true
      break
  if not found:
    obj.extensions.add(TypedExtensionBox[T](typeId: id, val: val))

proc retrieveExtension*[T](obj: BuildActionDef): Option[T] =
  let id = extensionTypeId[T]()
  for box in obj.extensions:
    if box.typeId == id:
      return some(cast[TypedExtensionBox[T]](box).val)
  return none[T]()

proc storeExtension*[T](obj: var BuildTargetDef; val: T) =
  let id = extensionTypeId[T]()
  var found = false
  for box in obj.extensions:
    if box.typeId == id:
      cast[TypedExtensionBox[T]](box).val = val
      found = true
      break
  if not found:
    obj.extensions.add(TypedExtensionBox[T](typeId: id, val: val))

proc retrieveExtension*[T](obj: BuildTargetDef): Option[T] =
  let id = extensionTypeId[T]()
  for box in obj.extensions:
    if box.typeId == id:
      return some(cast[TypedExtensionBox[T]](box).val)
  return none[T]()



proc registerBuildTargetExtension*[T](targetName: string; val: T) =
  var found = false
  for i in 0 ..< buildTargetRegistry.len:
    if buildTargetRegistry[i].name == targetName:
      buildTargetRegistry[i].storeExtension(val)
      found = true
      break
  if not found:
    for i in 0 ..< collectionRegistry.len:
      if collectionRegistry[i].name == targetName:
        collectionRegistry[i].storeExtension(val)
        found = true
        break


proc getBuildTargetDef*(name: string): Option[BuildTargetDef] {.dynOrStatic.} =
  for target in buildTargetRegistry:
    if target.name == name:
      return some(target)
  for target in collectionRegistry:
    if target.name == name:
      return some(target)
  return none(BuildTargetDef)

# --- Builtin fs additions ---

proc ensureLine*(tool: ReproFs; output, line: string; actionId = "";
                 deps: openArray[string] = [];
                 after: openArray[BuildActionDef] = [];
                 cacheable = true; commandStatsId = "";
                 actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  discard tool
  let call = builtinFsCall("ensureLine", [
    outputArg("output", output),
    cliArg("line", line)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("ensureLine", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

proc ensureSnippet*(tool: ReproFs; output, blockId, snippet: string;
                    actionId = "";
                    deps: openArray[string] = [];
                    after: openArray[BuildActionDef] = [];
                    cacheable = true; commandStatsId = "";
                    actionCachePolicy = defaultActionCachePolicy()):
    BuildActionDef {.discardable, dynOrStatic.} =
  ## Ensure ``output`` holds the managed block ``blockId`` of the package
  ## declaring this action, with ``snippet`` as its content
  ## (reprobuild-pm spec/CLI/internal/fs-file-utilities.md §3). The
  ## sentinels are ``# >>> repro:project:<packageName>:<blockId> >>>`` and its
  ## closing twin, rendered by the managed-file writer: the caller names the
  ## block, never the sentinel text, so every writer reads every block.
  ##
  ## ``<packageName>`` is the package whose ``build:`` body is running
  ## (``currentOwningPackage``); a call outside one has no owner to name and
  ## is refused.
  discard tool
  let packageName = currentOwningPackage()
  if packageName.len == 0:
    raise newException(ValueError, "fs.ensureSnippet(" & output & ", " &
      blockId & "): called outside a package's build body, so the block " &
      "has no owning package to name in its sentinels")
  let call = builtinFsCall("ensureSnippet", [
    outputArg("output", output),
    cliArg("scope", "project"),
    cliArg("packageName", packageName),
    cliArg("blockId", blockId),
    cliArg("snippet", snippet)
  ])
  let selectedActionId =
    if actionId.len > 0: actionId else: defaultBuiltinActionId("ensureSnippet", output)
  recordCommandAction(selectedActionId, call, deps = combineActionDeps(deps, after),
    cacheable = cacheable, commandStatsId = commandStatsId,
    dependencyPolicy = automaticMonitorPolicy(),
    actionCachePolicy = actionCachePolicy)

# Registration
registerExtension[NimPackageExtension]("NimPackageExtension")
registerExtension[GeneratedFileExtension]("GeneratedFileExtension")
