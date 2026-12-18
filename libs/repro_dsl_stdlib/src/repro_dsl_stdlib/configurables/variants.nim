## Spec-Implementation M1 — Solver-participating Configurables (variants).
##
## A *variant* is an ordinary ``Configurable[T]`` whose underlying
## ``ConfigurableNode`` carries the ``solverParticipating`` tag. See
## ``Configurable-System.md`` §"Solver-Participating Configurables
## (Variants)" for the design rationale and §"Why Not a Parallel
## Primitive" for the explicit choice not to introduce a separate type.
##
## M1 lifts the **declaration surface** (``variant: T = default`` and
## the ``@variant`` doc directive), the **runtime data-model tag**
## (``solverParticipating`` on the node), the **``.value`` accessor**
## (returns ``T`` once the surrounding ``evalConfig`` has finalized;
## raises ``EVariantNotResolved`` before that), and the **CLI hook**
## (``--variant name=value`` registers a ``prSet`` contribution before
## evaluation begins). NO solver integration yet — variants resolve at
## ``evalConfig`` finalize time using the same priority lattice
## (``prDefault < prSet < prOverride < prForce``) as every other
## ``Configurable[T]``.
##
## The variant identity store is a thread-local ``ConfigContext`` that
## the ``package`` macro opens lazily on the first variant declaration
## and finalizes once the ``config:`` block completes. The
## ``.value`` accessor consults the context's state; reading before
## finalize raises the structured ``EVariantNotResolved`` error rather
## than returning the default value silently.

import std/[algorithm, options, os, sets, strutils, tables]

import ./types
import ./context
import ./api
import ./develop_sources

export develop_sources.EDevelopVersionUnknown
export develop_sources.EDevelopVariantsMalformed

# Spec-Implementation M2d: ``finalizeVariants()`` now drives the
# Spack-shaped unified solver. We import the solver library here rather
# than from a higher level so the ``.value`` accessor's resolution path
# stays self-contained — the same module that owns the variant context
# also owns the solver call. The data-only inputs (``VariantDecl``,
# ``PackageDecl``, ``DependencyDecl``, ``ConditionalGate``) live in the
# solver library, so importing it is a leaf-side dependency from this
# module's perspective.
import repro_solver/variant_encoder
import repro_solver/version_encoder
import repro_solver/version_constraints
import repro_solver/solver_api
# Named-Lock-Files NLF-M3: the committed lock's answer reaches this process as
# pins (``repro_solver/lock_pins``). The module is std-only, so consuming it
# adds nothing to the provider's dependency closure.
import repro_solver/lock_pins

export lock_pins.ELockConflict

# ---------------------------------------------------------------------------
# Process-wide ambient variant context
# ---------------------------------------------------------------------------
#
# The DSL's existing Configurable surface lives inside an explicit
# ``evalConfig:`` block. Variants declared via the ``package`` macro's
# ``config:`` section need to be reachable from the package's ``uses:``
# / ``build:`` blocks at module load time, without requiring authors
# to wrap the package in an ``evalConfig:``. We therefore maintain a
# thread-local *ambient* variant context that is auto-created on the
# first variant declaration and is explicitly finalised by the
# ``package`` macro's emitted code once the ``config:`` block ends.

type
  VariantCliContribution* = object
    name*: string
    value*: string

const VariantEnvVar* = "REPRO_VARIANTS"
  ## Environment variable carrying ``name=value`` pairs (comma-
  ## separated) propagated from the CLI's ``--variant`` flag into the
  ## provider / build process. Format mirrors typical key/value env
  ## conventions; values may contain ``=`` after the first separator.
  ## Empty pairs are skipped.

var ambientVariantContext {.threadvar.}: ConfigContext
var pendingCliOverrides {.threadvar.}: seq[VariantCliContribution]
var loadedEnvOverrides {.threadvar.}: bool

type
  EPackageNotResolved* = object of ConfigurableError
    ## Spec-Implementation M2d: raised when ``chosenVersion(name)`` is
    ## called before ``finalizeVariants()`` has run OR when the named
    ## package is not in the solver's solved set. The message names the
    ## missing package and the lifecycle phase so authors can locate
    ## the call-site error.

  SolverDeclarationSite* = enum
    ## Where a solver-bound dependency edge was DECLARED, relative to the
    ## recipe this process evaluates. Carried so a lock-conflict diagnostic can
    ## say whether the declaring package is the project's own or a cross-repo
    ## producer's (`Locking-And-Solver.md` §"Targeted re-pin": "When the
    ## declaring package is not one of the consuming project's own — a
    ## cross-repo producer reached through `uses:` — the diagnostic says so").
    ##
    ## WHY THIS SIGNAL. The `package` macro knows, at the registration site,
    ## two facts nothing later in the process can recover: whether the
    ## registering module is the recipe being built (`isMainModule` in a
    ## provider compile, which names the recipe as its main module; in an
    ## interface compile, whose main module is a generated runner importing
    ## the recipe, whether the file lies under `-d:reproConsumerRoot`), and
    ## whether the module is a project recipe (`repro.nim` / `reprobuild.nim`)
    ## or a library module (a bundled stdlib package such as
    ## `repro_dsl_stdlib/packages/sh.nim`). A sibling producer's recipe that
    ## reaches this process is imported and lives in another checkout, so it
    ## is not the recipe being built, and it is a project recipe, so it is not
    ## a library module. `registerEnactedCertificatePolicy` draws the same
    ## main-module line for the same reason ("a recipe imported from a sibling
    ## is not the main module, so a sibling's own policy never reaches this
    ## repository's lock").
    ##
    ## Alternatives rejected: a develop-override lookup for the parent names
    ## develop siblings only, keyed by REPO name (`codetracer-trace-format-nim`)
    ## where the registry holds PACKAGE names (`codetracer_trace_format_nim`),
    ## and misses lock-pinned producers entirely; comparing paths against the
    ## lock's directory breaks under `--lock <file>` and under recipe-relative
    ## provider compiles, whose recorded source sites are relative.
    sdsUnknown
      ## A registration that did not come from the `package` macro (unit
      ## tests, stdlib helpers registering on a package's behalf). No claim is
      ## made about it.
    sdsRootRecipe
      ## Declared by the recipe this process evaluates.
    sdsSiblingRecipe
      ## Declared by ANOTHER project's recipe imported into this one — a
      ## cross-repo producer.
    sdsLibraryModule
      ## Declared by an imported library module that is not a project recipe.

  SolverPackageInput* = object
    ## Spec-Implementation M2d: one dependency record the package macro
    ## hands to the solver. ``parentPackage`` is the package whose
    ## ``uses:`` listed the dependency; ``depPackage`` is the
    ## depended-on package selector (e.g. ``"nim"``); ``rng`` is the
    ## raw semver-range string (e.g. ``">=2.2 <3.0"``);
    ## ``gateVariant``/``gateValue`` carry an optional variant gate so
    ## variant-conditioned arms only contribute when the variant
    ## resolves to ``gateValue``.
    parentPackage*: string
    depPackage*: string
    rng*: string
    gateVariant*: string
    gateValue*: string
    depKind*: string
      ## Named-Lock-Files NLF-M7 (§4.6) — which of the three approved
      ## dependency lists this edge was written in: ``"target"``
      ## (``uses:`` / ``buildDeps:``), ``"native"`` (``nativeBuildDeps:``) or
      ## ``"runtime"`` (``runtimeDeps:``).
      ##
      ## §4.6's rule is that "``nativeBuildDeps:`` resolves under the
      ## ``hostTools`` lock file; ``buildDeps:`` and ``runtimeDeps:`` resolve
      ## under the consuming artifact's lock file", and this is the field that
      ## carries the fact far enough to act on. Before NLF-M7 the `package`
      ## macro registered ONLY the ``uses:``/``buildDeps:`` list, so the
      ## BUILD-platform half of the split never reached the solver at all.
      ##
      ## Empty is read as ``"target"`` so a record built by hand keeps its
      ## former meaning.
    declarationSite*: SolverDeclarationSite
      ## Which recipe declared this edge (see ``SolverDeclarationSite``).
      ## Diagnostics only: it never reaches the solver inputs, so it moves no
      ## rendered fixture and no inputs digest.
    declarationFile*: string
      ## The recipe file that declared this edge, when it is a cross-repo
      ## producer's (``sdsSiblingRecipe``); empty otherwise. Like
      ## ``declarationSite`` it never reaches the solver inputs. It tells a
      ## lock conflict WHICH checkout of the producer the range was read from,
      ## so the conflict can say when that checkout is not at the revision the
      ## lock pins (``lock_pins.staleProducerCheckoutFor``). Through the
      ## declaration-sites sidecar it also tells the engine's lock fold which
      ## of a sibling provider's packages were imported from a checkout of
      ## the ROOT (``renderSolverDeclarationSites``). A producer's package name
      ## need not be its repository's, so the file, not the name, is what
      ## finds the checkout.

var pendingSolverPackages {.threadvar.}: seq[SolverPackageInput]
  ## Spec-Implementation M2d: thread-local registry of solver-bound
  ## dependencies. The ``package`` macro emits one
  ## ``registerSolverDependency(...)`` call per ``PackageUseDef`` so
  ## ``finalizeVariants()`` can build the ``PackageDecl`` list the
  ## solver consumes without importing the ``repro_project_dsl``
  ## registry (that would create a layering loop).

var pendingPackageSources {.threadvar.}: Table[string, string]
  ## M5 SELF-HOST — the declared SOURCE PROVENANCE of a depended-on package,
  ## keyed by package name.
  ##
  ## WHY THIS REGISTRY EXISTS. `repro_lock` has carried MO-11's lift since
  ## MO-11 landed: a solved package whose `source` is `"store"` becomes a
  ## first-class `LockedDep` with `ckStore` coordinates and a
  ## `blake3:<addr>` integrity, and one whose `source` is
  ## `"registry:<n>"` becomes `ckRegistry`. `parseExplainFixture` reads the
  ## `source:` directive out of a `repro.solver` sidecar and threads it into
  ## `PackageDecl.source`. But `buildPackageDecls` — the path EVERY compiled
  ## recipe takes — never set the field, so no recipe could declare it and
  ## `source` came out as the bare definition identity every time. The lock
  ## format, the lift, the fixture reader and the fixture writer could all say
  ## "store"; the recipe front end could not. This registry closes that, and
  ## the `packageSource` proc below is its DSL spelling.
  ##
  ## Thread-local and cleared by `resetVariantState` for the same reason
  ## `pendingSolverPackages` is: both are populated by statements the
  ## `package` macro lowers, and a scenario must not inherit the previous
  ## one's declarations.

proc packageSource*(packageName, source: string) =
  ## Declare where a depended-on package's realized artifact COMES FROM, so
  ## the committed lock can pin it with a coordinate instead of only a name
  ## and a version.
  ##
  ## Written as a statement in a `package` body, beside `defaultToolProvisioning`:
  ##
  ## ```nim
  ## package myApp:
  ##   packageSource "reprobuild", "store"
  ##   uses:
  ##     "reprobuild >=0.1.4"
  ## ```
  ##
  ## Accepted values are the two `repro_lock.parsePackageSource` recognizes
  ## as external: `"store"` (a reprobuild-store-realized artifact, lifted to
  ## `ckStore` with `solvedPackageStoreHash` as both address and integrity)
  ## and `"registry:<registry-name>"` (lifted to `ckRegistry`). Anything else
  ## is refused HERE rather than silently degrading to a bare definition
  ## identity in the lock — a mis-typed `"stor"` that writes an unlifted
  ## package is precisely the failure that would present as "the pin does not
  ## work" several layers away from its cause.
  if packageName.len == 0:
    raise newException(ValueError,
      "packageSource: the package name is empty")
  if source != "store" and
      not (source.startsWith("registry:") and source.len > "registry:".len):
    raise newException(ValueError,
      "packageSource: \"" & source & "\" is not a source provenance " &
      "reprobuild can pin; expected \"store\" or \"registry:<name>\" " &
      "(package " & packageName & ")")
  pendingPackageSources[packageName] = source

proc declaredPackageSource*(packageName: string): string =
  ## The provenance declared for `packageName`, or "" when none was.
  if packageName in pendingPackageSources: pendingPackageSources[packageName]
  else: ""

var governingLockPins {.threadvar.}: LockPins
var governingLockPinsLoaded {.threadvar.}: bool
  ## Named-Lock-Files NLF-M3 — the pins from the committed lock governing this
  ## build, memoized for the process. Empty when no lock governs (the ordinary
  ## no-lock build, and every unit test that does not ask for one).

proc currentLockPins*(): LockPins =
  ## The governing committed lock's pins, read once per thread. Exposed so a
  ## caller can report WHICH lock is in force; the solve path consults it
  ## through ``buildPackageDecls`` / ``buildVariantDecls``.
  if not governingLockPinsLoaded:
    governingLockPinsLoaded = true
    governingLockPins = lockPinsFromEnv()
  governingLockPins

var moduleInitSolveDeferred {.threadvar.}: bool
  ## True when a ``package`` block's MODULE-INIT finalize
  ## (``finalizeVariantsAtModuleInit``) decided the solve it would have run is
  ## not observable yet and left it owed. ``ensureUnifiedSolution`` pays it on
  ## the first read of the solved answer.
  ##
  ## WHY THIS EXISTS. The ``package`` macro emits ``finalizeVariants()`` at
  ## module scope (``macros_b.emitVariantDeclarations``), and it also emits an
  ## ``import`` of every declared dependency's ``repro.nim`` — each of which is
  ## another ``package`` block with its own module-scope finalize. The pending
  ## dependency registry is process-wide and CUMULATIVE, so a recipe whose
  ## transitive closure is N recipes ran N clingo solves before ``main``, each
  ## over a strictly larger ASP program than the last, and every one of them
  ## overwritten by the next.
  ##
  ## **[MEASURED]** on ``test_kcmutils_source`` (a KF6 recipe whose transitive
  ## recipe closure is 84 recipes), host load ~120: eagerly, ``--list-json``
  ## ran 1029 clingo solves over a steadily growing ASP program and answered
  ## after 497 s. Deferred, the same binary emits the SAME 2160-byte catalog in
  ## 1.7 s, having run no solve at all. The work terminates — it is not a hang
  ## — but ``DefaultProbeTimeoutSec`` is 300 s, so the runner's discovery probe
  ## expired, downgraded the binary to whole-binary execution, and that run
  ## then paid the same 497 s again out of the per-test budget. Under heavier
  ## load the same binary was still running at 300 s in ``--list-json``,
  ## ``--run=<case>`` and default mode alike, which is why this reads as an
  ## intermittent timeout rather than as a slow test.
  ##
  ## The cost tracks closure size, not recipe count. Same-binary A/B across 19
  ## recipe tests, re-entering the eager path by setting
  ## ``REPRO_EMIT_SOLVER_INPUTS`` (the carve-out below): closure ≤7 costs under
  ## a second either way; ``gtk4`` (closure 31) 30.3 s → 0.28 s over 222
  ## solves; ``kservice`` (55) 99 s → 0.77 s over 393; ``ktexteditor`` (93)
  ## 320 s+ → 2.5 s over 771. 71 of the 201 ``recipes/packages/source`` test
  ## binaries have a closure of 31 or more and 16 have 61 or more, so that is
  ## the population this moves; no claim is made here about test binaries
  ## outside that family.
  ##
  ## Only the LAST of those solves can be read by anything: the intermediate
  ## answers are dead stores. Deferring them to the first read collapses N
  ## solves to at most one, and to ZERO for a binary that only reads the
  ## registration registries (which is every ``test_<pkg>_source`` smoke test
  ## and every ``--list-json`` probe).

var lastUnifiedSolution {.threadvar.}: UnifiedSolution
var hasUnifiedSolution {.threadvar.}: bool
  ## Spec-Implementation M2d: cache the last ``solve(...)`` result so
  ## ``chosenVersion(pkg)`` and other accessor lookups don't re-solve.
  ## ``hasUnifiedSolution`` is the explicit sentinel — the ``Table``
  ## inside ``UnifiedSolution`` can be empty when no packages
  ## participated, so we cannot use emptiness as the "not yet solved"
  ## flag.

proc addPendingCliOverride(name, value: string) =
  ## Queue a ``prSet`` contribution from the command line, replacing any
  ## earlier one for the same variant: the last assignment of a name wins.
  ##
  ## That is the equal-priority rule for a scalar (Configurable-System.md
  ## §"Priorities And Contributions": "scalars: last write wins"), and it is
  ## what every other reader of ``REPRO_VARIANTS`` does -- the stdlib's
  ## fallbacks (``toolchain_policy.targetTripleFromEnv``,
  ## ``operations/buildtype``), ``repro configs`` and the engine's object
  ## check (``target_object_check.objectCheckTripleFromVariants``). Keeping
  ## both would hand the solver two ``set`` contributions of equal weight
  ## for different values, and which one it picked would be the solver's
  ## choice, not the command line's: ``repro build --variant
  ## targetTriple=A --target=B`` could build for ``A`` while the object
  ## check held the outputs to ``B`` (reprobuild-pm issue
  ## ``2026-11-17-two-readers-of-repro-variants-disagree-on-a-repeated-target-triple``).
  var i = 0
  while i < pendingCliOverrides.len:
    if pendingCliOverrides[i].name == name:
      pendingCliOverrides.delete(i)
    else:
      inc i
  pendingCliOverrides.add(VariantCliContribution(name: name, value: value))

proc parseEnvOverrides() =
  if loadedEnvOverrides:
    return
  loadedEnvOverrides = true
  let raw = getEnv(VariantEnvVar)
  if raw.len == 0:
    return
  for entry in raw.split(','):
    let stripped = entry.strip()
    if stripped.len == 0: continue
    let eqIdx = stripped.find('=')
    if eqIdx <= 0: continue
    let name = stripped[0 ..< eqIdx].strip()
    let value = stripped[eqIdx + 1 .. ^1]
    if name.len == 0: continue
    addPendingCliOverride(name, value)

proc ensureAmbientVariantContext*(): ConfigContext =
  ## Return the ambient (auto-managed) variant context, creating a
  ## fresh one if needed. Re-creates the context after
  ## ``resetVariantState`` even when the previous context was
  ## finalized.
  parseEnvOverrides()
  if ambientVariantContext.isNil or
      ambientVariantContext.state == ccsFinalized:
    ambientVariantContext = newConfigContext()
    pushContext(ambientVariantContext)
  result = ambientVariantContext

proc currentVariantContext*(): ConfigContext =
  ## Return the ambient variant context without creating one. Returns
  ## ``nil`` when no variant has been declared yet.
  ambientVariantContext

proc resetVariantState*() =
  ## Reset the ambient variant context AND the pending CLI overrides.
  ## Test helpers call this between scenarios so registry entries don't
  ## leak across cases.
  if not ambientVariantContext.isNil and
      tryCurrentContext() == ambientVariantContext:
    discard popContext()
  ambientVariantContext = nil
  pendingCliOverrides.setLen(0)
  loadedEnvOverrides = false
  pendingSolverPackages.setLen(0)
  pendingPackageSources.clear()
  resetDevelopSourceCache()
  # NLF-M3: a test that points the lock-pin env somewhere new must not be
  # served the previous scenario's pins. Same contract as the develop cache.
  governingLockPins = initLockPins()
  governingLockPinsLoaded = false
  lastUnifiedSolution = UnifiedSolution(
    variants: initTable[string, string](),
    packages: initTable[string, string](),
    optimal: false)
  hasUnifiedSolution = false
  moduleInitSolveDeferred = false

proc registerSolverDependency*(parentPackage, depPackage, rng: string;
                                gateVariant = ""; gateValue = "";
                                depKind = "target";
                                declarationSite = sdsUnknown;
                                declarationFile = "") =
  ## Spec-Implementation M2d: append one solver-bound dependency record.
  ## The ``package`` macro emits one of these per ``PackageUseDef``
  ## immediately after ``registerPackageDef``; ``finalizeVariants()``
  ## then folds the records into the solver's ``PackageDecl`` list.
  ##
  ## Empty ``gateVariant`` means the dependency is unconditional; a
  ## non-empty pair means the dependency only contributes when the
  ## named variant resolves to ``gateValue`` (the M2c
  ## ``ConditionalGate`` shape).
  let entry = SolverPackageInput(
    parentPackage: parentPackage,
    depPackage: depPackage,
    rng: rng,
    gateVariant: gateVariant,
    gateValue: gateValue,
    depKind: depKind,
    declarationSite: declarationSite,
    declarationFile: declarationFile)
  # A dependency reached through several imports is still the same constraint.
  if entry notin pendingSolverPackages:
    pendingSolverPackages.add(entry)

var usesResolvedWithoutSibling {.threadvar.}: seq[string]
  ## The ``uses:`` (``nativeBuildDeps:``, ``runtimeDeps:``) selectors of the
  ## recipe this process evaluates that the ``package`` macro resolved
  ## WITHOUT the workspace sibling of that name, although discovery can reach
  ## one with a recipe:
  ##
  ##   * a package the recipe's OWN project declares (a ``package <name>:``
  ##     block in the recipe or in a module of its own that it imports);
  ##   * a catalog interface, where the sibling is only a namesake (its
  ##     recipe declares no package of that name).
  ##
  ## Registered by the ``package`` macro (``registerUseResolvedWithoutSibling``)
  ## and written beside the solver inputs (``renderUsesResolvedWithoutSibling``),
  ## so the engine's lock fold does not take the sibling either: one name
  ## resolves to one thing for the macro expansion and the lock.

proc registerUseResolvedWithoutSibling*(selector: string) =
  ## Record that ``selector`` was resolved without its workspace sibling.
  ## See ``usesResolvedWithoutSibling``.
  if selector.len > 0 and selector notin usesResolvedWithoutSibling:
    usesResolvedWithoutSibling.add(selector)

proc renderUsesResolvedWithoutSibling*(): string =
  ## One selector per line, sorted: the ``UsesResolvedWithoutSiblingSuffix``
  ## sidecar.
  var names = usesResolvedWithoutSibling
  names.sort()
  for name in names:
    result.add(name & "\n")

proc pendingSolverDependencies*(): seq[SolverPackageInput] =
  ## Test-facing accessor for the queued solver-package list. Returns a
  ## copy so callers cannot mutate the thread-local registry.
  pendingSolverPackages

# ---------------------------------------------------------------------------
# CLI overrides
# ---------------------------------------------------------------------------

proc addVariantCliOverride*(name, value: string) =
  ## Register a pending ``--variant name=value`` contribution. Applied
  ## as a ``prSet`` against the variant when ``declareVariant`` runs.
  ## The CLI dispatches this from ``runBuildCommand`` /
  ## ``runReproTestCommand`` before invoking the user's build proc. A later
  ## override of the same variant replaces an earlier one (last wins).
  ## ``REPRO_VARIANTS`` is folded in first, so it is the earlier layer and an
  ## explicit call made before the lazy env parse is not replaced by it.
  parseEnvOverrides()
  addPendingCliOverride(name, value)

proc pendingVariantCliOverrides*(): seq[VariantCliContribution] =
  pendingCliOverrides

proc applyCliContributionFor[T](ctx: ConfigContext;
                                node: ConfigurableNode; name: string) =
  ## Walk the pending CLI overrides and apply any that target ``name``.
  ## The match is by scope-derived name (the variant's declaration
  ## ident). Values are parsed from strings into ``T`` via Nim's
  ## standard parsing surface.
  for entry in pendingCliOverrides:
    if entry.name != name:
      continue
    let site = SourceSite(file: "<cli>", line: 0, column: 0,
      kind: ckSet)
    when T is bool:
      let lower = entry.value.toLowerAscii()
      let v =
        if lower in ["true", "1", "yes", "on"]: true
        elif lower in ["false", "0", "no", "off"]: false
        else:
          raise newException(EConfigurable,
            "cannot parse --variant " & entry.name & "=" & entry.value &
              " as bool")
      ctx.addContribution(node, prSet, cvBool(v), site)
    elif T is SomeInteger:
      try:
        let v = parseInt(entry.value)
        ctx.addContribution(node, prSet, cvInt(v), site)
      except ValueError:
        raise newException(EConfigurable,
          "cannot parse --variant " & entry.name & "=" & entry.value &
            " as int")
    elif T is string:
      ctx.addContribution(node, prSet, cvString(entry.value), site)
    else:
      raise newException(EConfigurable,
        "unsupported variant value type for --variant " & entry.name)

# ---------------------------------------------------------------------------
# Declaration
# ---------------------------------------------------------------------------

proc declareVariantImpl*[T](defaultValue: T;
                            scopeName, description, explicitId: string;
                            descriptionFile: string;
                            descriptionLine, descriptionColumn: int;
                            site: SourceSite): Configurable[T] =
  ## Allocate a variant in the ambient variant context. Sets the
  ## ``solverParticipating`` tag on the underlying node and applies any
  ## matching ``--variant name=value`` CLI overrides as ``prSet``
  ## contributions before returning the handle.
  ##
  ## The accessor surface (``.value``) plus the priority lattice
  ## (``prDefault`` from the declaration, ``prSet`` from the CLI,
  ## ``prOverride`` from workspace ``Configurable.override``, ``prForce``
  ## from explicit ``force`` calls) is identical to every other
  ## ``Configurable[T]``. The tag exists for the solver stage that
  ## lands in M2.
  let ctx = ensureAmbientVariantContext()
  let handle = allocConfigurable[T](ctx, scopeName, defaultValue, site,
    description = description,
    descriptionFile = descriptionFile,
    descriptionLine = descriptionLine,
    descriptionColumn = descriptionColumn,
    explicitId = explicitId)
  let node = ctx.nodeOf(handle.id)
  node.solverParticipating = true
  applyCliContributionFor[T](ctx, node, scopeName)
  handle

template declareVariant*[T](defaultValue: T;
                            scopeName, description, explicitId: string;
                            descriptionFile: string;
                            descriptionLine, descriptionColumn: int;
                            site: SourceSite): Configurable[T] =
  declareVariantImpl[T](defaultValue, scopeName, description, explicitId,
    descriptionFile, descriptionLine, descriptionColumn, site)

proc variantImpl*[T](defaultValue: T; scopeName: string;
                     site: SourceSite): Configurable[T] =
  declareVariantImpl[T](defaultValue, scopeName, "", "", "", 0, 0, site)

template variant*[T](defaultValue: T): Configurable[T] =
  let site {.gensym.} = captureSite(ckDefault)
  variantImpl[T](defaultValue, "", site)

# ---------------------------------------------------------------------------
# Finalisation + the ``.value`` accessor
# ---------------------------------------------------------------------------

proc variantKindFor(valueKind: ConfigurableValueKind): VariantKind =
  ## Map the M1 configurable value kind onto the M2b encoder's variant
  ## kind. ``cvkBool`` is the bool universe; everything else maps to
  ## the corresponding scalar form. Object-typed variants (``cvkAny``)
  ## are out of scope for M2d; the caller treats them as scalars whose
  ## universe is derived from observed contributions.
  case valueKind
  of cvkBool: vkBool
  of cvkInt: vkInt
  of cvkString: vkEnum
  of cvkBytes, cvkAny: vkEnum

proc valueToString(v: ConfigurableValue): string =
  ## Render a configurable value as the string form the solver
  ## consumes. Bool / int / string fall back to their natural Nim
  ## representation; bytes and any-payload fall back to the ``$``
  ## operator so the universe-building step has something to anchor
  ## against.
  case v.kind
  of cvkBool: $v.boolVal
  of cvkInt: $v.intVal
  of cvkString: v.strVal
  of cvkBytes: $v
  of cvkAny: $v

proc priorityToVariantPriority(p: ContributionPriority): VariantPriority =
  case p
  of prDefault: vpDefault
  of prSet: vpSet
  of prOverride: vpOverride
  of prForce: vpForce

proc allowedValuesFromContributions(node: ConfigurableNode): seq[string] =
  ## Build the universe of allowed string values for a string/int/enum
  ## variant from the recorded contributions. The M2b encoder needs at
  ## least one allowed value per variant; we never emit a bool variant
  ## through this path because ``newBoolVariant`` hard-codes the
  ## true/false universe.
  for c in node.contributions:
    let s = valueToString(c.value)
    if s notin result:
      result.add(s)

proc lockedValueFor(name: string; kind: VariantKind): string =
  ## Named-Lock-Files NLF-M3 (§1.2) — the value a governing committed lock
  ## assigns to variant ``name``, or ``""`` when none does.
  ##
  ## An EXPLICIT ``--variant`` (or ``REPRO_VARIANTS``) entry for the same
  ## variant wins and suppresses the pin. That is the documented layering
  ## (§2.5: the lock is mode-agnostic and CLI/mode overrides sit above it), and
  ## it is also why the CLI no longer folds the lock's variants into
  ## ``REPRO_VARIANTS``: doing so would make every locked variant look like an
  ## explicit override and the pin would never apply to anything.
  let pins = currentLockPins()
  if name notin pins.variants:
    return ""
  for entry in pendingCliOverrides:
    if entry.name == name:
      return ""
  result = pins.variants[name]
  if kind == vkBool and result.toLowerAscii() notin ["true", "false"]:
    # A bool variant has a closed universe, so this pin cannot be honoured by
    # any model. Refused by name rather than folded into the universe as a
    # third boolean value, which is how a stale lock would otherwise turn into
    # an unexplained UNSAT much further downstream.
    raise newException(ELockConflict,
      "the " & lockSourceDescription(pins) & " pins variant '" & name &
      "' to '" & result & "', but '" & name &
      "' is declared as a bool variant whose only values are true and " &
      "false. The lock disagrees with the recipe; regenerate it with " &
      "`repro lock refresh` or correct the declaration.")
  if kind == vkBool:
    # The bool universe is spelled lowercase; a pin that differs only in case
    # would otherwise be admitted as a THIRD boolean value.
    result = result.toLowerAscii()

proc buildVariantDecls(ctx: ConfigContext): seq[VariantDecl] =
  ## Walk the ambient variant context's nodes and project each
  ## solver-participating node onto a ``VariantDecl`` the M2c encoder
  ## consumes. Non-variant nodes are skipped so the encoder doesn't see
  ## stray plain Configurables.
  ##
  ## NLF-M3: a variant the governing committed lock assigns is carried as a
  ## PIN (``VariantDecl.pinnedValue``), not as a contribution. The measured
  ## implementation forwarded the lock's assignments as ordinary contributions,
  ## which the encoder renders as ``#minimize`` weights — outvotable, and
  ## outvoted.
  for node in ctx.nodes:
    if not node.solverParticipating: continue
    let kind = variantKindFor(node.valueKind)
    var contributions: seq[VariantContribution] = @[]
    for c in node.contributions:
      contributions.add(contribution(priorityToVariantPriority(c.priority),
        valueToString(c.value)))
    let locked = lockedValueFor(node.scopeDerivedName, kind)
    var decl: VariantDecl
    case kind
    of vkBool:
      decl = newBoolVariant(node.scopeDerivedName,
        contributions = contributions, pinnedValue = locked)
    else:
      let allowed = allowedValuesFromContributions(node)
      decl = newEnumVariant(node.scopeDerivedName, allowed,
        contributions = contributions, pinnedValue = locked)
    result.add(decl)
  # Canonical order, for the same reason `buildPackageDecls` sorts: these
  # declarations are rendered into the text `inputsDigest` is taken over, and
  # `ctx.nodes` is in declaration order. The approved named-lock design makes
  # feature selections key material, so an unstable variant order would move
  # the key exactly as an unstable package order did.
  #
  # KNOWN LIMIT, not fixed by sorting: `scopeDerivedName` disambiguates a
  # collision with a registration-order `#N` suffix (see `context.nim`), so two
  # variants whose scope names collide are named by the order they were
  # declared. Sorting makes the RENDERING canonical for a given set of names;
  # it cannot make the NAMES independent of declaration order. Today each
  # package finalizes and pops its own context, so collisions do not arise
  # across packages — a workspace-scoped table keyed on these names would have
  # to qualify them by package first.
  result.sort(proc (a, b: VariantDecl): int = cmp(a.name, b.name))

proc developVariantDecls(): seq[VariantDecl] =
  ## Named-Lock-Files NLF-M2, the variant half (`Named-Lock-Files.md` §10.3,
  ## §10.4, owner decision Q-4) — the variant declarations a develop-mode
  ## sibling contributes to this solve.
  ##
  ## §10.3 measured that they contributed nothing: `buildVariantDecls` above
  ## walks only the CURRENT process's ambient context, and a sibling named in
  ## `uses:` was materialized by `buildPackageDecls` with an empty variants
  ## field. So a develop sibling's configuration was neither observed nor
  ## solved, while its version — the half that should have been observed — was
  ## invented and searched for.
  ##
  ## SOLVED, NOT RECORDED. What arrives from the checkout is the sibling's
  ## variant DECLARATIONS: name, universe, and the recipe's declared default.
  ## The default lands as a default-band CONTRIBUTION, exactly as an in-process
  ## `variant: T = default` does, so the solve may overrule it. It deliberately
  ## does NOT land as `pinnedValue`: a pin is an asserted fact, which is the
  ## "recorded" half Q-4 decided against, and reason 3 says why — a checkout
  ## carrying its own variant values would have to feed them back into the
  ## solve that configures its dependents, the fixpoint this design refuses
  ## everywhere else.
  ##
  ## NO LAYERING LOOP IS OPENED. This reads `develop_sources`, which is
  ## std-only and shares the `REPRO_DEVELOP_OVERRIDES_FILE` CONTRACT with
  ## `repro_project_dsl.developOverridePath` rather than its code — the same
  ## road the version half took, and for the same reason: importing
  ## `repro_project_dsl` from the solve path is what the module header at the
  ## top of `develop_sources.nim` refuses.
  ##
  ## PRECEDENCE is not re-decided here. The lock pin goes through the same
  ## `lockedValueFor` the ambient variants use, so §2.5's rule — the lock is
  ## mode-agnostic and an explicit CLI override layers above it — reaches a
  ## develop sibling's variant unchanged. The CLI contributions are applied
  ## here rather than by `applyCliContributionFor` only because that proc runs
  ## at DECLARATION time against a `ConfigurableNode`, and a sibling's variant
  ## has no node in this process.
  var seen: seq[string] = @[]
  for entry in pendingSolverPackages:
    if entry.depPackage in seen: continue
    seen.add(entry.depPackage)
    let developed = developSourceFor(entry.depPackage)
    if developed.isNone: continue
    for declared in developed.get().variants:
      let name = qualifiedVariantName(entry.depPackage, declared.name)
      let kind = if declared.kind == dvkBool: vkBool else: vkEnum
      var contributions: seq[VariantContribution] = @[]
      if declared.default.len > 0:
        contributions.add(contribution(vpDefault, declared.default))
      for cli in pendingCliOverrides:
        if cli.name == name:
          contributions.add(contribution(vpSet, cli.value))
      let locked = lockedValueFor(name, kind)
      case kind
      of vkBool:
        result.add(newBoolVariant(name, contributions = contributions,
          pinnedValue = locked))
      else:
        result.add(newEnumVariant(name, declared.allowedValues,
          contributions = contributions, pinnedValue = locked))

proc solverVariantDecls(): seq[VariantDecl] =
  ## The complete variant input for the current registration state: this
  ## process's ambient declarations plus every develop sibling's, in one
  ## canonical order.
  ##
  ## The union is sorted rather than concatenated because the result is
  ## rendered into the text `repro_lock.inputsDigestOf` is taken over (NLF-M1).
  ## Appending the develop declarations after the ambient ones would make the
  ## rendering a function of the override file's entry order and of which
  ## dependency happened to be registered first — the same class of defect
  ## NLF-M1 closed one milestone earlier.
  if not ambientVariantContext.isNil and
      ambientVariantContext.state != ccsFinalized:
    result = buildVariantDecls(ambientVariantContext)
  result.add(developVariantDecls())
  result.sort(proc (a, b: VariantDecl): int = cmp(a.name, b.name))

proc smallestSatisfyingVersion(rng: string): string =
  ## Spec-Implementation M2d: derive a single synthetic version that
  ## satisfies the supplied range. M2d does NOT (yet) reach into a
  ## remote catalog; for the integration-test scope the
  ## smallest-satisfying-version heuristic is enough: when an explicit
  ## lower bound exists we use it verbatim; otherwise we fall back to
  ## ``0.0.0`` so the package_chosen cardinality has something to pick.
  ##
  ## Unparseable ranges (e.g. plain selector "ct_test_nim_unittest"
  ## without an operator and without a version) get the synthetic
  ## ``"1.0.0"`` so the encoder still has a candidate.
  try:
    let parsed = parseSemverRange(rng)
    if parsed.lower.isSome:
      let lb = parsed.lower.get
      return $lb.major & "." & $lb.minor & "." & $lb.patch
    if parsed.upper.isSome:
      # Caret/tilde with only an upper bound is rare; fall back to a
      # very small version so the upper-exclusive bound still admits.
      return "0.0.0"
  except ESemverParse:
    discard
  "1.0.0"

proc rangePartOf(rawConstraint: string): string =
  ## Strip the leading package selector token from a raw ``uses:``
  ## constraint string. ``"nim >=2.2 <3.0"`` returns ``">=2.2 <3.0"``;
  ## ``"ct_test_nim_unittest"`` returns the empty string (no range
  ## clause); ``"openssl >=3.3 <4.0"`` returns ``">=3.3 <4.0"``.
  let trimmed = rawConstraint.strip()
  let space = trimmed.find(' ')
  if space < 0:
    return ""
  trimmed[space + 1 .. ^1].strip()

proc assertLockedVersionsSatisfyDeclaredRanges(pins: LockPins) =
  ## Named-Lock-Files NLF-M3, deliverable 3 — a lock that cannot be satisfied
  ## FAILS, naming the conflicting constraint, instead of silently resolving to
  ## something the lock does not say.
  ##
  ## The check is made here, before the encoding, rather than left to clingo.
  ## Both routes reject the graph, but they reject it very differently: a
  ## pinned version that violates a declared range makes the whole program
  ## unsatisfiable, and what comes back is an unsat core over ASP atoms. The
  ## reader's actual question — "which of my constraints does my lock
  ## contradict?" — is answerable exactly here, where both sides are still in
  ## the vocabulary the recipe is written in.
  ##
  ## ONLY UNCONDITIONAL EDGES ARE CHECKED. A variant-gated arm's range binds
  ## the graph only when its gate fires, and the gate may well be off BECAUSE
  ## of the pin: that is the ordinary, correct outcome of pinning an older
  ## version (the arm that wanted the newer one simply loses). Treating a
  ## conditional range as a constraint the lock must satisfy would reject
  ## exactly the case the milestone exists to make work.
  if pins.packages.len == 0:
    return
  for entry in pendingSolverPackages:
    if entry.gateVariant.len > 0: continue
    if entry.depPackage notin pins.packages: continue
    if developSourceFor(entry.depPackage).isSome: continue
    let rangePart = rangePartOf(entry.rng)
    if rangePart.len == 0: continue
    let locked = pins.packages[entry.depPackage]
    var satisfied = true
    try:
      satisfied = satisfies(parseSemver(locked), parseSemverRange(rangePart))
    except ESemverParse:
      # One of the two sides is not semver-shaped, so this check cannot prove a
      # conflict. Staying silent is right: claiming one on an unparsed string
      # would fail builds that are fine.
      continue
    if not satisfied:
      # The text is rendered by `lock_pins.lockConflictDiagnostic`, shared
      # with `repro lock refresh --repin`'s held-pin check, so the two name
      # the same remedies for the same contradiction. Its first remedy is the
      # targeted re-pin; it says when the declarer is a cross-repo producer;
      # and when the lock has no pin for the declarer it covers BOTH ways the
      # writing solve can have missed that recipe — declared after the lock
      # was written (the ordinary case of adding a dependency), or
      # unreachable where the lock was regenerated. Issues:
      # reprobuild-pm/issues/2026-10-12-lock-refresh-grounds-a-package-at-the-
      # root-floor-so-the-writer-cannot-produce-a-lock-the-checker-accepts.md
      # and 2026-10-14-declaring-a-sibling-producer-imports-its-toolchain-
      # floor-into-the-consumers-committed-lock-solve.md.
      #
      # A cross-repo producer's range comes from whichever checkout of it the
      # recipe import read, which need not be at the revision the lock pins.
      # When it is not, the diagnostic names that checkout and leads with
      # bringing it to the pin, rather than blaming a lock that may be
      # correct. The CLI's entries are read HERE, on the raising
      # path only: an environment read keys the monitored action, and a
      # failed action is never cached (`LockProducerCheckoutsEnvVar`).
      let crossRepo = entry.declarationSite == sdsSiblingRecipe
      let stale =
        if crossRepo:
          staleProducerCheckoutFor(lockProducerCheckoutsFromEnv(),
            entry.parentPackage, entry.declarationFile)
        else: StaleProducerCheckout()
      raise newException(ELockConflict, lockConflictDiagnostic(
        lockSourceDescription(pins), entry.depPackage, locked,
        entry.parentPackage, rangePart,
        declarerRecorded = pins.lockRecordsPackage(entry.parentPackage),
        crossRepoProducer = crossRepo, staleCheckout = stale))

proc buildPackageDecls(parentPackages: openArray[string]): seq[PackageDecl] =
  ## Build the solver-side ``PackageDecl`` list from the pending
  ## dependency registry. We emit:
  ##
  ##   * One ``PackageDecl`` per unique depended-on package, with a
  ##     versions list that contains the smallest-satisfying version
  ##     of every range the dependency was declared with (or the one
  ##     pinned version, for a develop checkout or a committed lock).
  ##     This keeps the encoding small while still allowing per-arm
  ##     selection when ``case variant.value:`` selects between two
  ##     distinct packages (e.g. ``gcc`` vs ``clang``).
  ##   * The dependency edges of every parent package — one that declared
  ##     at least one dependency.
  ##
  ## PARENTS AND DEPENDENCIES SHARE ONE NAMESPACE. A name is one solver
  ## package, whichever side of an edge it appears on. A parent that is
  ## also depended on (a recipe whose ``package`` identifier is spelled
  ## exactly like the ``uses:`` selector that names it, e.g. ``isonim``)
  ## gets its edges attached to its dependency declaration, and so keeps
  ## that declaration's version — the pin, or the range-derived
  ## candidates. Only a parent nothing depends on gets a declaration of
  ## its own, with the synthetic ``["0.1.0"]`` version: no edge reads
  ## that version, and ``package_chosen`` cardinality requires at least
  ## one candidate.
  ##
  ## Emitting both used to give the one name two contradictory
  ## declarations; the encoder's per-name candidate table kept the later
  ## (the parent's ``0.1.0``) while the pin was asserted as a fact, so
  ## every pin but ``0.1.0`` was UNSAT — with a diagnostic that named
  ## neither the package nor the version.
  ##
  ## Conditional gates from ``case variant.value:`` arms land as
  ## ``ConditionalGate`` on the dependency record so the solver only
  ## activates the relevant arm.
  # NLF-M2 (`Named-Lock-Files.md` §10.1, §10.3). A dependency whose source is
  # a local develop checkout has its version READ off that checkout, and never
  # reaches `smallestSatisfyingVersion` — the milestone's exit criterion is
  # that no call path from a develop entry to that proc survives.
  #
  # The two halves are independent and this only moves one of them. Q-4
  # settles that a develop package's VARIANTS are solved, so the package stays
  # in the program; what stops being solved for is its version, which was
  # never a question. `pinned` carries that distinction into the encoder.
  #
  # NLF-M3 (§1.2) adds the second source of a pinned version: the COMMITTED
  # LOCK. A locked version is not a candidate to be re-derived from the
  # declared range — it is the answer a previous solve already committed to,
  # and re-deriving it is precisely what made the lock a bias rather than a
  # pin. It takes the same `pinned` road into the encoder as a develop
  # checkout's version does, for the same reason: a one-element candidate set
  # would state the answer as a search.
  #
  # DEVELOP OVERRIDES LAYER ABOVE THE LOCK (§2.5, and the design's "the lock is
  # mode-agnostic; develop-mode overrides layer above it"). A sibling in
  # develop mode has its version READ from the checkout even when the lock
  # records something else — the checkout is what will actually be built.
  let pins = currentLockPins()
  assertLockedVersionsSatisfyDeclaredRanges(pins)
  var depVersions: Table[string, seq[string]]
  var pinnedVersions: Table[string, string]
  for entry in pendingSolverPackages:
    if entry.depPackage in pinnedVersions:
      continue
    let developed = developSourceFor(entry.depPackage)
    if developed.isSome:
      pinnedVersions[entry.depPackage] = developed.get().version
      continue
    if entry.depPackage in pins.packages:
      pinnedVersions[entry.depPackage] = pins.packages[entry.depPackage]
      continue
    let rangePart = rangePartOf(entry.rng)
    let v = smallestSatisfyingVersion(rangePart)
    if entry.depPackage notin depVersions:
      depVersions[entry.depPackage] = @[]
    if v notin depVersions[entry.depPackage]:
      depVersions[entry.depPackage].add(v)

  # CANONICAL ORDER. Everything below is emitted in sorted order, and that is
  # load-bearing rather than tidiness.
  #
  # These declarations are rendered by `renderSolverInputsFixture`, and
  # `repro_lock.inputsDigestOf` is taken over that rendering. The inputs arrive
  # from `pendingSolverPackages`, a process-wide registry appended to by each
  # `package` macro at module initialization — so their order is the import
  # order of whatever modules happen to be linked into the running binary.
  # Rendering in arrival order therefore made the digest a function of import
  # order: two runs that declared exactly the same dependencies disagreed about
  # whether their inputs matched, and a digest that moves when nothing
  # meaningful changed cannot be used to decide whether a lock is current.
  #
  # `repro_lock.solutionToLock` already sorts for precisely this reason and
  # says so — "so the serialized lock is deterministic regardless of the
  # (unordered) `Table` iteration order". This is the same rule one stage
  # earlier, at the renderer that feeds it.
  #
  # Three separate orderings had to be pinned, and sorting only one leaves the
  # rendering unstable:
  #
  #   1. `depVersions` is a `Table`, so iterating it yields hash order. Even
  #      the same SET of dependencies inserted in a different sequence can
  #      enumerate differently.
  #   2. `parentPackages` arrives as literal registration order.
  #   3. Each parent's dependency edges are collected by scanning
  #      `pendingSolverPackages`, so they too come out in arrival order.
  #
  # The version lists are sorted as well: they are accumulated by appending
  # each newly seen version, so their order tracked arrival too.
  var depNames: seq[string] = @[]
  for depName in depVersions.keys:
    depNames.add(depName)
  for depName in pinnedVersions.keys:
    depNames.add(depName)
  depNames.sort()

  # Collect each parent's dependency edges first: a parent that is also a
  # dependency carries them on its dependency declaration (see the doc
  # comment's "one namespace" paragraph), so they must exist before the
  # dependency declarations are built.
  var sortedParents: seq[string] = @[]
  for parent in parentPackages:
    if parent notin sortedParents:
      sortedParents.add(parent)
  sortedParents.sort()

  var parentEdges: Table[string, seq[DependencyDecl]]
  for parent in sortedParents:
    var edges: seq[(string, string, string, string)] = @[]
    for entry in pendingSolverPackages:
      if entry.parentPackage != parent: continue
      let rng = rangePartOf(entry.rng)
      let rngForSolver =
        if rng.len == 0: ">=0.0.0" else: rng
      edges.add((entry.depPackage, rngForSolver, entry.gateVariant,
                 entry.gateValue))
    # Sorted on the whole tuple: two edges to the same dependency can differ
    # only in their range or in their conditional gate, so name alone is not a
    # total order and would leave those pairs in arrival order.
    edges.sort()
    var deps: seq[DependencyDecl] = @[]
    for (depName, rngForSolver, gateVariant, gateValue) in edges:
      if gateVariant.len > 0 and gateValue.len > 0:
        deps.add(newConditionalDependency(depName, rngForSolver,
          gateVariant, gateValue))
      else:
        deps.add(newDependency(depName, rngForSolver))
    parentEdges[parent] = deps

  # Materialize the dep packages first so they're available before the
  # parent packages reference them.
  for depName in depNames:
    let edges = parentEdges.getOrDefault(depName, @[])
    var decl =
      if depName in pinnedVersions:
        newPinnedPackage(depName, pinnedVersions[depName], depends = edges)
      else:
        var versions = depVersions[depName]
        versions.sort()
        newPackage(depName, versions, depends = edges)
    # M5 SELF-HOST — carry the declared provenance onto the decl so
    # `renderSolverInputsFixture` renders a `source:` line and
    # `lockedDepsFromPackages` lifts the solved package into a `LockedDep`
    # with real coordinates. Set on the DEPENDENCY decls only. A parent
    # nothing depends on is the root consumer: it has a synthetic `0.1.0` and
    # is never lifted. A parent that IS depended on is this declaration.
    decl.source = declaredPackageSource(depName)
    result.add(decl)

  # Materialize the remaining parent packages — those nothing depends on —
  # with their dependency edges and the synthetic cardinality filler.
  for parent in sortedParents:
    if parent in pinnedVersions or parent in depVersions: continue
    result.add(newPackage(parent, ["0.1.0"], depends = parentEdges[parent]))

  # One declaration per name. The encoder indexes declarations by name and
  # silently keeps the last (`groundVersionInRange`), so a duplicate would not
  # fail loudly downstream — it would make the solve wrong. Refuse it here.
  var emitted = initHashSet[string]()
  for decl in result:
    if decl.name in emitted:
      raise newException(Defect,
        "buildPackageDecls emitted two solver declarations named '" &
        decl.name & "'; a name must be one solver package")
    emitted.incl(decl.name)

proc applySolverAssignments(ctx: ConfigContext;
                             assignments: Table[string, string]) =
  ## Spec-Implementation M2d: write the solver's chosen value back onto
  ## each variant's ``resolvedVal`` slot. The M1 priority lattice does
  ## NOT run for variants under M2d — the solver subsumes it (every
  ## contribution becomes an input weight; the chosen value is the
  ## solver's optimization output). Non-variant nodes in the same
  ## context still resolve via ``ctx.finalize()`` so plain Configurables
  ## sharing the ambient context behave unchanged.
  for node in ctx.nodes:
    if not node.solverParticipating:
      # Drop through to the priority-lattice resolver for non-variant
      # nodes. The variant-only path leaves these for ``ctx.finalize``.
      continue
    if node.scopeDerivedName notin assignments:
      # No solver assignment landed for this variant (e.g. the encoder
      # filtered the constraints out). Fall back to the priority
      # lattice so the ``.value`` accessor still returns SOMETHING
      # rather than raising an obscure unwrap error.
      continue
    let chosen = assignments[node.scopeDerivedName]
    case node.valueKind
    of cvkBool:
      let v = chosen.toLowerAscii() in ["true", "1", "yes", "on"]
      node.resolvedVal = cvBool(v)
    of cvkInt:
      try:
        node.resolvedVal = cvInt(parseInt(chosen))
      except ValueError:
        # Solver returned a non-integer string for an int variant — fall
        # back to the priority lattice via ``ctx.finalize`` below.
        continue
    of cvkString:
      node.resolvedVal = cvString(chosen)
    of cvkBytes, cvkAny:
      # Out of M2d scope; let the priority lattice handle it.
      continue
    node.resolved = true

const SolverInputsEmitEnvVar* = "REPRO_EMIT_SOLVER_INPUTS"
  ## Workspace-Manifest-Optional MO-12 — when this env var names a writable
  ## file path, ``finalizeVariants()`` emits the EXACT solver inputs it just
  ## solved (the variant + package decls) as M2e explain-fixture text to that
  ## path. ``repro lock refresh`` sets it before running the compiled project
  ## provider so the committed lock is sourced from the REAL recipe's
  ## ``solve()`` rather than a hand-maintained ``repro.solver`` sidecar. When
  ## unset (every ordinary build / dev-env run) the hook is a no-op, so the
  ## provider's behaviour is byte-unchanged.

proc solverPriorityKeyword(p: VariantPriority): string =
  case p
  of vpDefault: "default"
  of vpSet: "set"
  of vpOverride: "override"
  of vpForce: "force"

proc solverConstraintKeyword(k: VariantConstraintKind): string =
  case k
  of crkRequires: "requires"
  of crkConflicts: "conflicts"
  of crkPropagates: "propagates"

proc renderSolverInputsFixture*(variants: openArray[VariantDecl];
                                packages: openArray[PackageDecl]): string =
  ## MO-12 — render the solver inputs the provider's ``finalizeVariants()``
  ## consumed into the M2e explain-fixture text the CLI's
  ## ``parseExplainFixture`` parses back. The round-trip is exact for the
  ## fields the solver reads (variant kind/values/contributions/constraints;
  ## package versions/depends/source), so re-parsing this text and re-solving
  ## reproduces the provider's solution. ``source`` provenance (MO-11
  ## ``store`` / ``registry:<name>``) is rendered back to its directive form
  ## so a recipe that declares a non-VCS source still yields store/registry
  ## coordinates on the provider path, exactly as the sidecar did.
  var blocks: seq[string] = @[]
  for v in variants:
    var b = "variant " & v.name & "\n"
    case v.kind
    of vkBool:
      b.add("kind: bool\n")
    else:
      b.add("kind: enum\n")
      if v.allowedValues.len > 0:
        b.add("values: " & v.allowedValues.join(", ") & "\n")
    if v.pinnedValue.len > 0:
      # NLF-M3, and the same argument NLF-M2 made for a pinned package:
      # `inputsDigest` is taken over this text, and a lock-pinned variant is a
      # DIFFERENT solver input from a variant that merely has a contribution
      # naming the same value — one asserts the assignment, the other prefers
      # it. Leaving the pin out of the rendering would collide the two on the
      # digest.
      b.add("pinned: " & v.pinnedValue & "\n")
    for c in v.contributions:
      b.add(solverPriorityKeyword(c.priority) & ": " & c.value & "\n")
    for con in v.constraints:
      b.add(solverConstraintKeyword(con.kind) & ": " & con.sourceValue &
        " -> " & con.target & " = " & con.targetValue & "\n")
    blocks.add(b)
  for p in packages:
    var b = "package " & p.name & "\n"
    if p.versions.len > 0:
      b.add("versions: " & p.versions.join(", ") & "\n")
    if p.pinned:
      # NLF-M2. Rendered because `inputsDigest` is taken over this text, and a
      # pinned package is a DIFFERENT solver input from a package that happens
      # to have one candidate — one asserts its version, the other searches a
      # one-element space. Without this line the two render identically and
      # collide on the digest, which is the same class of defect the canonical
      # ordering was landed to remove: a digest that fails to distinguish
      # inputs it should.
      b.add("pinned: true\n")
    for d in p.depends:
      var line = "depends: " & d.name
      if d.range.len > 0:
        line.add(" " & d.range)
      if d.conditional.isSome:
        let g = d.conditional.get()
        line.add(" when " & g.variantName & "=" & g.triggerValue)
      b.add(line & "\n")
    if p.source.len > 0:
      if p.source.startsWith("registry:"):
        b.add("source: registry " & p.source["registry:".len .. ^1] & "\n")
      elif p.source == "store":
        b.add("source: store\n")
      else:
        b.add("source: " & p.source & "\n")
    blocks.add(b)
  result = blocks.join("\n")
  if result.len > 0 and not result.endsWith("\n"):
    result.add("\n")

proc currentSolverInputsFixture*(): string =
  ## Render the solver inputs the CURRENT registration state would feed to the
  ## solver, without solving.
  ##
  ## This is the same pair `finalizeVariants` builds and hands to `solve` — the
  ## ambient context's variant declarations and the pending dependency
  ## registry's package declarations — rendered through the same
  ## `renderSolverInputsFixture` that produces the emitted fixture and, through
  ## it, `inputsDigest`. It exists so the rendering can be tested for
  ## order-independence directly: driving `finalizeVariants` instead would run
  ## a full clingo solve per call and make the property under test depend on
  ## the solver being installed and satisfiable.
  let variants = solverVariantDecls()
  var parentSet: seq[string] = @[]
  for entry in pendingSolverPackages:
    if entry.parentPackage notin parentSet:
      parentSet.add(entry.parentPackage)
  renderSolverInputsFixture(variants, buildPackageDecls(parentSet))

proc currentSolverPackageDecls*(): seq[PackageDecl] =
  ## Test-facing accessor for the `PackageDecl` list the CURRENT registration
  ## state would hand to the solver — the same list
  ## `currentSolverInputsFixture` renders and `finalizeVariants` solves,
  ## returned structurally instead of as text.
  ##
  ## It exists because some properties are about the ENCODING and not about
  ## the rendering. "A develop-mode dependency contributes no version-selection
  ## choice" (`Named-Lock-Files.md` §10.3, corpus NLF-DEV-3) is one: the
  ## difference between a pinned package and a package with exactly one
  ## candidate is invisible in the rendered fixture — both show one version —
  ## and visible only in what `repro_solver`'s encoder emits for it, a
  ## `package_chosen` FACT versus a `{ ... } = 1` cardinality rule. A test
  ## restricted to the text surface could not tell those apart, which is
  ## precisely the substitution the corpus case warns against.
  ##
  ## Returns a copy; callers cannot mutate the thread-local registry through
  ## it. Same contract as `pendingSolverDependencies`.
  var parentSet: seq[string] = @[]
  for entry in pendingSolverPackages:
    if entry.parentPackage notin parentSet:
      parentSet.add(entry.parentPackage)
  buildPackageDecls(parentSet)

proc currentSolverVariantDecls*(): seq[VariantDecl] =
  ## Test-facing accessor for the `VariantDecl` list the CURRENT declaration
  ## state would hand to the solver — the variant-side twin of
  ## `currentSolverPackageDecls`, and it exists for the same reason.
  ##
  ## NLF-M3's property is that a locked variant assignment is a CONSTRAINT
  ## rather than a preference, and those two are indistinguishable in the
  ## solved answer whenever the preference happens to win anyway. They are
  ## distinguishable only in what is handed to the encoder: a `pinnedValue`
  ## that becomes an asserted `variant_assigned` fact, versus a contribution
  ## that becomes a `#minimize` weight over a choice rule.
  ##
  ## Returns a copy; callers cannot mutate the ambient context through it.
  solverVariantDecls()

const SolverDeclarationSitesSuffix* = ".sites"
  ## Appended to the ``REPRO_EMIT_SOLVER_INPUTS`` path to name the file
  ## ``renderSolverDeclarationSites`` is written to. MUST match
  ## ``repro_cli_support.SolverDeclarationSitesSuffix`` (the CLI does not
  ## import this module; see ``SolverInputsEmitEnvVar``).

const UsesResolvedWithoutSiblingSuffix* = ".non-sibling-uses"
  ## Appended to the ``REPRO_EMIT_SOLVER_INPUTS`` path to name the file
  ## ``renderUsesResolvedWithoutSibling`` is written to. MUST match
  ## ``repro_cli_support.UsesResolvedWithoutSiblingSuffix``.

proc renderSolverDeclarationSites*(): string =
  ## One ``<parent package>\t<site>[\t<sibling recipe file>…]`` line per
  ## parent package in the pending
  ## registry, sorted by package. A package registered from several sites
  ## reports the strongest claim to being the project's own: the root recipe
  ## over anything else, and any macro-declared site over ``sdsUnknown`` —
  ## so the cross-repo statement is made only when no registration of the
  ## package came from the recipe being evaluated.
  proc strength(site: SolverDeclarationSite): int =
    case site
    of sdsRootRecipe: 2
    of sdsSiblingRecipe, sdsLibraryModule: 1
    of sdsUnknown: 0
  var sites = initTable[string, SolverDeclarationSite]()
  # Every sibling RECIPE file that registered an edge of the package, in
  # first-seen order. Appended to the line as further tab-separated fields:
  # the lock fold uses them to recognise a package a sibling's provider
  # carries only because it imported a checkout of the ROOT through a
  # ``uses:`` back-edge, which the root's own recipe already declares.
  var files = initTable[string, seq[string]]()
  for entry in pendingSolverPackages:
    if entry.parentPackage notin sites or
        strength(entry.declarationSite) >
          strength(sites[entry.parentPackage]):
      sites[entry.parentPackage] = entry.declarationSite
    if entry.declarationSite == sdsSiblingRecipe and
        entry.declarationFile.len > 0:
      var known = files.getOrDefault(entry.parentPackage)
      if entry.declarationFile notin known:
        known.add(entry.declarationFile)
        files[entry.parentPackage] = known
  var names: seq[string] = @[]
  for name in sites.keys: names.add(name)
  names.sort()
  for name in names:
    result.add(name & "\t" & $sites[name])
    if sites[name] == sdsSiblingRecipe:
      for file in files.getOrDefault(name):
        result.add("\t" & file)
    result.add("\n")

proc emitSolverInputsIfRequested(variants: openArray[VariantDecl];
                                 packages: openArray[PackageDecl]) =
  ## MO-12 — if ``REPRO_EMIT_SOLVER_INPUTS`` is set, write the just-solved
  ## inputs as explain-fixture text. Best-effort: a write failure never
  ## disturbs the build (the lock-refresh caller falls back to the sidecar).
  let emitPath = getEnv(SolverInputsEmitEnvVar)
  if emitPath.len == 0:
    return
  try:
    writeFile(emitPath, renderSolverInputsFixture(variants, packages))
  except CatchableError:
    discard
  # Beside the fixture, NOT in it: where each parent package was declared
  # (`SolverDeclarationSite`). The fixture text is what `inputs_digest` is
  # taken over, and a diagnostic-only fact must not move it. `repro lock
  # refresh --repin` reads this to say, in a held pin's `ELockConflict`,
  # whether the declaring package is a cross-repo producer — the same
  # statement the build's conflict makes from the registry directly.
  try:
    writeFile(emitPath & SolverDeclarationSitesSuffix,
      renderSolverDeclarationSites())
  except CatchableError:
    discard
  # Also beside the fixture, and for the same reason: which selectors the
  # macro resolved without their sibling is a resolution fact, not a solver
  # input.
  try:
    writeFile(emitPath & UsesResolvedWithoutSiblingSuffix,
      renderUsesResolvedWithoutSibling())
  except CatchableError:
    discard

var solvedPrograms {.threadvar.}: Table[string, UnifiedSolution]
  ## In-process memo of ``runUnifiedSolve``: the ASP program clingo was given,
  ## mapped to the solution it produced. Never persisted and never shared
  ## between processes.
  ##
  ## WHY THE KEY IS THE PROGRAM TEXT. ``solve`` derives every byte of a
  ## successful ``UnifiedSolution`` from ``encodeUnified(variants, packages)``
  ## and nothing else: clingo runs with default arguments and no seed
  ## (`Named-Lock-Files.md` §1.1 measured that), and the parse reads only the
  ## model. The program is therefore a key that covers everything the solve
  ## reads by construction. The rendered solver-inputs fixture that
  ## ``inputs_digest`` is taken over would be the cheaper key, but it is a
  ## projection: it does not render ``PackageDecl.variants``, so two inputs
  ## differing only there would collide. A registry that grows between calls
  ## grows the program, so a grown registry is a miss.
  ##
  ## WHAT IT SAVES. Each ``package`` block re-arms the module-init solve, and
  ## the per-consumer ``include`` shims turn a recipe's dependency DAG into a
  ## tree of copies, each re-registering edges the registry already holds
  ## (``registerSolverDependency`` deduplicates them). The re-armed solve then
  ## runs over a byte-identical program. The 2026-11-07 diagnosis
  ## (reprobuild-pm issue
  ## `2026-11-07-test-binaries-pay-minutes-of-module-init-before-any-case-runs`)
  ## counted 622 solves in `test_kwin_source` over about 110 distinct
  ## registries.
  ##
  ## Only successful solves are memoised. ``EUnsatisfiable`` is raised from a
  ## fresh solve every time, so its message — which carries the unsat core —
  ## is built by the path that has always built it.

var unifiedSolveRuns {.threadvar.}: int
var unifiedSolveMemoHits {.threadvar.}: int

proc unifiedSolveCount*(): int =
  ## How many times this thread drove clingo for a unified solve. A memo hit
  ## does not count. Test-facing: it is how a test asserts that a path did NOT
  ## solve, which a timing cannot show.
  unifiedSolveRuns

proc unifiedSolveMemoHitCount*(): int =
  ## How many unified solves this thread answered from the in-process memo.
  unifiedSolveMemoHits

proc resetUnifiedSolveMemo*() =
  ## Drop the memo and zero both counters. Test-facing. Correctness never
  ## needs it — an entry is a pure function of its key — which is why
  ## ``resetVariantState`` leaves the memo alone.
  solvedPrograms = initTable[string, UnifiedSolution]()
  unifiedSolveRuns = 0
  unifiedSolveMemoHits = 0

proc memoisedSolve(variants: openArray[VariantDecl];
                   packages: openArray[PackageDecl]): UnifiedSolution =
  let program = encodeUnified(variants, packages)
  if program in solvedPrograms:
    inc unifiedSolveMemoHits
    return solvedPrograms[program]
  inc unifiedSolveRuns
  result = solve(variants, packages)
  solvedPrograms[program] = result

proc runUnifiedSolve(applyTo: ConfigContext) =
  ## The solve half of ``finalizeVariants`` — build the solver inputs from the
  ## ambient variant context plus the pending dependency registry, drive
  ## clingo once, and cache the answer. An identical earlier solve in this
  ## process answers from ``solvedPrograms`` instead of clingo.
  ##
  ## Hoisted out of ``finalizeVariants`` so the deferred module-init path
  ## (``finalizeVariantsAtModuleInit`` / ``ensureUnifiedSolution`` below) runs
  ## the IDENTICAL solve rather than a second copy of it that could drift.
  ##
  ## ``applyTo`` is the context the chosen variant values are written back to,
  ## or ``nil`` when there is none (the package-only case).
  let variants = solverVariantDecls()
  var parentSet: seq[string] = @[]
  for entry in pendingSolverPackages:
    if entry.parentPackage notin parentSet:
      parentSet.add(entry.parentPackage)
  let packages = buildPackageDecls(parentSet)

  # Drive the solver. When neither variants nor packages are present
  # we skip the call entirely — the solver has nothing to do and the
  # priority-lattice fallback in the caller handles the degenerate case.
  if variants.len == 0 and packages.len == 0:
    return
  try:
    let sol = memoisedSolve(variants, packages)
    lastUnifiedSolution = sol
    hasUnifiedSolution = true
    # MO-12 — surface the EXACT inputs this solve consumed to the lock-
    # refresh caller when it asked for them (env-var gated; no-op otherwise).
    emitSolverInputsIfRequested(variants, packages)
    if not applyTo.isNil:
      applySolverAssignments(applyTo, sol.variants)
  except EUnsatisfiable:
    # Re-raise the structured unsat error unchanged: its message already
    # names the minimal core (``solve`` renders it in), and that message is
    # what reaches the operator when this raise ends a recipe's module init.
    hasUnifiedSolution = false
    raise

proc finalizeVariants*() =
  ## Spec-Implementation M2d: finalize the ambient variant context by
  ## driving the unified ASP solver from ``repro_solver``. M1's
  ## priority-lattice-only path is REPLACED for solver-participating
  ## nodes — the priority bands now flow into the solver as
  ## ``contribution`` weights and the solver picks the best value per
  ## its global optimization. After this proc returns, every declared
  ## variant's ``.value`` returns the solver-chosen ``T``, and
  ## ``chosenVersion(pkg)`` returns the solver-chosen version per
  ## package.
  ##
  ## When NO variant is declared (the ambient context is nil) the call
  ## is a no-op so packages without a ``config:`` block continue to
  ## work. When the context is finalized already we also no-op so the
  ## call is idempotent on re-entry.
  ##
  ## The solver runs even when only packages are declared (no
  ## variants): the unified solver concretizes packages alone in that
  ## case. The ``ConditionalGate`` plumbing means a variant-gated
  ## ``uses:`` arm only contributes when the gating variant resolves
  ## to the trigger value, which keeps the variant-feature-flag
  ## fixture's ``if enableTLS.value: "openssl ..."`` arm working
  ## end-to-end through the solver.
  let ctxPresent = not ambientVariantContext.isNil and
    ambientVariantContext.state != ccsFinalized

  # An explicit finalize supersedes any deferred module-init solve: the
  # solve below consumes the same (cumulative) registry the deferred one
  # would have.
  moduleInitSolveDeferred = false

  # Build the solver inputs and solve. Variants come from the ambient
  # context (if any); package decls come from the pending dependency
  # registry that the ``package`` macro populated immediately after
  # ``registerPackageDef``.
  runUnifiedSolve(if ctxPresent: ambientVariantContext else: nil)

  if ctxPresent:
    let ctx = ambientVariantContext
    # Run the priority-lattice resolver for any nodes the solver did NOT
    # write to (plain Configurables that share the ambient context, or
    # variant kinds the solver path skipped). The lattice resolver is a
    # no-op for nodes whose ``resolved`` flag we already set, so this
    # double-pass is safe.
    ctx.finalize()
    # Pop the ambient context off the thread-local stack so subsequent
    # explicit ``evalConfig:`` blocks see a clean slate. Idempotent: if
    # another context was pushed on top after ours we leave it alone.
    if tryCurrentContext() == ctx:
      discard popContext()

proc finalizeVariantsAtModuleInit*() =
  ## The module-scope spelling of ``finalizeVariants`` — the call the
  ## ``package`` macro emits at the end of every lowered package block.
  ##
  ## Identical to ``finalizeVariants`` in everything it makes OBSERVABLE, and
  ## different in exactly one thing: when this package block declared no
  ## variants, the solve is not run here but OWED, and the first read of the
  ## solved answer (``chosenVersion`` / ``lastSolverSolution`` /
  ## ``hasSolverSolution``, via ``ensureUnifiedSolution``) pays it.
  ##
  ## The deferral is sound because a package block with no variants has nothing
  ## to write the solved values BACK to: with ``ctxPresent`` false the whole of
  ## ``finalizeVariants`` reduces to "solve, cache the answer in
  ## ``lastUnifiedSolution``, and return" — and that cache is overwritten by the
  ## next package block's finalize before anything can read it. Deferring turns
  ## one-solve-per-imported-recipe into one-solve-per-read, over the SAME
  ## cumulative registry, so the answer a reader gets is the answer the LAST
  ## module-init solve would have produced.
  ##
  ## Two cases keep the eager behaviour verbatim:
  ##
  ## * ``ctxPresent`` — this block declared variants, so the solve must run now
  ##   to assign them and to finalize + pop the ambient context.
  ## * ``REPRO_EMIT_SOLVER_INPUTS`` set — ``repro lock refresh`` compiles the
  ##   recipe to a provider binary and runs it PRECISELY for the module-init
  ##   solve's emitted inputs (``repro_cli_support.solverInputsFromCompiledProvider``:
  ##   "a manifest request provisions no tools and builds nothing"), so under
  ##   that env var the module-init solve IS the observable effect and may not
  ##   be deferred.
  ##
  ## ``finalizeVariants`` itself is unchanged and stays eager: it is the
  ## spelling unit tests call directly, and they rely on it raising
  ## ``EUnsatisfiable`` / ``ELockConflict`` at the call
  ## (``t_unsatisfiable_lock_reports_conflict.nim:97-99`` does exactly that,
  ## with no ambient context).
  let ctxPresent = not ambientVariantContext.isNil and
    ambientVariantContext.state != ccsFinalized
  if ctxPresent or getEnv(SolverInputsEmitEnvVar).len > 0:
    finalizeVariants()
  else:
    moduleInitSolveDeferred = true

proc ensureUnifiedSolution() =
  ## Pay any solve that ``finalizeVariantsAtModuleInit`` deferred. A no-op when
  ## none is owed, so a reader on the eager path costs nothing.
  ##
  ## The debt is cleared BEFORE the solve runs, so a solve that raises
  ## (``ELockConflict`` from the lock-vs-declaration check, ``EUnsatisfiable``
  ## from clingo) is never retried: the first read reports the real refusal and
  ## a second read reports ``EPackageNotResolved``. That is deliberate — a
  ## retry would re-run a solve already known to fail, once per read — and it
  ## is not a path anything in the tree takes, because eagerly the same raise
  ## happened at module init and ended the process before a second read could
  ## exist. ``t_module_init_solve_is_deferred_to_first_read`` holds the line.
  ##
  ## Because the solve now runs at the read rather than at module init, it also
  ## sees dependencies registered in between — ``registerPackageNativeTool``
  ## (``packaging/runtime_contract``) registers from inside a ``build:`` body.
  ## The registry is monotonic, so this only ever widens the answer: every
  ## package the module-init solve would have seen is still in it.
  if not moduleInitSolveDeferred:
    return
  moduleInitSolveDeferred = false
  runUnifiedSolve(nil)

proc solvedAnswerMayAssignAny*(names: openArray[string]): bool =
  ## Whether reading the solved answer (``hasSolverSolution`` /
  ## ``lastSolverSolution``) could yield an assignment for any variant in
  ## ``names``. A reader that wants only those variants may skip the read when
  ## this is false: it would pay a solve whose answer cannot contain them.
  ##
  ## True when no module-init solve is owed, because the read is then a cache
  ## lookup and costs nothing. When one IS owed, the solve would read
  ## ``solverVariantDecls()`` — the open ambient context plus develop
  ## siblings' declarations — and the solver assigns only variants some
  ## declaration names, so the question is whether any of those declarations
  ## carries one of ``names``. A governing lock pin does not change that:
  ## ``lockedValueFor`` pins only a declared variant.
  ##
  ## The develop half walks names without building declarations, because
  ## ``developVariantDecls`` resolves lock pins and may raise; a pin cannot add
  ## a name, so the names alone answer the question.
  if not moduleInitSolveDeferred:
    return true
  if not ambientVariantContext.isNil and
      ambientVariantContext.state != ccsFinalized:
    for node in ambientVariantContext.nodes:
      if node.solverParticipating and node.scopeDerivedName in names:
        return true
  var seen: seq[string] = @[]
  for entry in pendingSolverPackages:
    if entry.depPackage in seen: continue
    seen.add(entry.depPackage)
    let developed = developSourceFor(entry.depPackage)
    if developed.isNone: continue
    for declared in developed.get().variants:
      if qualifiedVariantName(entry.depPackage, declared.name) in names:
        return true
  false

proc chosenVersion*(packageName: string): string =
  ## Spec-Implementation M2d: return the solver-chosen version for the
  ## named package. Raises ``EPackageNotResolved`` when called before
  ## ``finalizeVariants()`` has run, or when the named package is not
  ## in the solver's solved set.
  ##
  ## ``uses:`` resolution paths and provisioning catalog lookups
  ## consume this accessor to materialize the concrete version after
  ## the solve completes.
  ensureUnifiedSolution()
  if not hasUnifiedSolution:
    raise newException(EPackageNotResolved,
      "chosenVersion('" & packageName & "') read before " &
      "finalizeVariants — call finalizeVariants() first or guard the " &
      "read with a phase-ordering check")
  if packageName notin lastUnifiedSolution.packages:
    raise newException(EPackageNotResolved,
      "package '" & packageName & "' is not in the solver's solved " &
      "set — check that the package appears in the active uses: " &
      "section (and that any conditional arm gating it is active)")
  lastUnifiedSolution.packages[packageName]

proc lastSolverSolution*(): UnifiedSolution =
  ## Diagnostic accessor for the most recently computed
  ## ``UnifiedSolution``. Returns an empty solution before
  ## ``finalizeVariants()`` runs. Tests consume this to verify the
  ## solver actually ran and that the assignment matches expectations.
  ensureUnifiedSolution()
  lastUnifiedSolution

proc hasSolverSolution*(): bool =
  ## True iff ``finalizeVariants()`` has driven the solver to
  ## completion. False before finalize or after a ``resetVariantState``.
  ensureUnifiedSolution()
  hasUnifiedSolution

proc variantNodeOf[T](c: Configurable[T]): ConfigurableNode =
  let ctx = currentVariantContext()
  if ctx.isNil:
    raise newException(ENoContext,
      "no ambient variant context — declare the variant via " &
      "`variant: T = default` inside a package `config:` block")
  ctx.nodeOf(c.id)

proc value*[T](c: Configurable[T]): T =
  ## Return the resolved variant value. Raises ``EVariantNotResolved``
  ## when the ambient variant context has not yet been finalised; the
  ## diagnostic names the violated phase ordering per
  ## ``Configurable-System.md`` §"Static-Value Contract".
  ##
  ## When the configurable is NOT a variant (no ``solverParticipating``
  ## tag) the call raises ``ENotAVariant`` so authors do not silently
  ## blend the variant-specific accessor onto a plain Configurable.
  let ctx = currentVariantContext()
  if ctx.isNil:
    raise newException(EVariantNotResolved,
      "variant.value read before any variant context exists — " &
      "ensure the package's `config:` block has been evaluated " &
      "before `build:` reads the variant")
  if ctx.state != ccsFinalized:
    raise newException(EVariantNotResolved,
      "variant.value read before finalize — recipe code at " &
      "graph emission time (stage 4) requires the variant context " &
      "to have completed `evalConfig` finalisation (stage 2/3)")
  let node = ctx.nodeOf(c.id)
  if not node.solverParticipating:
    raise newException(ENotAVariant,
      "Configurable '" & node.scopeDerivedName & "' is not a variant; " &
      "use `read(ctx, c)` for plain Configurables")
  unwrapValue[T](node.resolvedVal)

proc isSolverParticipating*[T](c: Configurable[T]): bool =
  ## Whether the underlying node carries the variant tag. Test helpers
  ## consume this to verify the declaration surface lands the tag
  ## correctly.
  let ctx = currentVariantContext()
  if ctx.isNil: return false
  let node = ctx.nodeOf(c.id)
  node.solverParticipating

proc variantContributions*[T](c: Configurable[T]): seq[Contribution] =
  ## Expose the variant's contribution list for test assertions. The
  ## list preserves declaration order; callers should inspect priority
  ## bands rather than positional offsets.
  let ctx = currentVariantContext()
  if ctx.isNil: return @[]
  ctx.nodeOf(c.id).contributions

proc variantsFinalized*(): bool =
  ## True iff the ambient variant context has been finalised. Used by
  ## diagnostic helpers and by tests asserting the finalize lifecycle.
  let ctx = currentVariantContext()
  not ctx.isNil and ctx.state == ccsFinalized
