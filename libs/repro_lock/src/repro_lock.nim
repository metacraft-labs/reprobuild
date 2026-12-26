## ``repro_lock`` — the committed solved-graph lock (Locking-And-Solver.md,
## milestone MO-1).
##
## This module owns the on-disk **committed solved-graph lock**: the
## artifact that pins the solver's resolved package graph — concrete
## versions, variant (option) assignments, and per-package source
## identities — into a TOML file committed in the project repo. It is the
## reproducibility boundary the manifest-optional workspace model leans
## on (see Workspace-Manifest-Optional.milestones.org §MO-1).
##
## **NOT to be confused with** the manifest-repo SHA lock
## (``repro_workspace_manifests/lock_writer.nim`` /
## ``executeWorkspaceLock``). That artifact pins per-repo git revisions
## under ``.repo/manifests/locks/...`` and is a *different* store. The
## committed solved-graph lock here is repo-local, lives next to the
## project file, and serializes the SOLVER output (``UnifiedSolution``),
## not workspace VCS state.
##
## ## On-disk format (``reprobuild.solved-graph-lock.v3``)
##
## ```toml
## schema = "reprobuild.solved-graph-lock.v3"
##
## [lock]
## platform = "amd64-linux"
## optimal = true
## inputs_digest = "fnv1a64:0123abcd..."
## variants = [{ name = "compiler", value = "clang" }]
## packages = [{ name = "nim", version = "2.2.0", source = "nim", selection = "selected" }]
## deps = [
##   { name = "app", self = "true", coord_kind = "vcs", url = "...", revision = "<sha>", integrity = "git-sha1:<sha>", ... },
##   # (comment: the self entry changes on every landing, so it is set apart)
##   { name = "lib", coord_kind = "vcs", ... }
## ]
## ```
##
## **There is exactly one schema every writer emits, and it is v3.**
## ``serializeSolvedGraphLock`` and ``serializeLockedDependencies`` both
## produce ``…v3`` documents that ``parseSolvedGraphLock`` and
## ``parseLockedDependencies`` accept; a document this module writes is a
## document this module reads back. The regression that pins the invariant is
## ``tests/t_lock_writer_output_reads_back.nim``.
##
## **A ``deps`` record pins an IDENTITY, never a materialization**
## (Workspace-Manifests.md §"The locked-dependency model", §"Mode-agnostic"):
## name, coordinates, integrity, solved version and metadata. It carries NO
## filesystem ``path``. Where a dependency is checked out is a fact about the
## machine reading the lock, so it is derived there, from the dependency's
## NAME (``repro_cli_support``'s ``lockedDepCheckoutPath``: the develop
## overrides, then the workspace membership, then a checkout present beneath
## the lock's directory, then the one-level sibling ``../<name>``). The one entry that needs a marker — the
## lock's OWN repository — carries ``self = "true"``, which is metadata about
## the record, not a location.
##
## ``…v2`` is still READ, so every lock committed before v3 keeps working, and
## its ``path`` key is NOT authoritative: ``"."`` (or an empty value on a VCS
## entry) identifies the self entry, exactly as v2 consumers recognized it,
## and every other recorded path is discarded and derived locally as for v3.
## A recorded path is the one field of a v2 record that goes stale while the
## dependency is unchanged — issue
## ``2026-10-14-committed-lock-records-a-filesystem-path-per-dependency`` —
## so believing it is what the v3 reader exists to stop. The historical
## ``…v1`` tag is rejected on read (regenerate with ``repro lock refresh``);
## nothing writes v1 or v2.
##
## The ``variants`` / ``packages`` arrays are **inline-table arrays**
## (``field = [{...}, {...}]``), not nested ``[[array.of.tables]]`` — the
## pinned ``status-im/nim-toml-serialization`` does not support the
## latter, so the codebase (and this module) hand-writes/parses the
## inline form, matching prior milestones.
##
## ## Solver-Outputs coverage (Locking-And-Solver.md §"Solver Outputs")
##
## Captured: concrete version assignment (``packages[].version``),
## concrete option assignment (``variants[]``), repository/source identity
## per package definition (``packages[].source`` — the solver-keyed
## definition identity), the global optimality decision (``optimal``), the
## platform fact, and provenance of the solver inputs (``inputs_digest``).
##
## Deferred richness (documented, not stubbed): installation-method /
## installer-strength classification, execution-profile checksum
## expectations, effective-activity set, and richer *source provenance*
## (exact git revisions per definition — that belongs to the manifest-repo
## SHA-lock layer and MO-2's evidence model). MO-1 records the source
## identity the unified solver actually keys on (the package-definition
## name); deeper provenance layers above it.
##
## ## Locked provisioning realizations (ReproOS-Campaign-Completion M7 D2)
##
## A v2 document may also carry ``provisioning = [{ record = "…", … }]`` —
## the locked provisioning realizations of ``repro_lock/provisioning``,
## re-exported here. The key is written only when there is at least one
## record, so a lock without them is byte-identical to what this module
## wrote before they existed; the reader is strict about it (see that
## module). They are not part of ``lockIdentityOf``: see
## ``LockedDependencies.provisioning``.

import std/[algorithm, strutils, tables]

import repro_solver
import repro_multihash
import repro_lock/identity
import repro_lock/toml_subset
import repro_lock/provisioning
import repro_lock/catalog_imports
import repro_lock/certificate_policy

export UnifiedSolution
export SelectionStatus
export repro_multihash
export identity
export provisioning
export catalog_imports

const SolvedGraphLockSchemaV1* = "reprobuild.solved-graph-lock.v1"
  ## The historical MO-1 schema string, retained ONLY so a stale lock can be
  ## recognized and named in the reader's diagnostic. It is not written by
  ## anything and not accepted by anything: the reader REJECTS a v1-tagged lock
  ## loudly (regenerate with ``repro lock refresh``).
  ##
  ## Until the round-trip fix this constant was also the in-memory tag that
  ## ``solutionToLock`` / ``solvedPartOf`` stamped on a freshly built
  ## ``SolvedGraphLock``, and ``serializeSolvedGraphLock`` wrote it to disk —
  ## producing documents ``parseSolvedGraphLock`` refused to read. Both now
  ## stamp ``SolvedGraphLockSchemaV3``, the schema every writer emits.

const SolvedGraphLockSchemaV2* = "reprobuild.solved-graph-lock.v2"
  ## Workspace-Manifest-Optional MO-8 — the self-describing committed lock. It
  ## preserves the solved-graph payload (``variants`` / ``packages`` /
  ## ``optimal`` / ``platform`` / ``inputs_digest``) as a sub-part AND adds the
  ## unified ``deps`` set — each locked dependency with checkout COORDINATES
  ## (a sum over VCS / repro-store / registry) and a self-describing INTEGRITY
  ## multihash.
  ##
  ## READ-ONLY now. A v2 ``deps`` record also carried a workspace-relative
  ## ``path``; v3 drops it (see ``SolvedGraphLockSchemaV3``), and the reader
  ## takes from a v2 path only whether the entry is the lock's own repository
  ## (``"."``) — every other recorded path is ignored.

const SolvedGraphLockSchemaV3* = "reprobuild.solved-graph-lock.v3"
  ## The committed-lock schema every writer emits. Identical to v2 except that
  ## a ``deps`` record carries no ``path``: a lock pins identity, never a
  ## materialization (Workspace-Manifests.md §"The locked-dependency model").
  ## The lock's own repository is marked ``self = "true"`` instead of
  ## ``path = "."``. The reader accepts v3 and v2 and is LOUD on any other
  ## schema (including the old ``…v1``).
  ##
  ## A VCS ``deps`` record carries no ``ref`` (2026-11-02). Writers before
  ## then recorded one, a published branch containing the pin; it is read and
  ## discarded, and the next write of the lock drops it. The schema tag stays
  ## v3: every v3 reader — this one, older ``repro`` binaries and the CI
  ## readers of a committed lock — already reads an absent ``ref`` as the
  ## empty, advisory value it always allowed, so dropping it is not a
  ## breaking change, and a version bump would only make those readers
  ## refuse locks they can read.

const SelfLockedDepPath* = "."
  ## The in-memory ``LockedDep.path`` of the lock's OWN repository: the
  ## directory holding the lock, relative to itself. It is what
  ## ``isSelfLockedDep`` tests and what ``serializeLockedDependencies`` turns
  ## into ``self = "true"`` on disk.

type
  LockedVariant* = object
    ## One concrete option (variant) assignment from the solve.
    name*: string
    value*: string

  LockedPackage* = object
    ## One concrete package node from the solve. ``source`` is the
    ## repository/source identity the solver keyed the definition on
    ## (MO-1: the package-definition name); ``version`` is the concrete
    ## resolved version.
    ##
    ## ``selection`` is the Named-Lock-Files §5.6 fact (owner decision
    ## 2026-08-21, NLF-M9): whether anything in the solve required this
    ## instance. **It is PERSISTED rather than recomputed**, and the reason is
    ## structural: a lock document records the solve's OUTPUT — versions,
    ## variant assignments, source identities — and carries no dependency
    ## edges and no variant-conditioned gates. Selection is a property of
    ## those edges, so it cannot be recovered from a lock alone; recovering it
    ## would mean re-reading the solver INPUTS, which is precisely the step a
    ## pinned lock exists to avoid, and would make the answer depend on inputs
    ## that may have moved since the lock was written.
    ##
    ## The field records a fact and decides no policy. It is not read by
    ## ``canonicalSolvedGraph`` (so it does not enter ``lockIdentity``), it
    ## does not filter ``packages``, and it does not affect materiality.
    ##
    ## ``target`` is Platform-And-Microarchitecture-Constraints PMC-4: the
    ## microarchitecture the instance RESOLVED FOR, in
    ## ``packages_schema.renderResolvedTarget``'s spelling. Unlike
    ## ``selection`` it IS projected into ``lockIdentity``, and the
    ## difference is not arbitrary — ``selection`` is a fact about which
    ## instances the solve required, while ``target`` is a fact about WHICH
    ## ARTIFACT the instance is. Two locks that name the same package at the
    ## same version resolved for two different microarchitectures are two
    ## different answers, and §6.2's rule ("anything that legitimately
    ## distinguishes two lock files must be something the key already
    ## captures") admits it for exactly that reason.
    ##
    ## Written only when non-empty and read with a default, so a lock
    ## committed before PMC-4 round-trips byte-identically and keeps the
    ## identity it had.
    name*: string
    version*: string
    source*: string
    selection*: SelectionStatus
    target*: string

  SolvedGraphLock* = object
    ## In-memory shape of the committed lock. Round-trips through
    ## ``serializeSolvedGraphLock`` / ``parseSolvedGraphLock``.
    schema*: string
    platform*: string
    optimal*: bool
    inputsDigest*: string
    variants*: seq[LockedVariant]
    packages*: seq[LockedPackage]

  SolvedGraphLockParseError* = object of CatchableError
    ## Raised by ``parseSolvedGraphLock`` on a missing/mismatched schema
    ## or a structurally malformed body.

  CoordKind* = enum
    ## The source kind a ``LockedDep``'s checkout coordinates address. The
    ## ``vcs`` case is the primary one for workspace repos; ``store`` and
    ## ``registry`` generalize the model to repro-store / package-registry
    ## sources (carried so the format is future-proof).
    ckVcs = "vcs"
    ckStore = "store"
    ckRegistry = "registry"
    ckForeign = "foreign"

  Coordinates* = object
    ## What you hand the source to OBTAIN a dependency — a sum over source
    ## kinds. Distinct from integrity (what the obtained content is verified
    ## against); for a git dep the ``revision`` and the integrity often carry
    ## the same object id, but they answer different questions.
    case kind*: CoordKind
    of ckVcs:
      url*: string        ## fetch URL.
      revision*: string   ## exact pinned revision (commit id).
      ## No branch is recorded. A pin's bytes depend only on the pinned
      ## commit, never on which published branch contains it: that is a fact
      ## about the writer's remote-tracking refs, it changes when a sibling is
      ## published or a remote is fetched, and a certificate binds the lock's
      ## bytes (Unified-Locking-And-Hooks.md §14.2). Whether the revision is
      ## published is the pre-push gate's question, asked at push time.
    of ckStore:
      storeHash*: string  ## repro-store content hash.
    of ckRegistry:
      registryName*: string
      registryVersion*: string
    of ckForeign:
      provisioner*: string          ## The name of the foreign provisioner, e.g. "nix", "scoop"
      foreignCoordinates*: string   ## The foreign coordinate identifier string


  LockedArchive* = object
    ## Where the bytes of a store-sourced dependency come from, pinned: an
    ## upstream release archive and the SHA-256 it must hash to.
    ##
    ## ``ckStore``'s ``store_hash`` names WHICH package version a pin means
    ## (a BLAKE3 over name + version + platform). It says nothing about where
    ## to get it, so a reprobuild that does not already hold the version
    ## cannot realize it. This is the other half: written by ``repro lock
    ## refresh`` when it resolves the version to an upstream archive for the
    ## lock's platform (reprobuild-specs Distribution-And-Packaging, M5 "pin
    ## the provider-compile toolchain"), and verified by realization against
    ## the bytes it downloads. The digest is part of the committed pin; it is
    ## never re-read from the network at use time.
    ##
    ## Empty (``url == ""``) for every dependency that has no such archive,
    ## and then not written at all, so every lock written before this field
    ## existed re-serializes byte-identically.
    url*: string              ## ``archive_url``.
    sha256*: string           ## ``archive_sha256``, lowercase hex.
    archiveType*: string      ## ``archive_type``: ``zip``, ``tar.xz``, ...
    build*: string
      ## ``archive_build``: ``binary`` (the archive holds the package ready
      ## to use) or ``source`` (the archive holds sources the realizer builds;
      ## see ``LockedArchiveSource``).

  LockedDep* = object
    ## One pinned dependency in the unified model. Workspace repos and solved
    ## packages are both just dependencies with coordinates + integrity; the
    ## "workspace repos vs solved graph" split is not a real boundary.
    name*: string             ## identity.
    path*: string
      ## Where THIS machine has the dependency checked out, relative to the
      ## directory the lock is read against (``committedLockPathBase`` in
      ## ``repro_cli_support``) — a LOCAL MATERIALIZATION, never part of the
      ## lock. It is NEVER SERIALIZED and never read from a lock document:
      ## ``parseLockedDependencies`` sets ``SelfLockedDepPath`` (``.``) on the
      ## lock's own repository, the one-level sibling default
      ## (``defaultLockedDepCheckoutPath``) on every other VCS entry, and ""
      ## on a non-VCS one; ``repro_cli_support``'s ``localizeLockedDeps``
      ## then replaces the default with what this machine actually declares
      ## (develop overrides, workspace membership, a nested checkout). A
      ## writer that builds a ``LockedDep`` from a checkout sets it to where
      ## it observed the checkout, for its own use; the serializer drops it.
      ##
      ## So no code may compare a ``path`` against another lock's or treat it
      ## as recorded: two locks that name one dependency agree or disagree on
      ## its IDENTITY (name, coordinates, integrity), not on where some writer
      ## once found it. Use ``isSelfLockedDep`` for the self test.
    coordinates*: Coordinates
    integrity*: string        ## self-describing multihash (``<alg>:<digest>``).
    version*: string          ## solved version/option assignment where
                              ## applicable (empty for a plain workspace repo).
    visibility*: string       ## ``public`` / ``org`` / ``team`` / ``personal``.
    participation*: string    ## ``""`` (shared) / ``evidence-only``.
    depends*: seq[string]     ## develop-set dependency edges (by name).
    tags*: seq[string]        ## subset-selection tags (`repro sync --tags=`).
    archive*: LockedArchive
      ## The pinned upstream archive a store-sourced dependency is realized
      ## from, when ``repro lock refresh`` resolved one. See ``LockedArchive``.
    catalog*: string
      ## The catalog import (its ``repo``, as ``catalog_imports`` pins it) a
      ## catalog package was resolved from: a `nimble:` row names the Nimble
      ## index it came from (Nimble-Package-Catalog.md NPC-AREQ19). Empty for
      ## every other dependency, and then not written, so every lock written
      ## before it re-serializes byte-identically.

  LockedDependencies* = object
    ## The unified locked-dependency model (MO-8). It SUBSUMES the
    ## resolved-repo facts, the manifest-repo per-repo lock revisions, and
    ## the committed solved-graph lock's package data: the solved-graph
    ## payload is preserved as a sub-part (``platform`` / ``optimal`` /
    ## ``inputsDigest`` / ``variants`` / ``packages``) and ``deps`` is the
    ## set of per-dependency coordinates + integrity.
    schema*: string
    platform*: string
    optimal*: bool
    inputsDigest*: string
    variants*: seq[LockedVariant]
    packages*: seq[LockedPackage]
    deps*: seq[LockedDep]
    provisioning: seq[LockedRealization]
      ## M7 deliverable 2 — the locked provisioning realizations
      ## (``repro_lock/provisioning``), serialised under the ``provisioning``
      ## key and ONLY when non-empty, so every lock written before them
      ## re-serialises byte-identically.
      ##
      ## Deliberately NOT exported. A record is handed out for USE only by
      ## ``lockedRealizationFor``, which takes the CURRENT interface and
      ## contribution fingerprints and refuses a stale record. The one other
      ## reader is ``lockedProvisioningClaims``, which hands the raw records
      ## to the provisioning RESOLVER
      ## (``repro_interface_artifacts/contribution_selection``) so it can
      ## learn which contributor each record pins; that resolver re-checks
      ## every record through ``requireCurrentRealization`` (the same gate)
      ## plus the catalog coordinate and realization before selecting from
      ## it. Set it with ``withProvisioningRealizations``.
      ##
      ## Deliberately NOT projected into ``lockIdentityOf`` either. The spec
      ## (Provisioning-Contributions.md, Locks And Snapshots) requires that
      ## refreshing only a contribution leave downstream typechecking cached
      ## while invalidating the realization and build edges that selected
      ## it. The §6.2 lock identity governs EVERY action under the lock, so
      ## folding the record in would invalidate typechecking too.
      ##
      ## The realization and build edges that select a locked realization
      ## ARE keyed on its contribution fingerprint (M7 deliverables 3/4): a
      ## resolver-selected ``ProvisioningPin`` carries it, and
      ## ``repro_tool_profiles`` folds it into the acquisition plan's lock
      ## identity, which keys the realized prefix, the tool profile
      ## fingerprint and the typed-tool action fingerprint. So a
      ## contribution-only refresh moves those keys while this identity --
      ## and with it downstream typechecking -- stays put. A record whose
      ## contribution no longer matches the catalogs is REFUSED by the
      ## resolver, never re-used.
    catalogImports: seq[LockedCatalogImport]
      ## ReproOS M6 deliverable 1 -- the catalog import pins
      ## (``repro_lock/catalog_imports``), serialised under the
      ## ``catalog_imports`` key and ONLY when non-empty, so every lock
      ## written before them re-serialises byte-identically. Not projected
      ## into ``lockIdentityOf``, for the reason ``provisioning`` is not: they
      ## govern which catalog revisions a provisioning selection is verified
      ## against, never typechecking. Set with ``withCatalogImportPins``.
    certificatePolicySection*: string
      ## Test-Certificates TC-9b: the ``[certificate_policy]`` snapshot,
      ## VERBATIM as the lock carries it (``""`` when it carries none).
      ##
      ## Kept as text, not parsed here, on purpose. Only the writers that
      ## evaluate the provider (``repro lock refresh`` and the certifying
      ## run's lock-update node) may change it; every other writer -- the
      ## commit-time re-pin above all -- must carry it through byte for byte,
      ## hand edits included. The strict reader in
      ## ``repro_lock/certificate_policy`` is what the gates judge it with, so
      ## a malformed snapshot does not make the lock unreadable to a build; it
      ## makes the GATES refuse.

const
  LockedArchiveBinary* = "binary"
    ## ``LockedArchive.build``: unpack the archive and use what it holds.
  LockedArchiveSource* = "source"
    ## ``LockedArchive.build``: unpack the archive and build the package
    ## from the sources it holds.

proc isPinned*(archive: LockedArchive): bool =
  ## Whether a lock entry carries an archive pin at all.
  archive.url.len > 0

# ---------------------------------------------------------------------------
# Provenance digest (dependency-free, deterministic)
# ---------------------------------------------------------------------------

proc fnv1a64Hex*(s: string): string =
  ## FNV-1a 64-bit hex digest. Deterministic and dependency-free — used
  ## only as a provenance/drift signal for the solver-inputs text, NOT as
  ## a security primitive.
  var h: uint64 = 0xcbf29ce484222325'u64
  for ch in s:
    h = h xor uint64(ord(ch))
    h = h * 0x100000001b3'u64
  result = newStringOfCap(16)
  const digits = "0123456789abcdef"
  for shift in countdown(60, 0, 4):
    result.add(digits[int((h shr uint64(shift)) and 0xF'u64)])

proc inputsDigestOf*(inputsText: string): string =
  ## The canonical ``inputs_digest`` value for a solver-inputs text body.
  "fnv1a64:" & fnv1a64Hex(inputsText)

# ``currentPlatformId`` moved to ``repro_lock/identity`` (re-exported above) so
# the build engine can read the same definition without importing the solver.

# ---------------------------------------------------------------------------
# Conversions: solution <-> lock
# ---------------------------------------------------------------------------

proc solutionToLock*(sol: UnifiedSolution; platform: string;
                     inputsText: string): SolvedGraphLock =
  ## Build a ``SolvedGraphLock`` from a solved ``UnifiedSolution``. The
  ## variant/package lists are sorted by name so the serialized lock is
  ## deterministic regardless of the (unordered) ``Table`` iteration
  ## order — two solves of the same graph produce byte-identical locks.
  result = SolvedGraphLock(
    schema: SolvedGraphLockSchemaV3,
    platform: platform,
    optimal: sol.optimal,
    inputsDigest: inputsDigestOf(inputsText),
    variants: @[],
    packages: @[])
  var vnames: seq[string] = @[]
  for name in sol.variants.keys: vnames.add(name)
  vnames.sort()
  for name in vnames:
    result.variants.add(LockedVariant(name: name, value: sol.variants[name]))
  var pnames: seq[string] = @[]
  for name in sol.packages.keys: pnames.add(name)
  pnames.sort()
  for name in pnames:
    result.packages.add(LockedPackage(
      name: name, version: sol.packages[name], source: name,
      # NLF-M9 — carry the fact through. ``ssSelected`` for a solution that
      # recorded nothing (an empty ``selected`` table) is the status-quo
      # reading: every consumer treated every instance as required before the
      # fact existed, and this milestone changes no policy.
      selection: sol.selected.getOrDefault(name, ssSelected)))

proc lockToSolution*(lock: SolvedGraphLock): UnifiedSolution =
  ## Reconstruct the ``UnifiedSolution`` a build path consumes from a
  ## loaded lock. This is the deterministic counterpart of
  ## ``solutionToLock``: a write→read round-trip yields the same
  ## variant/package assignments, the same ``optimal`` flag, and (NLF-M9) the
  ## same per-instance selection statuses.
  result = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    selected: initTable[string, SelectionStatus](),
    optimal: lock.optimal)
  for v in lock.variants:
    result.variants[v.name] = v.value
  for p in lock.packages:
    result.packages[p.name] = p.version
    result.selected[p.name] = p.selection

# ---------------------------------------------------------------------------
# Named-Lock-Files §6.2 — the canonical solved graph a lock identity hashes
# ---------------------------------------------------------------------------

proc canonicalSolvedGraph*(lock: SolvedGraphLock): CanonicalSolvedGraph =
  ## Project a loaded lock onto §6.2's canonical solved graph.
  ##
  ## `schema`, `optimal` and `inputsDigest` are deliberately dropped. The
  ## first two are reports about the FILE and the SOLVE; `inputsDigest` is a
  ## digest over the solver INPUTS — the constraint set — and keying on it is
  ## the formula §6.2 was corrected away from on 2026-08-18. See
  ## `repro_lock/identity.nim`'s header for the full argument and corpus case
  ## NLF-ID-7 for the regression.
  ##
  ## `LockedPackage.source` carries the source identity §6.2's formula asks
  ## for. Today that is the solver-keyed definition identity for a bare
  ## package and a `store` / `registry:<name>` descriptor for the lifted ones
  ## (see the MO-11 note below); whichever it is, it is what the lock records
  ## about WHERE the instance comes from, so it is what enters the key.
  ##
  ## `LockedPackage.selection` (NLF-M9) is deliberately NOT projected. Whether
  ## an unselected instance enters `lockIdentity` is one of the three
  ## downstream policy questions §5.6 leaves open, and NLF-M9 answers none of
  ## them: it establishes the fact and stops. Reading the field here would
  ## move every identity of every graph containing an unselected instance,
  ## which is a policy change wearing a fact's clothes.
  result = CanonicalSolvedGraph(
    platform: lock.platform, packages: @[], graphVariants: @[])
  for v in lock.variants:
    result.graphVariants.add(
      SolvedVariantAssignment(name: v.name, value: v.value))
  for p in lock.packages:
    result.packages.add(SolvedPackageInstance(
      name: p.name, version: p.version, sourceIdentity: p.source,
      variants: @[],
      # PMC-4: projected, unlike `selection` above. See `LockedPackage`.
      resolvedTarget: p.target))

proc canonicalSolvedGraph*(sol: UnifiedSolution;
                           platform: string): CanonicalSolvedGraph =
  ## The projection for a LIVE solution, so an in-memory solved graph can be
  ## identified without a round-trip through the serializer.
  ##
  ## This overload is load-bearing and not a convenience: identity per §6.2 is
  ## over the SOLVED GRAPH, not over a serialized document, so an in-memory
  ## solution must be identifiable without touching the serializer at all. That
  ## separation is what kept the writer/reader schema mismatch (a `…lock.v1`
  ## writer against a `…v2` reader, since fixed — see
  ## `serializeSolvedGraphLock`) from ever leaking into a cache key, and it is
  ## the reason nothing on the identity path serializes.
  ##
  ## Source identity mirrors `solutionToLock`: MO-1 records the solver-keyed
  ## definition identity, which for a live solution is the package name.
  result = CanonicalSolvedGraph(
    platform: platform, packages: @[], graphVariants: @[])
  var vnames: seq[string] = @[]
  for name in sol.variants.keys: vnames.add(name)
  vnames.sort()
  for name in vnames:
    result.graphVariants.add(
      SolvedVariantAssignment(name: name, value: sol.variants[name]))
  var pnames: seq[string] = @[]
  for name in sol.packages.keys: pnames.add(name)
  pnames.sort()
  for name in pnames:
    result.packages.add(SolvedPackageInstance(
      name: name, version: sol.packages[name], sourceIdentity: name,
      variants: @[],
      # PMC-4: **[MEASURED]** left empty here, deliberately. A
      # `UnifiedSolution` is the SOLVER's answer and the solver carries no
      # microarchitecture coordinate — the target is decided later, when
      # `resolveBuiltinPackage` picks a `PlatformBinary` arm. Writing the
      # reading host's own target into this field would be a fact this value
      # does not contain, and it would make the identity of a live solution
      # depend on where it was computed rather than on what it says. The
      # honest value is "no floor", which is also what every instance in the
      # tree actually resolves to today. A caller that HAS resolved arms —
      # `repro lock refresh` — populates `LockedPackage.target`, which the
      # lock-side overload above does project.
      resolvedTarget: ""))

proc lockIdentityOf*(lock: SolvedGraphLock): LockIdentity =
  ## §6.2's key for a loaded lock. The lock-file NAME is not a parameter and
  ## cannot become one: it is a handle for CLI binding (§5) and provenance
  ## (§6.3), never a key component.
  lockIdentityOf(canonicalSolvedGraph(lock))

proc lockIdentityOf*(sol: UnifiedSolution; platform: string): LockIdentity =
  lockIdentityOf(canonicalSolvedGraph(sol, platform))

proc sameSolution*(a, b: UnifiedSolution): bool =
  ## Structural equality of two solved graphs: identical variant and
  ## package assignments and the same optimality flag. ``repro lock
  ## validate`` uses this to detect a tampered or stale lock (the lock no
  ## longer matches a fresh solve of the current inputs).
  ##
  ## NLF-M9 deliberately does NOT add `selected` to the comparison. What makes
  ## a lock stale is a policy question with its own consequences — a lock
  ## written before the fact was recorded would start reporting as stale on
  ## every validate — and §5.6 assigns the policy questions to their own
  ## milestones. The fact is recorded; nothing yet acts on it.
  if a.optimal != b.optimal: return false
  if a.variants.len != b.variants.len: return false
  if a.packages.len != b.packages.len: return false
  for k, v in a.variants:
    if b.variants.getOrDefault(k, "\0missing") != v: return false
  for k, v in a.packages:
    if b.packages.getOrDefault(k, "\0missing") != v: return false
  true

# ---------------------------------------------------------------------------
# Serialize
# ---------------------------------------------------------------------------

# ``serializeSolvedGraphLock`` is defined below, next to
# ``serializeLockedDependencies``, which it delegates to. It used to have its
# own v1-emitting body here; that body is what made the module's writer and
# reader disagree.

# ---------------------------------------------------------------------------
# Parse
# ---------------------------------------------------------------------------


proc lockStatementsOf(content: string): seq[TomlStatement] =
  ## Every statement of a lock document (``toml_subset.tomlStatements``), a
  ## value spread over several physical lines being ONE statement. A layout
  ## the subset cannot follow fails the read as a lock parse error naming the
  ## line, rather than being read as a lock that pins less than it says
  ## (Unified-Locking-And-Hooks.md §13.3, "A lock is read as TOML
  ## statements").
  try:
    for stmt in tomlStatements(content): result.add(stmt)
  except TomlSubsetLayoutError as err:
    raise newException(SolvedGraphLockParseError,
      "lock is not laid out as TOML this reader can follow: " & err.msg)

proc lockStatementSource*(content, key: string): string =
  ## The exact source bytes of the lock's top-level ``key = value``
  ## statement — every physical line of it, the last line's terminator
  ## excluded — or "" when the lock has none. A statement inside the
  ## certificate-policy snapshot is not the lock's and is never returned.
  ##
  ## This is what a partial writer replaces: replacing the statement's FIRST
  ## LINE instead leaves the rest of a multi-line value behind, a document
  ## that no longer parses (reprobuild-pm issue 2026-11-12-the-pre-commit-
  ## lock-rewrite-misreads-a-multi-line-deps-entry-and-writes-invalid-toml).
  ## Raises ``SolvedGraphLockParseError`` on a layout the reader cannot
  ## follow.
  var inPolicy = false
  for stmt in lockStatementsOf(content):
    if stmt.text.startsWith("["):
      inPolicy = isPolicyHeader(stmt.text)
      continue
    if inPolicy: continue
    let eq = stmt.text.find('=')
    if eq > 0 and stmt.text[0 ..< eq].strip() == key:
      return content[stmt.first ..< stmt.last]
  ""

proc parseSolvedGraphLock*(content: string): SolvedGraphLock =
  ## Parse a committed solved-graph lock. Round-trips
  ## ``serializeSolvedGraphLock`` (and reads the ``deps``-carrying documents
  ## ``serializeLockedDependencies`` writes, ignoring the ``deps`` array —
  ## ``parseLockedDependencies`` is the reader that keeps it). Raises
  ## ``SolvedGraphLockParseError`` on a missing/mismatched schema. Unknown keys
  ## are ignored (forward-compatible within the v2 and v3 schemas).
  result = SolvedGraphLock(schema: "", variants: @[], packages: @[])
  var sawSchema = false
  # The policy snapshot's keys (``schema``, ``name``, ...) are not lock keys,
  # so only the lines outside it are read.
  for stmt in lockStatementsOf(splitCertificatePolicySection(content).lockPart):
    let line = stmt.text
    if line.startsWith("["):
      continue
    let eq = line.find('=')
    if eq <= 0: continue
    let key = line[0 ..< eq].strip()
    let rhs = line[eq + 1 .. ^1].strip()
    case key
    of "schema":
      result.schema = parseScalarString(rhs)
      sawSchema = true
    of "platform":
      result.platform = parseScalarString(rhs)
    of "optimal":
      result.optimal = parseScalarString(rhs).toLowerAscii() == "true"
    of "inputs_digest":
      result.inputsDigest = parseScalarString(rhs)
    of "variants":
      for fields in inlineTables(rhs):
        result.variants.add(LockedVariant(
          name: fields.getOrDefault("name", ""),
          value: fields.getOrDefault("value", "")))
    of "packages":
      for fields in inlineTables(rhs):
        result.packages.add(LockedPackage(
          name: fields.getOrDefault("name", ""),
          version: fields.getOrDefault("version", ""),
          source: fields.getOrDefault("source", ""),
          # NLF-M9 — an ABSENT `selection` key reads as `selected`. The key is
          # absent exactly in a v2 document written before the fact was
          # recorded, and in such a document every instance was treated as
          # required by every consumer; reading it as `selected` reproduces
          # that behaviour byte-for-byte instead of retroactively inventing
          # the unusual claim for locks that never made it.
          selection:
            if fields.getOrDefault("selection", "") == $ssUnselected:
              ssUnselected
            else:
              ssSelected,
          # PMC-4 — an ABSENT `target` key reads as "" ("no floor"), which is
          # what every lock written before this milestone meant and the only
          # reading that keeps such a lock's identity where it was. It is NOT
          # read as the reading host's target: a lock records the answer the
          # SOLVE reached, and substituting the reader's own capability here
          # is precisely the silent re-resolution
          # `t_lock_from_a_v3_host_resolves_on_a_v2_host` exists to forbid.
          target: fields.getOrDefault("target", "")))
    else: discard
  if not sawSchema or result.schema notin
      [SolvedGraphLockSchemaV3, SolvedGraphLockSchemaV2]:
    # A ``…v1`` tag is named specifically: it is not a typo but a lock
    # committed by an older Reprobuild (or, before the writer was brought to
    # v2, printed by ``repro build --print-solved-graph``), and "regenerate"
    # is the whole of the fix. Anything else is a genuinely unknown schema.
    let detail =
      if result.schema == SolvedGraphLockSchemaV1:
        "the superseded MO-1 schema; " & SolvedGraphLockSchemaV3 & " is current"
      else:
        "expected " & SolvedGraphLockSchemaV3 & " (or the still-readable " &
          SolvedGraphLockSchemaV2 & ")"
    raise newException(SolvedGraphLockParseError,
      "unsupported lock schema '" & result.schema & "' (" & detail &
      "); regenerate with `repro lock refresh`")

# ---------------------------------------------------------------------------
# MO-8 — the unified LockedDependencies model: v3 serialize, v3/v2 parse
# ---------------------------------------------------------------------------

proc joinNames(names: seq[string]): string =
  ## ``depends`` / ``tags`` are stored as a comma-joined string because the
  ## pinned ``nim-toml-serialization`` (and this module's inline-table reader)
  ## carries only quoted-string values inside an inline table, not nested
  ## arrays.
  ##
  ## THE SURFACE IS NOT LOSSLESS FOR EVERY POSSIBLE ELEMENT, and the limit is
  ## stated here rather than assumed. ``splitNames`` splits on ``,``, strips
  ## each element, and drops empties, so an element that CONTAINS a comma comes
  ## back as two elements, and an empty / whitespace-only element is dropped
  ## entirely. Both are outside the domain: a ``depends`` entry is a dependency
  ## NAME and a ``tags`` entry is a selection tag, and the CLI surface that
  ## produces tags (``repro sync --tags=a,b``) is itself comma-delimited, so
  ## neither can carry a comma to begin with. If either domain ever widens, the
  ## on-disk surface needs an escape — not a wider reader.
  names.join(",")

proc splitNames(s: string): seq[string] =
  ## Inverse of ``joinNames`` over that domain; see its limits.
  result = @[]
  for raw in s.split(','):
    let v = raw.strip()
    if v.len > 0: result.add(v)

proc lockedDepsFromSolved*(lock: SolvedGraphLock): LockedDependencies =
  ## Lift a ``SolvedGraphLock`` view into the unified model with an empty
  ## ``deps`` set (the solved-graph sub-part only).
  LockedDependencies(
    schema: lock.schema, platform: lock.platform, optimal: lock.optimal,
    inputsDigest: lock.inputsDigest, variants: lock.variants,
    packages: lock.packages, deps: @[])

proc solvedPartOf*(ld: LockedDependencies): SolvedGraphLock =
  ## Project the solved-graph sub-part out of a ``LockedDependencies`` (so the
  ## existing solution<->lock helpers keep working unchanged).
  SolvedGraphLock(
    schema: SolvedGraphLockSchemaV3, platform: ld.platform,
    optimal: ld.optimal, inputsDigest: ld.inputsDigest,
    variants: ld.variants, packages: ld.packages)

proc canonicalSolvedGraph*(ld: LockedDependencies): CanonicalSolvedGraph =
  ## §6.2's canonical solved graph for the unified v2 model, through its
  ## solved-graph sub-part. `deps` adds coordinates and integrity for the
  ## packages MO-11 lifts, but the sub-part is the authoritative record of the
  ## SOLVE and is what every existing consumer (`lockToSolution`,
  ## `solutionToLock`) reads, so the identity follows it rather than a
  ## partially-populated `deps` set.
  canonicalSolvedGraph(solvedPartOf(ld))

proc lockIdentityOf*(ld: LockedDependencies): LockIdentity =
  ## §6.2's key for a committed `…lock.v3` (or v2) document. The lock-file NAME is
  ## not a parameter and cannot become one.
  lockIdentityOf(canonicalSolvedGraph(ld))

proc withProvisioningRealizations*(ld: LockedDependencies;
                                   records: seq[LockedRealization]):
    LockedDependencies =
  ## ``ld`` with its locked provisioning realizations replaced by
  ## ``records``. Every record must have been sealed by
  ## ``sealLockedRealization`` (or read back by the strict reader);
  ## ``serializeLockedDependencies`` refuses one that was not.
  result = ld
  result.provisioning = records

proc lockedProvisioningClaims*(ld: LockedDependencies):
    seq[LockedRealization] =
  ## The lock's provisioning records as CLAIMS, for the provisioning
  ## resolver only (``repro_interface_artifacts/contribution_selection
  ## .resolveProvisioningSelections``). A claim says which contributor the
  ## lock pins; it is not a selection. The resolver checks every claim
  ## against the composed catalogs -- through ``requireCurrentRealization``
  ## (interface and contribution fingerprints), the catalog coordinate and
  ## the declared realization -- and refuses rather than select from one
  ## that does not match. Anything else that wants a record uses
  ## ``lockedRealizationFor``.
  ld.provisioning

proc provisioningRealizationCount*(ld: LockedDependencies): int =
  ## How many provisioning realizations the lock records. A count, not the
  ## records: see ``lockedRealizationFor``.
  ld.provisioning.len

proc withCatalogImportPins*(ld: LockedDependencies;
                            pins: seq[LockedCatalogImport]):
    LockedDependencies =
  ## ``ld`` with its catalog import pins replaced by ``pins`` (M6 D1;
  ## ``repro_lock/catalog_imports``). Validated when serialised.
  result = ld
  result.catalogImports = pins

proc lockedCatalogImportPins*(ld: LockedDependencies):
    seq[LockedCatalogImport] =
  ## The lock's catalog import pins, as read (strictly) or as set.
  ld.catalogImports

proc catalogImportPinCount*(ld: LockedDependencies): int =
  ## How many catalog import pins the lock records.
  ld.catalogImports.len

proc lockedRealizationFor*(ld: LockedDependencies;
                           packageName, hostPlatform, targetPlatform: string;
                           currentInterfaceFingerprint,
                           currentContributionFingerprint: string):
    LockedRealization =
  ## The locked provisioning realization of ``packageName`` on this
  ## host/target pair, returned ONLY if it still matches the current
  ## canonical interface fingerprint and the current contribution
  ## fingerprint. Raises ``StaleLockedRealizationError`` (saying which one
  ## moved) otherwise, and ``LockedRealizationError`` when the lock records
  ## none. See ``repro_lock/provisioning.requireCurrentRealization``.
  requireCurrentRealization(ld.provisioning, packageName, hostPlatform,
    targetPlatform, currentInterfaceFingerprint,
    currentContributionFingerprint)

# ---------------------------------------------------------------------------
# MO-11 — non-VCS coordinates + integrity for solved packages, and the lift of
# the solved package graph into first-class ``LockedDep``s.
#
# A solved package carries a SOURCE PROVENANCE (``LockedPackage.source``):
#   * ``"store"``            — a repro-store-realized artifact. Reprobuild
#     realizes the package into its content-addressed local store; the store
#     ADDRESS is a BLAKE3 digest over the inputs that determine the realized
#     bytes. Grounded in the solved graph, that address is derived from the
#     package's canonical solved identity (name + version + target platform).
#     For a content-addressed store the address IS the content hash, so the
#     ``ckStore.storeHash`` coordinate and the integrity digest are the SAME
#     value — exactly as a git commit id is both the VCS coordinate and the
#     VCS-native integrity.
#   * ``"registry:<name>"``  — a package-registry dependency from registry
#     ``<name>``. Its coordinate is ``ckRegistry{registryName, registryVersion}``
#     and its integrity is the package checksum: a BLAKE3 digest over the
#     canonical registry coordinate (registry + name + version). (MO-12's
#     provider-sourced refresh will swap this recompute body for the
#     provider-supplied artifact checksum; the coordinate/integrity SHAPE and
#     the tamper-detection path are identical.)
#   * anything else (a bare definition name / empty) — the historical MO-1
#     definition identity, which has NO external coordinate to pin honestly and
#     is therefore NOT lifted (it remains recorded only in the ``packages``
#     sub-part). Lifting it would require fabricating a coordinate, which the
#     model forbids.
#
# THE [lock]/packages SUB-PART IS KEPT AS A DERIVED VIEW. The lift ADDS each
# store/registry package to ``deps`` as a first-class ``LockedDep``; the
# ``packages`` sub-part is preserved verbatim so ``lockToSolution`` /
# ``solutionToLock`` (which read the sub-part, not ``deps``) keep reconstructing
# the same ``Solution`` and every existing v2 lock still round-trips byte-for-
# byte. The authoritative per-package locked entry — with coordinates +
# integrity — now lives in ``deps``; ``packages`` is the redundant derived view.
# ---------------------------------------------------------------------------

type
  PackageSourceKind* = enum
    ## How a solved package's ``source`` descriptor resolves.
    pskDefinition   ## bare definition identity (no external coordinate).
    pskStore        ## a repro-store-realized artifact (``ckStore``).
    pskRegistry     ## a package-registry dependency (``ckRegistry``).

  PackageSource* = object
    case kind*: PackageSourceKind
    of pskDefinition, pskStore: discard
    of pskRegistry:
      registryName*: string

proc parsePackageSource*(source: string): PackageSource =
  ## Interpret a ``LockedPackage.source`` descriptor. ``"store"`` -> a
  ## repro-store-realized artifact; ``"registry:<name>"`` -> a registry
  ## dependency from ``<name>``; anything else (a bare definition name, or
  ## empty) -> the historical definition identity (no external coordinate).
  if source == "store":
    PackageSource(kind: pskStore)
  elif source.startsWith("registry:") and source.len > "registry:".len:
    PackageSource(kind: pskRegistry,
      registryName: source["registry:".len .. ^1])
  else:
    PackageSource(kind: pskDefinition)

proc solvedPackageStoreHash*(name, version, platform: string): string =
  ## The content-addressed store hash Reprobuild assigns a store-realized
  ## solved package: the lowercase-hex BLAKE3 digest over the package's
  ## canonical solved identity (name + version + target platform), framed
  ## through the module's NAR-style canonical serialization so no field
  ## concatenation is ambiguous. This is the store ADDRESS — a genuine
  ## recompute over the solved-graph state, not a fabricated constant; changing
  ## any of name / version / platform changes the digest.
  parseMultihash(narStyleTreeMultihash(@[
    (path: "package", content: name),
    (path: "platform", content: platform),
    (path: "version", content: version)])).digest

proc pinnedImageStoreHash*(name, version, platform: string;
                           archive: LockedArchive): string =
  ## The store address of the IMAGE realized for a store-sourced package: its
  ## solved identity, and the digest and kind of the archive the lock pins it
  ## to (both empty when it pins none). Two locks that name one version but
  ## different archives therefore never share an image. The address the lock
  ## itself records, ``solvedPackageStoreHash``, names the version only.
  ## An archive entry that is not a complete pin counts as none, as it does
  ## where the image is realized.
  let pinned = if archive.isPinned: archive else: LockedArchive()
  parseMultihash(narStyleTreeMultihash(@[
    (path: "archive-build", content: pinned.build),
    (path: "archive-sha256", content: pinned.sha256.toLowerAscii()),
    (path: "package", content: name),
    (path: "platform", content: platform),
    (path: "version", content: version)])).digest

proc solvedPackageStoreIntegrity*(name, version, platform: string): string =
  ## The self-describing integrity of a store-realized solved package: the
  ## store hash re-tagged as ``blake3:<hex>``. Address == integrity for a
  ## content-addressed store (mirrors the VCS commit-id case).
  formatMultihash("blake3", solvedPackageStoreHash(name, version, platform))

proc solvedPackageRegistryChecksum*(registryName, name, version: string): string =
  ## The package checksum for a registry-sourced solved package: the
  ## lowercase-hex BLAKE3 digest over its canonical registry coordinate
  ## (registry + name + version). A genuine recompute; tampering any field
  ## changes the digest.
  parseMultihash(narStyleTreeMultihash(@[
    (path: "name", content: name),
    (path: "registry", content: registryName),
    (path: "version", content: version)])).digest

proc solvedPackageRegistryIntegrity*(registryName, name, version: string): string =
  ## The self-describing integrity of a registry-sourced solved package: the
  ## package checksum tagged as ``blake3:<hex>``.
  formatMultihash("blake3",
    solvedPackageRegistryChecksum(registryName, name, version))

proc lockedDepsFromPackages*(packages: seq[LockedPackage];
                             platform: string): seq[LockedDep] =
  ## MO-11 — lift each solved package carrying a STORE or REGISTRY source
  ## provenance into a first-class ``LockedDep`` with non-VCS coordinates + a
  ## self-describing integrity, both produced from the solved-graph state. A
  ## bare definition-identity package (no external source) is NOT lifted — it
  ## has no honest external coordinate — and stays recorded only in the
  ## ``packages`` sub-part. The ``path`` is empty (a solved package is not a
  ## workspace checkout); ``version`` carries the resolved version.
  result = @[]
  for p in packages:
    let src = parsePackageSource(p.source)
    case src.kind
    of pskDefinition:
      discard
    of pskStore:
      let storeHash = solvedPackageStoreHash(p.name, p.version, platform)
      result.add(LockedDep(
        name: p.name, path: "",
        coordinates: Coordinates(kind: ckStore, storeHash: storeHash),
        integrity: formatMultihash("blake3", storeHash),
        version: p.version, visibility: "public", participation: "",
        depends: @[], tags: @[]))
    of pskRegistry:
      result.add(LockedDep(
        name: p.name, path: "",
        coordinates: Coordinates(kind: ckRegistry,
          registryName: src.registryName, registryVersion: p.version),
        integrity: solvedPackageRegistryIntegrity(
          src.registryName, p.name, p.version),
        version: p.version, visibility: "public", participation: "",
        depends: @[], tags: @[]))

proc defaultLockedDepCheckoutPath*(name: string): string =
  ## The checkout location a non-self dependency is given when nothing local
  ## says otherwise: the one-level sibling ``../<name>`` (CLI/develop.md
  ## §"Checkout Placement"), relative to the directory holding the lock.
  ## "" for an empty name, which names nothing that could be placed.
  if name.len == 0: "" else: "../" & name

proc isSelfLockedDep*(d: LockedDep): bool =
  ## Is ``d`` the lock's OWN repository — the consumer the lock describes,
  ## not a dependency of it? The one spelling of that test: on disk the entry
  ## carries ``self = "true"`` (v3) or ``path = "."`` (v2), and both read
  ## into ``path == SelfLockedDepPath`` (see ``LockedDep.path``).
  d.path == SelfLockedDepPath

proc developSetEdgeGaps*(deps: openArray[LockedDep]):
    tuple[notReached, noEntry: seq[string]] =
  ## Where the ``depends`` edges of a lock and its sibling entries disagree.
  ## A develop-set entry (a non-root VCS entry) has to be reached from the
  ## root entry's ``depends``, directly or through other entries' ``depends``;
  ## ``notReached`` names each one that is not. ``noEntry`` names each name an
  ## edge reaches that has no entry of its own.
  ##
  ## A lock whose root entry records no ``depends`` at all says nothing about
  ## its graph (it predates the edges, or has no root entry), so nothing is
  ## reported for it.
  var byName = initTable[string, int]()
  var rootIndex = -1
  for i, d in deps:
    if d.name.len > 0 and d.name notin byName: byName[d.name] = i
    if isSelfLockedDep(d) and rootIndex < 0: rootIndex = i
  if rootIndex < 0 or deps[rootIndex].depends.len == 0: return
  var reached = initTable[string, bool]()
  var pending = deps[rootIndex].depends
  while pending.len > 0:
    let name = pending.pop()
    if name.len == 0 or name in reached: continue
    reached[name] = true
    if name notin byName:
      if name notin result.noEntry: result.noEntry.add(name)
      continue
    for next in deps[byName[name]].depends:
      if next notin reached: pending.add(next)
  for d in deps:
    if isSelfLockedDep(d) or d.coordinates.kind != ckVcs or d.name.len == 0:
      continue
    if d.name notin reached and d.name notin result.notReached:
      result.notReached.add(d.name)

proc validateV3Deps(deps: openArray[LockedDep]) =
  ## Names are the serialized identity, and only one VCS record can describe
  ## the repository holding the lock.
  var names = initTable[string, bool]()
  var hasSelf = false
  for dep in deps:
    if dep.name in names:
      raise newException(SolvedGraphLockParseError,
        "duplicate locked dependency name '" & dep.name & "'")
    names[dep.name] = true
    if isSelfLockedDep(dep):
      if dep.coordinates.kind != ckVcs:
        raise newException(SolvedGraphLockParseError,
          "self dependency '" & dep.name & "' must have VCS coordinates")
      if hasSelf:
        raise newException(SolvedGraphLockParseError,
          "a committed lock may carry only one self dependency")
      hasSelf = true

proc coordKindString(k: CoordKind): string =
  case k
  of ckVcs: "vcs"
  of ckStore: "store"
  of ckRegistry: "registry"
  of ckForeign: "foreign"

proc serializeDepInline(d: LockedDep): string =
  ## One ``{ ... }`` inline table for a ``LockedDep``. Key order is FIXED so
  ## two writes of the same model are byte-identical.
  ##
  ## ``d.path`` is deliberately NOT written: it is where the writing machine
  ## has the dependency checked out, and a lock pins identity only (see
  ## ``SolvedGraphLockSchemaV3``). The self entry is marked instead, with a
  ## quoted value because every value in these inline tables is a quoted
  ## string (``toml_subset.inlineTables`` reads nothing else).
  result = "{ name = \"" & tomlEscape(d.name) & "\""
  if isSelfLockedDep(d):
    result.add(", self = \"true\"")
  result.add(", coord_kind = \"" & coordKindString(d.coordinates.kind) & "\"")
  case d.coordinates.kind
  of ckVcs:
    result.add(", url = \"" & tomlEscape(d.coordinates.url) & "\"")
    result.add(", revision = \"" & tomlEscape(d.coordinates.revision) & "\"")
  of ckStore:
    result.add(", store_hash = \"" & tomlEscape(d.coordinates.storeHash) & "\"")
  of ckRegistry:
    result.add(", reg_name = \"" & tomlEscape(d.coordinates.registryName) & "\"")
    result.add(", reg_version = \"" &
      tomlEscape(d.coordinates.registryVersion) & "\"")
  of ckForeign:
    result.add(", provisioner = \"" & tomlEscape(d.coordinates.provisioner) & "\"")
    result.add(", foreign_coords = \"" & tomlEscape(d.coordinates.foreignCoordinates) & "\"")
  result.add(", integrity = \"" & tomlEscape(d.integrity) & "\"")
  result.add(", version = \"" & tomlEscape(d.version) & "\"")
  result.add(", visibility = \"" & tomlEscape(d.visibility) & "\"")
  result.add(", participation = \"" & tomlEscape(d.participation) & "\"")
  result.add(", depends = \"" & tomlEscape(joinNames(d.depends)) & "\"")
  result.add(", tags = \"" & tomlEscape(joinNames(d.tags)) & "\"")
  # Written only when pinned, and last, so an entry without one -- every
  # entry in every lock written before archive pins existed -- re-serializes
  # byte-identically.
  if d.archive.isPinned:
    result.add(", archive_url = \"" & tomlEscape(d.archive.url) & "\"")
    result.add(", archive_sha256 = \"" & tomlEscape(d.archive.sha256) & "\"")
    result.add(", archive_type = \"" & tomlEscape(d.archive.archiveType) &
      "\"")
    result.add(", archive_build = \"" & tomlEscape(d.archive.build) & "\"")
  # Written only when set, and last, for the same reason as the archive pin.
  if d.catalog.len > 0:
    result.add(", catalog = \"" & tomlEscape(d.catalog) & "\"")
  result.add(" }")

const SelfDepSeparatorComment* =
  "# The entry above is this repository itself; its revision changes on " &
  "every landing,\n  # so it is kept apart from the pins below and a merge " &
  "that moves one of them never touches it."

proc serializeDepsStatement(sorted: openArray[LockedDep]): string =
  ## The ``deps`` statement: one record per physical line, the lock's OWN
  ## entry first and set apart from the pins by a comment line.
  ##
  ## Why: the self entry's revision is rewritten by every landing. When the
  ## whole array sat on one line, every landing touched the line that also
  ## carried every pin, so any two branches that changed that line -- one
  ## moving a pin, one just landing -- conflicted, and git cannot merge a
  ## single line by parts. With one record per line, a pin change touches only its own
  ## line; the comment line is an unchanged line between the self record and
  ## the first pin, so git does not treat their edits as adjacent. The
  ## reader accepts this layout (``tomlStatements``: comments and newlines
  ## inside an array are part of the statement).
  ## ``sorted`` is sorted by name; the self entry is moved first.
  if sorted.len == 0: return "deps = []"
  var records: seq[string]
  var selfCount = 0
  for d in sorted:
    if isSelfLockedDep(d):
      records.add("  " & serializeDepInline(d) & ",")
      inc selfCount
  if selfCount > 0 and selfCount < sorted.len:
    records.add("  " & SelfDepSeparatorComment)
  var pins: seq[string]
  for d in sorted:
    if not isSelfLockedDep(d): pins.add("  " & serializeDepInline(d))
  # A comma after every record but the last, so a pin appended or removed at
  # the end changes two lines at most.
  if selfCount > 0 and pins.len == 0:
    records[^1].removeSuffix(',')
  for i, r in pins:
    records.add(if i < pins.high: r & "," else: r)
  "deps = [\n" & records.join("\n") & "\n]"

proc serializeLockedDependencies*(ld: LockedDependencies): string =
  ## Render the unified model to canonical ``reprobuild.solved-graph-lock.v3``
  ## TOML. The solved-graph payload is preserved verbatim as a sub-part;
  ## the ``deps`` set (sorted by unique name) carries each dependency's
  ## coordinates + self-describing integrity, and no checkout path.
  ## Deterministic: a write -> read -> write
  ## round-trip is byte-identical.
  validateV3Deps(ld.deps)
  # A self record can describe a project that has never been published. An
  # external VCS dependency, however, must be fetchable from the committed
  # coordinates; serializing an empty URL would publish an unusable pin.
  for dep in ld.deps:
    if dep.coordinates.kind == ckVcs and not isSelfLockedDep(dep) and
        dep.coordinates.url.strip().len == 0:
      raise newException(SolvedGraphLockParseError,
        "refusing to write VCS dependency '" & dep.name &
        "' with an empty fetch url")
  result = newStringOfCap(1024)
  result.add("schema = \"" & tomlEscape(SolvedGraphLockSchemaV3) & "\"\n\n")
  result.add("[lock]\n")
  result.add("platform = \"" & tomlEscape(ld.platform) & "\"\n")
  result.add("optimal = " & (if ld.optimal: "true" else: "false") & "\n")
  result.add("inputs_digest = \"" & tomlEscape(ld.inputsDigest) & "\"\n")
  # variants — inline-table array (solved-graph sub-part).
  result.add("variants = [")
  for i, v in ld.variants:
    if i > 0: result.add(", ")
    result.add("{ name = \"" & tomlEscape(v.name) & "\", value = \"" &
               tomlEscape(v.value) & "\" }")
  result.add("]\n")
  # packages — inline-table array (solved-graph sub-part).
  result.add("packages = [")
  for i, p in ld.packages:
    if i > 0: result.add(", ")
    result.add("{ name = \"" & tomlEscape(p.name) & "\", version = \"" &
               tomlEscape(p.version) & "\", source = \"" &
               tomlEscape(p.source) & "\", selection = \"" &
               $p.selection & "\"")
    # PMC-4: emitted ONLY when the instance resolved against a declared
    # floor. Every lock in the tree today has none, so every one of them
    # re-serializes byte-identically — the same discipline PMC-2 applied to
    # `cpu_level` and PMC-3 to `cpu_features`, for the same reason.
    if p.target.len > 0:
      result.add(", target = \"" & tomlEscape(p.target) & "\"")
    result.add(" }")
  result.add("]\n")
  # deps — the MO-8 unified set (coordinates + integrity per dependency).
  var sorted = ld.deps
  sorted.sort(proc(a, b: LockedDep): int =
    cmp(a.name, b.name))
  result.add(serializeDepsStatement(sorted))
  result.add("\n")
  # provisioning — M7 D2's locked realizations. Emitted ONLY when there is
  # one, so a lock without them is byte-identical to what this writer
  # produced before they existed. Raises ``LockedRealizationError`` on a
  # record that was not sealed by the lock writer, is malformed, or shares
  # a (package, host, target) key with another.
  if ld.provisioning.len > 0:
    result.add(ProvisioningLockKey & " = " &
      serializeProvisioningRealizations(ld.provisioning) & "\n")
  # catalog_imports -- M6 D1's import pins. Emitted ONLY when there is one,
  # for the same reason. Raises ``LockedCatalogImportError`` on a malformed
  # pin, or on two pins for one repo or one remote.
  if ld.catalogImports.len > 0:
    result.add(CatalogImportsLockKey & " = " &
      serializeCatalogImports(ld.catalogImports) & "\n")
  # TC-9b: the certificate-policy snapshot, last and verbatim. Absent from
  # every lock that enacts no policy, so those re-serialize byte-identically.
  if ld.certificatePolicySection.len > 0:
    result.add("\n")
    result.add(ld.certificatePolicySection)
    if not ld.certificatePolicySection.endsWith("\n"):
      result.add("\n")

proc serializeSolvedGraphLock*(lock: SolvedGraphLock): string =
  ## Render a ``SolvedGraphLock`` to a canonical committed-lock document.
  ##
  ## This is ``serializeLockedDependencies`` over the solved-graph sub-part with
  ## an empty ``deps`` set — DELEGATION, not duplication, and deliberately so.
  ## A second hand-written body is how this writer drifted onto the ``…v1``
  ## schema tag while the reader moved to ``…v2``, which left
  ## ``parseSolvedGraphLock`` rejecting its own writer's output and
  ## ``repro build --print-solved-graph`` printing a document that looked like a
  ## lock file and could not be loaded as one. With one body there is one byte
  ## format, so the two writers cannot disagree again.
  ##
  ## The empty ``deps`` set is the honest rendering: a ``SolvedGraphLock`` is
  ## the solved-graph sub-part and carries no per-dependency coordinates. A
  ## caller that HAS coordinates (``repro lock refresh``) assembles a
  ## ``LockedDependencies`` and calls ``serializeLockedDependencies`` directly.
  ##
  ## Deterministic: key order is fixed and the arrays are pre-sorted by
  ## ``solutionToLock``, so two solves of the same graph produce byte-identical
  ## output. Round-trips through ``parseSolvedGraphLock`` and
  ## ``parseLockedDependencies``
  ## (``tests/t_lock_writer_output_reads_back.nim``).
  serializeLockedDependencies(lockedDepsFromSolved(lock))

const ProvisioningRepairAdvice =
  "the lock writer never produces this, and `repro lock refresh` carries " &
  "the provisioning array forward rather than regenerating it (it refuses " &
  "to replace a lock whose array it cannot read); restore the " &
  "`provisioning` line from version control, or remove it deliberately"
  ## The repair a malformed ``provisioning`` array calls for. NOT "regenerate
  ## with ``repro lock refresh``": a refresh re-solves the package graph and
  ## cannot re-derive a locked provisioning selection, so it carries the
  ## array forward (``withProvisioningCarriedForward``) and refuses one it
  ## cannot read rather than dropping it.

const CatalogImportsRepairAdvice* =
  "catalog import pins are written only by `repro lock refresh " &
  "--provisioning`, and a plain refresh carries them forward rather than " &
  "re-resolving them; restore the `catalog_imports` line from version " &
  "control, or re-pin deliberately with `repro lock refresh --provisioning`"
  ## The repair a malformed ``catalog_imports`` array calls for (M6 D1).

proc parseLockedDependencies*(content: string): LockedDependencies =
  ## Parse a committed lock into the unified model. Accepts the v3 and v2
  ## schemas; a v1-tagged (or any other) lock is rejected LOUDLY by
  ## ``parseSolvedGraphLock`` (raises ``SolvedGraphLockParseError`` —
  ## regenerate with ``repro lock refresh``). The solved-graph keys reuse
  ## ``parseSolvedGraphLock``'s grammar; the ``deps`` array is the MO-8
  ## addition.
  ##
  ## No checkout location is read from the document. Each dep's in-memory
  ## ``path`` is set as ``LockedDep.path`` describes — ``.`` for the self
  ## entry, ``defaultLockedDepCheckoutPath`` for any other VCS entry, "" for
  ## a non-VCS one — and a v2 record's ``path`` value is consulted only to
  ## recognize the self entry. A caller that knows which directory the lock
  ## belongs to refines the default with ``repro_cli_support``'s
  ## ``localizeLockedDeps``.
  let solved = parseSolvedGraphLock(content)  # validates schema + solved part
  result = lockedDepsFromSolved(solved)
  let split = splitCertificatePolicySection(content)
  result.certificatePolicySection = split.policySection
  # Pull the ``deps`` array (empty when the lock carries no deps), and
  # M7 D2's ``provisioning`` array (absent from every lock written before it),
  # and M6 D1's ``catalog_imports`` array (likewise) -- all from the lock
  # part; the certificate-policy section after it is carried verbatim.
  var sawProvisioning = false
  var sawCatalogImports = false
  for stmt in lockStatementsOf(split.lockPart):
    let line = stmt.text
    if line.startsWith("["):
      continue
    let eq = line.find('=')
    if eq <= 0:
      # A ``provisioning`` line cut before its ``=`` is a truncated record
      # array, not a line to skip: skipping it would read a lock that
      # selected a contributor as one that selected none.
      if line.startsWith(ProvisioningLockKey):
        raise newException(SolvedGraphLockParseError,
          "lock has a truncated `" & ProvisioningLockKey & "` line; " &
          ProvisioningRepairAdvice)
      if line.startsWith(CatalogImportsLockKey):
        raise newException(SolvedGraphLockParseError,
          "lock has a truncated `" & CatalogImportsLockKey & "` line; " &
          CatalogImportsRepairAdvice)
      continue
    let key = line[0 ..< eq].strip()
    if key == CatalogImportsLockKey:
      if sawCatalogImports:
        raise newException(SolvedGraphLockParseError,
          "lock carries the `" & CatalogImportsLockKey & "` key twice; " &
          CatalogImportsRepairAdvice)
      sawCatalogImports = true
      try:
        result.catalogImports = parseCatalogImports(line[eq + 1 .. ^1])
      except LockedCatalogImportError as err:
        raise newException(SolvedGraphLockParseError,
          "lock " & err.msg & "; " & CatalogImportsRepairAdvice)
      continue
    if key == ProvisioningLockKey:
      if sawProvisioning:
        raise newException(SolvedGraphLockParseError,
          "lock carries the `" & ProvisioningLockKey & "` key twice; " &
          ProvisioningRepairAdvice)
      sawProvisioning = true
      try:
        result.provisioning = parseProvisioningRealizations(
          line[eq + 1 .. ^1])
      except LockedRealizationError as err:
        raise newException(SolvedGraphLockParseError,
          "lock " & err.msg & "; " & ProvisioningRepairAdvice)
      continue
    if key != "deps": continue
    let rhs = line[eq + 1 .. ^1].strip()
    for f in inlineTables(rhs):
      let kindRaw = f.getOrDefault("coord_kind", "vcs")
      var coords: Coordinates
      case kindRaw
      of "store":
        coords = Coordinates(kind: ckStore,
          storeHash: f.getOrDefault("store_hash", ""))
      of "registry":
        coords = Coordinates(kind: ckRegistry,
          registryName: f.getOrDefault("reg_name", ""),
          registryVersion: f.getOrDefault("reg_version", ""))
      of "foreign":
        coords = Coordinates(kind: ckForeign,
          provisioner: f.getOrDefault("provisioner", ""),
          foreignCoordinates: f.getOrDefault("foreign_coords", ""))
      else:
        coords = Coordinates(kind: ckVcs,
          # A `ref` an older writer recorded is not read: see
          # ``SolvedGraphLockSchemaV3``.
          url: f.getOrDefault("url", ""),
          revision: f.getOrDefault("revision", ""))
      let name = f.getOrDefault("name", "")
      # The self entry: v3 marks it; v2 spelled it as the path `.` — or left
      # the path empty, which v2 consumers read as the root too — and only a
      # VCS entry can be a repository's own record. No other v2 path value
      # means anything here (see the module's on-disk format notes).
      let isSelf =
        if solved.schema == SolvedGraphLockSchemaV2:
          let recorded = f.getOrDefault("path", "")
          coords.kind == ckVcs and
            (recorded.len == 0 or recorded == SelfLockedDepPath)
        else:
          f.getOrDefault("self", "") == "true"
      let localPath =
        if isSelf: SelfLockedDepPath
        elif coords.kind == ckVcs: defaultLockedDepCheckoutPath(name)
        else: ""
      result.deps.add(LockedDep(
        name: name,
        path: localPath,
        coordinates: coords,
        integrity: f.getOrDefault("integrity", ""),
        version: f.getOrDefault("version", ""),
        visibility: f.getOrDefault("visibility", ""),
        participation: f.getOrDefault("participation", ""),
        depends: splitNames(f.getOrDefault("depends", "")),
        tags: splitNames(f.getOrDefault("tags", "")),
        archive: LockedArchive(
          url: f.getOrDefault("archive_url", ""),
          sha256: f.getOrDefault("archive_sha256", ""),
          archiveType: f.getOrDefault("archive_type", ""),
          build: f.getOrDefault("archive_build", "")),
        catalog: f.getOrDefault("catalog", "")))
  if solved.schema == SolvedGraphLockSchemaV3:
    validateV3Deps(result.deps)

proc decodedKeyText(keyPart: string): string =
  ## ``keyPart`` with TOML's ``\uXXXX`` / ``\UXXXXXXXX`` escapes -- and TOML
  ## 1.1's ``\xHH`` -- of ASCII code points decoded, so
  ## ``"provisioning"`` and ``"\x70rovisioning"`` read as the key they
  ## spell. Everything else is kept byte for byte.
  var i = 0
  while i < keyPart.len:
    if keyPart[i] == '\\' and i + 1 < keyPart.len and
        keyPart[i + 1] in {'u', 'U', 'x'}:
      let digits =
        case keyPart[i + 1]
        of 'u': 4
        of 'U': 8
        else: 2
      if i + 2 + digits <= keyPart.len:
        try:
          let code = parseHexInt(keyPart[i + 2 ..< i + 2 + digits])
          if code >= 0 and code < 128:
            result.add(char(code))
            i += 2 + digits
            continue
        except ValueError:
          discard
    result.add(keyPart[i])
    inc i

proc lockLineKeyText*(line: string): string =
  ## The KEY text of a (stripped, non-comment) lock line, as the key-spelling
  ## guards inspect it, with TOML escapes of ASCII code points decoded
  ## (``decodedKeyText``).
  ##
  ## A table header, or a line without ``=``, is key text as a whole.
  ## Otherwise the key text is EVERY key the line spells, one per line of
  ## the result: the text before the first ``=``, and, inside an inline
  ## table, the text from each ``{`` or ``,`` to the next ``=`` -- so
  ## ``x = { catalog_imports = [...] }`` and ``catalog = { imports = [...] }``
  ## are seen for what TOML makes of them (``x.catalog_imports``,
  ## ``catalog.imports``) and not as the keys ``x`` and ``catalog``. Quoted
  ## strings are scanned as units, so an ``=``, ``,`` or ``#`` inside a
  ## quoted key neither splits nor ends it, and a quoted VALUE is never key
  ## text (a dependency named after a lock key is not a match). A ``#``
  ## outside a string ends the line. A key still open at the end of the
  ## line (an unterminated quote, say) is key text too.
  if line.startsWith("[") or line.find('=') < 0:
    return decodedKeyText(line)
  var keys = ""
  var current = ""
  var inKey = true
  var i = 0
  while i < line.len:
    let ch = line[i]
    if ch == '"' or ch == '\'':
      var j = i + 1
      while j < line.len and line[j] != ch:
        if ch == '"' and line[j] == '\\' and j + 1 < line.len:
          j += 2
        else:
          inc j
      if inKey:
        current.add(line[i ..< min(j + 1, line.len)])
      i = j + 1
      continue
    case ch
    of '#':
      break
    of '=':
      if inKey:
        keys.add(current & "\n")
        current = ""
        inKey = false
    of '{', ',':
      inKey = true
      current = ""
    of '}', ']':
      inKey = false
      current = ""
    else:
      if inKey:
        current.add(ch)
    inc i
  if inKey and current.strip().len > 0:
    keys.add(current & "\n")
  decodedKeyText(keys)

proc readsProvisioningLine*(line: string): bool =
  ## The ONE form ``parseLockedDependencies`` reads records from:
  ## a (stripped) non-header line whose key, before its first ``=``, is
  ## exactly ``provisioning``.
  if line.startsWith("[") or line.startsWith("#"):
    return false
  let eq = line.find('=')
  eq > 0 and line[0 ..< eq].strip() == ProvisioningLockKey

proc namesProvisioningKey*(line: string): bool =
  ## Whether the KEY part of a (stripped, non-comment) line -- the whole of a
  ## header line, else the text before its first ``=`` -- names
  ## ``provisioning`` in any spelling: bare, quoted, escaped (``\u``, ``\U``
  ## and TOML 1.1's ``\x``), dotted, as a table or array-of-tables header,
  ## or behind bytes TOML does not treat as
  ## whitespace (a BOM, a no-break space) -- and in ANY ASCII letter case.
  ## TOML keys are case-sensitive, so ``Provisioning = [...]`` is another
  ## key that every reader skips; but a lock that spells it so meant to pin,
  ## and skipping it would build unpinned. (The lock's own keys are a fixed
  ## lower-case set; package names are values, never keys.) Values are not
  ## inspected, so a dependency that merely mentions the word is not a
  ## match -- and neither is a member of another key's inline table
  ## (``x = { provisioning = 1 }``), which M7's own end-to-end case pins as
  ## "not the provisioning key".
  let eq = line.find('=')
  let keyPart =
    if line.startsWith("[") or eq < 0: line
    else: line[0 ..< eq]
  ProvisioningLockKey in decodedKeyText(keyPart).toLowerAscii()

proc lockDeclaresProvisioning*(text: string): bool =
  ## True when ``text`` has a line that names the ``provisioning`` key in ANY
  ## spelling (see ``namesProvisioningKey``), including the writer's own.
  for rawLine in text.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    if namesProvisioningKey(line):
      return true
  false

proc lockHasUnreadProvisioningSpelling*(text: string): bool =
  ## True when ``text`` names the ``provisioning`` key on some line OTHER
  ## than the one form the strict reader reads (``readsProvisioningLine``).
  ## The strict reader silently skips every other spelling -- quoted,
  ## escaped, dotted, table headers -- (measured), so records written that
  ## way would be dropped: alone they read as "no record", and beside a
  ## read line (say, one holding only another platform's records) the
  ## host's records vanish while the lock still parses. Either way the CLI
  ## build path refuses instead of building unpinned, and a refresh refuses
  ## to replace the lock (``withProvisioningCarriedForward``) rather than
  ## drop them.
  for rawLine in text.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    if readsProvisioningLine(line):
      continue
    if namesProvisioningKey(line):
      return true
  false

proc readsCatalogImportsLine*(line: string): bool =
  ## The ONE form ``parseLockedDependencies`` reads catalog import pins from
  ## (M6 D1): a stripped non-header line whose key, before its first ``=``,
  ## is exactly ``catalog_imports``.
  if line.startsWith("[") or line.startsWith("#"):
    return false
  let eq = line.find('=')
  eq > 0 and line[0 ..< eq].strip() == CatalogImportsLockKey

proc namesCatalogImportsKey*(line: string): bool =
  ## Whether the KEY text of a (stripped, non-comment) line
  ## (``lockLineKeyText``: every key the line spells, inline-table keys
  ## included, escapes decoded) names ``catalog_imports`` in any spelling --
  ## the ``namesProvisioningKey`` rule, widened further for a two-word key:
  ## everything but ASCII letters and digits is ignored, in any letter case,
  ## so ``Catalog-Imports``, ``catalogImports``, ``catalog.imports``,
  ## ``"catalog imports"``, ``[catalog.imports]`` and
  ## ``catalog = { imports = [...] }`` match too, as does a key with a
  ## zero-width or full-width separator, raw or escaped (an escape of a
  ## non-ASCII code point, which ``decodedKeyText`` keeps as text, is
  ## dropped here like any other separator). A lock that spells the key in a
  ## way the reader skips meant to pin, and a false refusal is the safe side
  ## -- which is also why this guard, unlike ``namesProvisioningKey``, looks
  ## inside inline tables: no lock has ever carried a member of that name.
  let text = lockLineKeyText(line)
  var folded = ""
  var i = 0
  while i < text.len:
    let ch = text[i]
    if ch == '\\' and i + 1 < text.len and text[i + 1] in {'u', 'U', 'x'}:
      let digits =
        case text[i + 1]
        of 'u': 4
        of 'U': 8
        else: 2
      var n = 0
      while n < digits and i + 2 + n < text.len and
          text[i + 2 + n] in HexDigits:
        inc n
      if n == digits:
        i += 2 + digits
        continue
    let lower = toLowerAscii(ch)
    if lower in {'a'..'z', '0'..'9'}:
      folded.add(lower)
    inc i
  "catalogimports" in folded

proc lockDeclaresCatalogImports*(text: string): bool =
  ## True when ``text`` has a line that names ``catalog_imports`` in ANY
  ## spelling, including the writer's own.
  for rawLine in text.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    if namesCatalogImportsKey(line):
      return true
  false

proc lockHasUnreadCatalogImportsSpelling*(text: string): bool =
  ## True when ``text`` names ``catalog_imports`` on some line OTHER than the
  ## one form the strict reader reads.
  for rawLine in text.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#"):
      continue
    if readsCatalogImportsLine(line):
      continue
    if namesCatalogImportsKey(line):
      return true
  false

proc documentCarriesCatalogImports(content: string): bool =
  ## Whether a committed lock document carries the writer's
  ## ``catalog_imports`` line. A line cut before its ``=`` is not looked for
  ## here: it names the key in a form the reader does not read, which
  ## ``lockHasUnreadCatalogImportsSpelling`` refuses first.
  for rawLine in content.splitLines():
    if readsCatalogImportsLine(rawLine.strip()):
      return true
  false

proc documentCarriesProvisioning(content: string): bool =
  ## Whether a committed lock document spells a ``provisioning`` key at all
  ## -- including one cut before its ``=`` -- by the line rules
  ## ``parseLockedDependencies`` applies.
  for rawLine in content.splitLines():
    let line = rawLine.strip()
    if line.len == 0 or line.startsWith("#") or line.startsWith("["):
      continue
    let eq = line.find('=')
    if eq <= 0:
      if line.startsWith(ProvisioningLockKey): return true
    elif line[0 ..< eq].strip() == ProvisioningLockKey:
      return true
  false

proc withProvisioningCarriedForward*(fresh: LockedDependencies;
                                     incumbentDocument: string):
    LockedDependencies =
  ## ``fresh`` -- a lock just produced by a SOLVE, which knows nothing about
  ## provisioning -- carrying the locked provisioning realizations of the
  ## incumbent committed lock document UNCHANGED. The two doors that write
  ## the committed lock (``repro lock refresh`` and ``repro lock solve
  ## --write``, ``repro_lock_gen``) call this, so a refresh never silently
  ## turns a pinned contributor into "no lock, choose again".
  ##
  ## Carrying a record forward unchanged is safe: a record is handed back
  ## only by ``lockedRealizationFor`` against the CURRENT interface and
  ## contribution fingerprints, so a record the new solve made stale refuses
  ## on read instead of being used. Re-selecting a contributor is M7
  ## deliverables 3 and 5, not a side effect of re-solving versions.
  ##
  ## An incumbent without a ``provisioning`` key contributes nothing (and
  ## may be any document at all, as before). An incumbent WITH one must
  ## parse; otherwise this raises ``SolvedGraphLockParseError`` and the
  ## caller must not replace the committed lock.
  result = fresh
  if lockHasUnreadProvisioningSpelling(incumbentDocument):
    # Records under a key spelling the strict reader skips (quoted, escaped,
    # dotted, a table header, another letter case) are invisible to it:
    # rewriting the lock would drop them without a word, and the next build
    # would run unpinned.
    var spelled = ""
    for rawLine in incumbentDocument.splitLines():
      let line = rawLine.strip()
      if line.len > 0 and not line.startsWith("#") and
          not readsProvisioningLine(line) and namesProvisioningKey(line):
        spelled = line
        break
    raise newException(SolvedGraphLockParseError,
      "refusing to replace the committed lock: it names `" &
      ProvisioningLockKey & "` in a form the lock reader does not read " &
      "(only the writer's `" & ProvisioningLockKey & " = [...]` line is " &
      "read): " & (if spelled.len > 80: spelled[0 ..< 80] & "..." else: spelled).escape() &
      "; a refresh carries locked provisioning realizations forward -- it " &
      "never drops one silently. Restore the writer's line from version " &
      "control, or remove the line deliberately.")
  if lockHasUnreadCatalogImportsSpelling(incumbentDocument):
    # M6 D1: the same rule for catalog import pins. Dropping them would make
    # the next build refuse for want of a pin -- safe -- but a refresh that
    # silently un-pins a catalog is still a refresh that re-selected.
    raise newException(SolvedGraphLockParseError,
      "refusing to replace the committed lock: it names `" &
      CatalogImportsLockKey & "` in a form the lock reader does not read " &
      "(only the writer's `" & CatalogImportsLockKey & " = [...]` line is " &
      "read); a refresh carries catalog import pins forward -- it never " &
      "drops one silently. " & CatalogImportsRepairAdvice & ".")
  let carriesProvisioning = documentCarriesProvisioning(incumbentDocument)
  let carriesCatalogImports = documentCarriesCatalogImports(incumbentDocument)
  if not carriesProvisioning and not carriesCatalogImports:
    return
  var incumbent: LockedDependencies
  try:
    incumbent = parseLockedDependencies(incumbentDocument)
  except CatchableError as err:
    if carriesProvisioning:
      raise newException(SolvedGraphLockParseError,
        "refusing to replace the committed lock: it carries a `" &
        ProvisioningLockKey & "` array that cannot be read, and a refresh " &
        "carries locked provisioning realizations forward -- it never drops " &
        "one silently (" & err.msg & ")")
    raise newException(SolvedGraphLockParseError,
      "refusing to replace the committed lock: it carries a `" &
      CatalogImportsLockKey & "` array that cannot be read, and a refresh " &
      "carries catalog import pins forward -- it never drops one silently (" &
      err.msg & ")")
  result.provisioning = incumbent.provisioning
  # M6 D1: catalog import pins are carried forward unchanged too. A plain
  # refresh never re-resolves a moving reference; only ``repro lock refresh
  # --provisioning`` re-pins.
  result.catalogImports = incumbent.catalogImports
