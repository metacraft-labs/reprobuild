## Project-DSL-Composition M5 — cross-project edge references.
##
## Ported from the v8 prototype's `intended/reprobuild.nim` (lines
## 1085-1346). Three pieces:
##
##   1. Compile-time `uses:` registry + cycle detection.
##   2. Top-level `build:` binding collection (the `let foo = ...`
##      shapes whose RHS becomes a public member of `<package>.build`).
##   3. Storage / accessor-template / instrumentation code generators.
##
## The shapes mirror v8 verbatim where Nim semantics let us; the
## differences are flagged inline.

type
  CrossProjectBuildBinding = object
    ## One top-level `let`/`var` binding inside a producer's `build:`
    ## block.
    name: string
    rhs: NimNode
    typeAnnot: NimNode

# ---------------------------------------------------------------------------
# Compile-time uses-registry + cycle detection (v8 lines 1085-1132).
# ---------------------------------------------------------------------------

var crossProjectUsesRegistry {.compileTime.}:
    seq[tuple[name: string; uses: seq[string]]] = @[]

proc lookupUsesForPackage(name: string): seq[string] {.compileTime.} =
  for entry in crossProjectUsesRegistry:
    if entry.name == name:
      return entry.uses
  return @[]

proc transitivelyUses(name, target: string;
                      seen: var seq[string]): bool {.compileTime.} =
  if name in seen:
    return false
  seen.add name
  for u in lookupUsesForPackage(name):
    if u == target:
      return true
    if transitivelyUses(u, target, seen):
      return true
  return false

proc registerCrossProjectUses(packageName: string;
                              usesList: seq[string]) {.compileTime.} =
  for i in 0 ..< crossProjectUsesRegistry.len:
    if crossProjectUsesRegistry[i].name == packageName:
      crossProjectUsesRegistry[i] = (packageName, usesList)
      return
  crossProjectUsesRegistry.add (packageName, usesList)

proc detectCrossProjectCycle(packageName: string;
                             usesList: seq[string]): string {.compileTime.} =
  ## Non-empty string == cycle detected. v8 error wording preserved.
  for u in usesList:
    var seen: seq[string] = @[]
    if transitivelyUses(u, packageName, seen):
      return "cross-project build-reference cycle detected: '" &
        packageName & "' uses '" & u & "', which transitively uses '" &
        packageName & "'. Break the cycle by inlining one side's edges " &
        "or factoring the shared bindings into a third package."
  return ""

# ---------------------------------------------------------------------------
# Build references are restricted to projects named in `uses:`
# (Project-Composition-And-Edge-References.md §"Workspace-graph
# implications"; Project-DSL-Composition M3 item 5).
#
# A Nim import is enough to make a producer's accessor templates visible, so
# visibility cannot be the gate: a consumer that imported the producer's
# module without declaring it in `uses:` read its bindings, and the
# reference bypassed the registry the cycle check above walks. The gate is
# instead a capability the consumer's own `package` macro hands out. It
# rewrites each `<project>.build.<binding>` chain in its body whose
# `<project>` is one of its declared uses into
# `reproUsesAuthorizedBuild(<project>.build, "<selector>").<binding>`, which
# turns the handle into `UsesAuthorizedBuild[...]` when its package is that
# selector, the only receiver an accessor
# reads from. The accessor on the plain `PackageBuild[...]` handle is a
# compile error naming the missing entry, so every reference the rewrite did
# not authorize -- one in a package without the entry, one in a helper module
# or a template expanded from one, one outside any package -- fails where it
# is written.
# ---------------------------------------------------------------------------

proc crossProjectDeclaredUses(pkg: PackageDef;
                              consumerSourceFile: string): seq[string] =
  ## The selectors this package's build references may name: its `uses:`
  ## entries, minus those an explicit `usesImportPath` takes (they import a
  ## contract module, not the project's recipe, so they are no build
  ## reference and cannot close a cycle; a recipe names the other side of a
  ## mutual dependency that way, Unified-Locking-And-Hooks.md §14.9).
  ##
  ## The same set feeds the cycle check and the reference gate, which is
  ## what keeps the registry complete: a reference is authorized exactly
  ## when its project is in the registry entry the cycle check walks.
  let contracted = explicitlyContractedSelectors(pkg, consumerSourceFile)
  result = @[]
  for u in pkg.toolUses:
    if u.packageSelector.len > 0 and u.packageSelector notin contracted and
        u.packageSelector notin result:
      result.add(u.packageSelector)

proc namesDeclaredUse(head: NimNode; declaredUses: seq[string]): string =
  ## The selector of `declaredUses` whose value identifier `head` -- the
  ## `<project>` of a `<project>.build` chain -- spells, or "" when none. A selector that is a Nim
  ## identifier is reached by its own name; any selector also by the
  ## sanitized identifier the producer's const carries
  ## (`packageValueIdent`, e.g. `pkg_method` for `"method"`). `eqIdent`
  ## compares the way Nim resolves the identifier (style-insensitively).
  if head.kind notin {nnkIdent, nnkSym, nnkAccQuoted}:
    return ""
  for selector in declaredUses:
    if selector.isNimIdentifier and head.eqIdent(selector):
      return selector
    if head.eqIdent(packageValueIdent(selector)):
      return selector
  return ""

proc authorizeDeclaredBuildReferences(node: NimNode;
                                      declaredUses: seq[string]) =
  ## Rewrite, IN PLACE, every `<project>.build.<binding>` chain under `node`
  ## whose `<project>` names one of `declaredUses` into
  ## `reproUsesAuthorizedBuild(<project>.build, "<selector>").<binding>`.
  ##
  ## The selector rides along because the match is by spelling: the name
  ## written before `.build` need not resolve to that project's const (a
  ## local `let producer = other` shadows it). `reproUsesAuthorizedBuild`
  ## authorizes only when the handle's package IS the selector, so a
  ## shadowing name yields the plain handle and the refusal names the
  ## project actually read.
  ##
  ## In place because the package macro's many walkers each copy the body
  ## from the one tree: rewriting it before they run means every lowering
  ## (the builder proc, lifted `for` procs, artifact build bodies, the
  ## cross-project storage `typeof`) carries the authorized form, with no
  ## walker able to miss it.
  ##
  ## Only the full chain is rewritten. `<project>.build` alone (a
  ## `let b = producer.build`) stays the plain handle, so reading a binding
  ## through it later is refused: the authorization does not outlive the
  ## expression the macro saw. A call `<x>.build(...)` -- a typed-tool
  ## subcommand -- has a call node, not a dot expression, under the outer
  ## dot, and is never matched.
  for i in 0 ..< node.len:
    let child = node[i]
    if child.kind == nnkDotExpr and child.len == 2 and
        child[0].kind == nnkDotExpr and child[0].len == 2 and
        child[0][1].kind in {nnkIdent, nnkSym} and
        child[0][1].eqIdent("build"):
      let selector = namesDeclaredUse(child[0][0], declaredUses)
      if selector.len > 0:
        child[0] = newCall(ident("reproUsesAuthorizedBuild"), child[0],
          newLit(selector))
    authorizeDeclaredBuildReferences(child, declaredUses)

proc undeclaredUsesBuildReferenceMessage(producer, binding: string): string =
  "build reference '" & producer & ".build." & binding & "' names project '" &
    producer & "', which is not in the `uses:` of the package whose body " &
    "contains it. Add `uses: \"" & producer & "\"` to that package. A " &
    "build reference compiles only when written in the body of a package " &
    "that names its project in `uses:`; importing the producer's module, " &
    "or reaching the reference through a helper module, does not " &
    "authorize it."

macro reproUndeclaredUsesBuildReference*(site: typed;
                                         producer, binding: static string):
                                         untyped =
  ## The accessor overload on the unauthorized `PackageBuild[...]` handle
  ## expands to this. It fails at `site`, the reading expression.
  error(undeclaredUsesBuildReferenceMessage(producer, binding), site)

# ---------------------------------------------------------------------------
# Top-level binding collection (v8 lines 1162-1225).
# ---------------------------------------------------------------------------

proc sanitizeIdentJoin(parts: varargs[string]): string =
  ## Join idents with `_` while replacing consecutive underscores and
  ## leading-underscore segments so the result is a valid Nim ident.
  ## Bindings authored as `_t_engine_x` (leading `_`) flow through
  ## here unchanged in their suffix segment but the JOIN never
  ## produces `__` (which Nim rejects).
  result = ""
  for part in parts:
    if part.len == 0:
      continue
    var cleaned = ""
    var lastWasUnderscore = false
    for ch in part:
      if ch == '_':
        if lastWasUnderscore:
          continue
        cleaned.add(ch)
        lastWasUnderscore = true
      else:
        cleaned.add(ch)
        lastWasUnderscore = false
    if result.len > 0 and (result[^1] == '_' or cleaned[0] == '_'):
      if result[^1] == '_' and cleaned[0] == '_':
        # both — drop the leading underscore on the new part
        result.add(cleaned[1 ..< cleaned.len])
      else:
        result.add(cleaned)
    else:
      if result.len > 0:
        result.add('_')
      result.add(cleaned)

proc composeBindingStorageIdent(packageName, bindingName: string): NimNode =
  ident(sanitizeIdentJoin("composeBindingStorage", packageName, bindingName))

proc composeBindingInitFlagIdent(packageName, bindingName: string): NimNode =
  ## M3-reviewer carry-forward: paired initialisation flag so the
  ## accessor can raise a clear "producer hasn't run yet" error.
  ident(sanitizeIdentJoin("composeBindingInit", packageName, bindingName))

proc collectBuildBindingsFromBody(body: NimNode;
                                  bindings: var seq[CrossProjectBuildBinding]) =
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    if stmt.kind in {nnkLetSection, nnkVarSection}:
      for defn in stmt:
        if defn.kind != nnkIdentDefs:
          continue
        let rhs = defn[^1]
        if rhs.kind == nnkEmpty:
          continue
        let typeNode = defn[^2]
        let annot =
          if typeNode.kind == nnkEmpty: nil
          else: typeNode.copyNimTree()
        for j in 0 ..< defn.len - 2:
          let nameNode = defn[j]
          let identNode =
            case nameNode.kind
            of nnkPragmaExpr: nameNode[0]
            of nnkPostfix: nameNode[1]
            else: nameNode
          if identNode.kind in {nnkIdent, nnkSym}:
            bindings.add CrossProjectBuildBinding(
              name: $identNode,
              rhs: rhs.copyNimTree(),
              typeAnnot: annot)

proc referencesAnyIdent(node: NimNode; names: seq[string]): bool =
  ## True if `node` contains a free identifier whose name is in `names`.
  ## Used to detect a binding RHS that reads a SIBLING build-local
  ## binding (e.g. ``deps = @[binary.id]`` referencing the earlier
  ## ``let binary = ...``).
  if node.kind in {nnkIdent, nnkSym}:
    return $node in names
  for child in node:
    if referencesAnyIdent(child, names):
      return true
  return false

proc dropSiblingReferencingBindings(bindings: seq[CrossProjectBuildBinding]):
                                    seq[CrossProjectBuildBinding] =
  ## A non-annotated binding becomes a module-level cross-project storage
  ## var via ``var <storage>*: typeof(<rhs>)`` guarded by
  ## ``when compiles(typeof(<rhs>))`` (see ``generatedCrossProjectStorage``).
  ## That ``typeof`` is evaluated at MODULE scope. If the RHS reads a
  ## SIBLING build-local binding by name, that name does NOT resolve to
  ## the build-local ``let`` at module scope — instead it resolves to the
  ## sibling's own accessor template (``template <name>*(b: PackageBuild
  ## [...]): auto``). Forcing the ``auto`` return type of that accessor
  ## from inside the ``typeof`` re-enters template expansion without a
  ## terminating base case, so Nim aborts with "template instantiation
  ## too nested" (the runaway surfaces wherever the slicing methods that
  ## the accessor's body reaches bottom out — e.g. ``package_result``).
  ## ``compiles`` does not rescue this: the cycle happens *during* the
  ## ``typeof`` elaboration, not as a clean, catchable compile failure.
  ##
  ## Such a binding cannot back a module-level storage var anyway (its
  ## RHS is only meaningful inside the build block where the sibling
  ## ``let`` is live), so we exclude it from the cross-project set. It
  ## stays an ordinary build-local ``let`` — still preserved verbatim by
  ## the lowered builder and the init-time body splice — it just isn't
  ## reachable as ``<pkg>.build.<binding>``. Annotated bindings are kept:
  ## their storage var is emitted from the annotation, so the RHS is never
  ## evaluated at module scope and the runaway expansion cannot arise.
  var names: seq[string] = @[]
  for b in bindings:
    names.add b.name
  result = @[]
  for b in bindings:
    if b.typeAnnot == nil and referencesAnyIdent(b.rhs, names):
      continue
    result.add b

proc collectTopLevelBuildBindings(body: NimNode):
                                  seq[CrossProjectBuildBinding] =
  result = @[]
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    if stmt.kind in {nnkCall, nnkCommand} and
       stmt.len >= 2 and
       stmt[0].kind in {nnkIdent, nnkSym} and
       $stmt[0] == "build" and
       stmt[^1].kind == nnkStmtList:
      collectBuildBindingsFromBody(stmt[^1], result)
  result = dropSiblingReferencingBindings(result)

# ---------------------------------------------------------------------------
# Emission helpers (v8 lines 1227-1346).
# ---------------------------------------------------------------------------

proc generatedCrossProjectStorage(packageName: string;
                                  bindings: openArray[CrossProjectBuildBinding]):
                                  NimNode =
  ## One module-level `var` per binding plus an init-flag, both exported.
  result = newStmtList()
  for binding in bindings:
    let storageIdent = composeBindingStorageIdent(packageName, binding.name)
    let initIdent = composeBindingInitFlagIdent(packageName, binding.name)
    if binding.typeAnnot != nil:
      # An explicit type annotation is resolvable at module scope without
      # evaluating the RHS, so the storage var can always be emitted.
      let annot = binding.typeAnnot.copyNimTree()
      result.add quote do:
        var `storageIdent`*: `annot`
        var `initIdent`* {.used.}: bool = false
    else:
      # No annotation: we must infer the type from the RHS via
      # `typeof`. The RHS is evaluated HERE at module scope, where
      # `build:`-block-local helpers (templates/procs defined inside the
      # block) and sibling build-local bindings are NOT visible. If the
      # type does not resolve here, the binding cannot back a
      # module-level cross-project storage var — so we skip the storage
      # entirely rather than emit an `undeclared identifier` hard error.
      # Such a binding stays a plain build-local `let` (still preserved
      # by the lowered builder); it just isn't reachable as
      # `<pkg>.build.<binding>`. The paired accessor template and the
      # storage-write splice both key off `when declared(<storageIdent>)`
      # so they consistently skip when the storage is absent.
      let rhs = binding.rhs.copyNimTree()
      result.add quote do:
        when compiles(typeof(`rhs`)):
          var `storageIdent`*: typeof(`rhs`)
          var `initIdent`* {.used.}: bool = false

proc generatedCrossProjectPackageConst(packageName: string;
                                       bindings:
                                         openArray[CrossProjectBuildBinding];
                                       perPackageConstAlreadyEmitted: bool;
                                       legacyPackageTypeIdent: NimNode):
                                       NimNode =
  ## Emit one of two shapes:
  ##
  ## 1. **Legacy const claimed the ident** (the common production case —
  ##    `wrapperCode` always emits `const <pkg>* = <Title>Package()`).
  ##    We can NOT shadow that const. Instead emit a bridging template
  ##    that lets `<pkg>.build` resolve to `PackageBuild["<pkg>"]`:
  ##
  ##        template build*(p: `legacyType`): PackageBuild["<pkg>"] =
  ##          PackageBuild["<pkg>"]()
  ##
  ##    The per-binding accessor templates (emitted via
  ##    `generatedCrossProjectAccessors`) dispatch on
  ##    `PackageBuild[name]` so the chain `<pkg>.build.<binding>`
  ##    type-checks end-to-end.
  ##
  ## 2. **No legacy const** (package has no executables / commands):
  ##    emit the v8-shape const directly.
  if bindings.len == 0:
    return newStmtList()
  let packageLit = newLit(packageName)
  if perPackageConstAlreadyEmitted:
    let legacyType = legacyPackageTypeIdent.copyNimTree()
    return quote do:
      template build*(p: `legacyType`): PackageBuild[`packageLit`] =
        PackageBuild[`packageLit`]()
  # A package name is a selector string and need not be a Nim identifier
  # (``package "7zip":``, ``package "nil":``); such a name gets the same
  # sanitized value identifier the legacy const path emits
  # (``packageValueIdent``). ``isNimIdentifier``, not
  # ``strutils.validIdentifier``, decides: the latter accepts a keyword.
  let packageIdent =
    if packageName.isNimIdentifier: ident(packageName)
    else: ident(packageValueIdent(packageName))
  result = quote do:
    const `packageIdent`* {.inject.}: Package[`packageLit`] =
      Package[`packageLit`]()

proc generatedCrossProjectAccessors(packageName: string;
                                    bindings:
                                      openArray[CrossProjectBuildBinding]):
                                    NimNode =
  ## Per-binding accessor template — `<pkgName>.build.<binding>` resolves
  ## via Nim method-call syntax: `<pkgName>` is `Package[name]`,
  ## `.build` returns `PackageBuild[name]` (prelude template), and
  ## `<binding>` matches a template overloaded on `PackageBuild[name]`.
  ##
  ## Build-order guard (M3-reviewer carry-forward): the template body
  ## checks the init flag and raises a clear error if the consumer
  ## tries to read before the producer's builder ran.
  result = newStmtList()
  for binding in bindings:
    let templateIdent = ident(binding.name)
    let storageIdent = composeBindingStorageIdent(packageName, binding.name)
    let initIdent = composeBindingInitFlagIdent(packageName, binding.name)
    let packageLit = newLit(packageName)
    let bindingLit = newLit(binding.name)
    # Gate the accessor on the storage var actually existing: a
    # non-annotated binding whose RHS does not type at module scope is
    # not exposed (see `generatedCrossProjectStorage`), so its accessor
    # must be skipped too — otherwise it would reference an undeclared
    # `storageIdent`.
    #
    # Two overloads. The one on `UsesAuthorizedBuild` reads; only the
    # consumer's `package` macro produces that receiver, for a project in
    # its `uses:` (`authorizeDeclaredBuildReferences`). The one on the plain
    # `PackageBuild` handle is what every other reference resolves to, and
    # it is a compile error naming the missing `uses:` entry.
    result.add quote do:
      when declared(`storageIdent`):
        template `templateIdent`*(b: UsesAuthorizedBuild[`packageLit`]): auto =
          if not `initIdent`:
            raise newException(ValueError,
              "cross-project build binding '" & `packageLit` & ".build." &
              `bindingLit` & "' read before producer build: block ran. " &
              "Ensure '" & `packageLit` & "' is built before the consumer.")
          `storageIdent`
        template `templateIdent`*(b: PackageBuild[`packageLit`]): untyped =
          reproUndeclaredUsesBuildReference(b, `packageLit`, `bindingLit`)

proc instrumentBuildBindings(body: NimNode;
                             packageName: string;
                             bindings: openArray[CrossProjectBuildBinding]):
                             NimNode =
  ## Walk the outermost `build:` block(s) and splice a storage-write +
  ## init-flag-set after each top-level `let`/`var` that the collector
  ## picked up. Returns a fresh tree.
  if bindings.len == 0:
    return body.copyNimTree()
  result = body.copyNimTree()
  if result.kind != nnkStmtList:
    return
  var bindingNames: seq[string] = @[]
  for b in bindings:
    bindingNames.add b.name
  for i in 0 ..< result.len:
    let stmt = result[i]
    if stmt.kind in {nnkCall, nnkCommand} and
       stmt.len >= 2 and
       stmt[0].kind in {nnkIdent, nnkSym} and
       $stmt[0] == "build" and
       stmt[^1].kind == nnkStmtList:
      let innerBody = stmt[^1]
      let rewritten = newStmtList()
      for innerStmt in innerBody:
        rewritten.add innerStmt.copyNimTree()
        if innerStmt.kind in {nnkLetSection, nnkVarSection}:
          for defn in innerStmt:
            if defn.kind != nnkIdentDefs:
              continue
            if defn[^1].kind == nnkEmpty:
              continue
            for j in 0 ..< defn.len - 2:
              let nameNode = defn[j]
              let identNode =
                case nameNode.kind
                of nnkPragmaExpr: nameNode[0]
                of nnkPostfix: nameNode[1]
                else: nameNode
              if identNode.kind in {nnkIdent, nnkSym} and
                 $identNode in bindingNames:
                let storageIdent =
                  composeBindingStorageIdent(packageName, $identNode)
                let initIdent =
                  composeBindingInitFlagIdent(packageName, $identNode)
                let valueIdent = ident($identNode)
                # Only write through to the storage var when it exists.
                # `when declared` mirrors the storage-emission decision in
                # `generatedCrossProjectStorage`: bindings that couldn't
                # back a module-level storage var (RHS not typeable at
                # module scope) get no write-through and simply remain
                # ordinary build-local `let`s.
                rewritten.add quote do:
                  when declared(`storageIdent`):
                    `storageIdent` = `valueIdent`
                    `initIdent` = true
      stmt[^1] = rewritten

# ---------------------------------------------------------------------------
# Body-preservation walker (M5 in-place transform — minimal viable shape).
#
# v8's `transformPackageBody` lowers known DSL keywords (executable,
# library, files, service, build:, versions, config) into staged-primitive
# calls AND preserves unknown nodes verbatim. The production DSL today
# uses `parsePackageDef` (data extraction) + `buildCode` (synthesised
# proc with `collectBuildStatements`) for the lowered output. Unknown
# top-level nodes (top-level echo, top-level let outside build:, raw
# Nim) are silently dropped.
#
# The minimum-viable production port (this proc): emit the unknown
# top-level statements alongside the existing generated code so they
# survive expansion. We do NOT yet rewrite known DSL keywords here —
# `parsePackageDef` + `buildCode` still produce the lowered output for
# those. The two emissions COEXIST; that's the "add-alongside" strategy
# the M5 milestone notes flag as pragmatic.
# ---------------------------------------------------------------------------

proc isKnownPackageSection(stmt: NimNode): bool =
  if stmt.kind notin {nnkCall, nnkCommand}:
    return false
  if stmt.len < 1:
    return false
  let head = stmt[0]
  if head.kind notin {nnkIdent, nnkSym}:
    return false
  let n = ($head).normalize
  result = n in ["build", "executable", "library", "files", "service",
                 # Producer-side runtime library declaration:
                 #   runtimeLibrary "clingo", dir = runtimeLibDir(plConda)
                 # Must be listed here or `partitionPackageBody` treats it as
                 # ordinary user code and emits it into the preserved body,
                 # where it fails as an undeclared identifier. A member absent
                 # from this list is not silently ignored — it is a compile
                 # error at the call site — so the failure is at least loud.
                 "runtimelibrary",
                 # PMC-1 (Platform-And-Microarchitecture-Constraints): the
                 # package-level ``platforms:`` availability declaration.
                 # Must be listed here or the partition treats it as ordinary
                 # user code and emits `platforms: [windows]` verbatim at
                 # module top level, where `windows` is an undeclared
                 # identifier.
                 "platforms",
                 "devenv", "uses", "usesimportpath", "defaulttoolprovisioning",
                 # ``pinned:`` — lock-pinned siblings that are cloned but not
                 # built against (Unified-Locking-And-Hooks.md §14.2 item 4).
                 # Unlisted, the partition would emit it at module top level
                 # as a call to nothing.
                 "pinned",
                 # A declared-heavy VCS hook stage (``vcsHookAdmission``).
                 "vcshookadmission",
                 "toolprovisioning", "provisioning", "versions", "config",
                 "depends_on", "dependson",
                 # Recipe-Val M8: the ``outputs:`` block declaring
                 # Nix-style package outputs (``$out`` / ``$out-man``
                 # / ``$out-doc`` / ``$out-dev``). One ``output <name>:``
                 # entry per declared output inside the body.
                 "outputs",
                 # DSL-port M9.E: the ``variant <configField>:`` block
                 # drives per-variant ``uses:`` clauses for NDEM1-style
                 # closure selection; the ``validate:`` block declares a
                 # solver-time predicate over the current configurable
                 # values.
                 "variant", "validate",
                 # DSL-port M9.G: the ``bootloader:`` block declares
                 # per-package GRUB metadata for NDEM1 generation-switch
                 # rendering.
                 "bootloader",
                 # DSL-port M9.H: the ``fetch:`` block declares pinned
                 # upstream source metadata (URL + hash + extract) so
                 # from-source recipes can drop their sibling
                 # ``.ps1``/``.sh`` pre-fetch scripts.
                 "fetch",
                 # DSL-port M9.I: per-package convention-layer flag
                 # injection. Each block body is a sequence of string
                 # literals (one per line, no setters) that get appended
                 # to the appropriate channel-specific registry.
                 "mesonoptions", "cmakeflags",
                 "configureflags", "makeflags", "ninjaflags",
                 # DSL-port M9.R.1: package-level dependency declarations
                 # — ``buildDeps:`` (canonical synonym for the legacy
                 # ``uses:`` block), ``nativeBuildDeps:`` (BUILD-platform
                 # tools / code generators), ``runtimeDeps:`` (HOST-
                 # platform runtime / link deps that propagate to
                 # consumers). Each block accepts the same minispec
                 # grammar as ``uses:`` (``"name >=version"``).
                 "builddeps", "nativebuilddeps", "runtimedeps",
                 # DSL-export dependencies: packages whose own ``repro.nim``
                 # defines public symbols this recipe wants in scope. A
                 # SEPARATE category on purpose -- ``uses:`` / ``buildDeps:``
                 # declare TOOLS to provision (the engine resolves them
                 # through PATH / the provisioning catalog and refuses an
                 # unprovisioned name), which is a different question from
                 # "whose DSL constructors do I import". A package can be
                 # either, both, or neither.
                 "dsldeps",
                 # Test-Certificates TC-9b: ``enactCertificatePolicy <p>``,
                 # the repository's choice of shared branch policy. The
                 # ``package`` macro lowers it (``emitEnactedCertificatePolicy``);
                 # left unlisted it would be emitted as a call to nothing.
                 "enactcertificatepolicy",
                 # Shared-Development-Services L5 (§6): the package-level
                 # `environment <name>:` binding set, and the consumer's
                 # `instanceOverrides <package>.<service>:` block (§6.6).
                 # Both MUST be listed here. An unlisted head falls into
                 # the preserved-Nim bucket and is emitted verbatim at
                 # module top level, where `environment dev:` fails as an
                 # undeclared identifier -- loud, but pointing at
                 # generated code rather than at the declaration. Listed,
                 # the L5 walker owns them and every refusal names the
                 # author's own line.
                 "environment", "instanceoverrides",
                 # Shared-Development-Services L8: `contribute:` is a
                 # section for the same reason `environment` is -- absent
                 # from this list it lands in the preserved-Nim bucket
                 # and fails as `undeclared identifier: contribute`,
                 # pointing at generated code rather than at the
                 # author's line.
                 "contribute"]

proc preservedTopLevelNodes(body: NimNode): NimNode =
  ## Collect everything in `body` that is NOT a recognised DSL section.
  ## These get emitted verbatim at module top level so raw `let`/`var`/
  ## `const`, helper `proc`s, and `when`/`if` branches survive the
  ## package macro instead of being dropped.
  ##
  ## `nnkIncludeStmt` is INTENTIONALLY excluded from preservation.
  ## Today's `include "x.nim"` shape inside a package body is dead
  ## code (see `repro.nim`'s `include "repro.tests.nim"` — silently
  ## dropped by the legacy pipeline, M6 migrates it). Promoting
  ## include to module top level would require the included file's
  ## top-level shape to be valid standalone, which it isn't for
  ## `repro.tests.nim` (its body is a `build:` block — only valid
  ## inside a `package` macro). M6's test-suite-migration milestone
  ## chooses the final shape (data-iteration vs helper-proc vs
  ## cross-project reference) and lights up the appropriate
  ## preservation path then.
  result = newStmtList()
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    if isKnownPackageSection(stmt):
      continue
    # `discard` placeholders are noise — skip them.
    if stmt.kind == nnkDiscardStmt and stmt.len > 0 and
       stmt[0].kind == nnkEmpty:
      continue
    # Doc-comment-as-string-literal at body head is metadata, not code.
    if stmt.kind == nnkCommentStmt:
      continue
    # Includes contain package-section keywords as their primary use
    # today and the legacy pipeline drops them silently; promoting to
    # top level breaks repro.nim's existing shape.
    if stmt.kind == nnkIncludeStmt:
      continue
    result.add(stmt.copyNimTree())

# ---------------------------------------------------------------------------
# DSL-port M1 — `partitionPackageBody`: the v8 `transformPackageBody`
# entry point, factored as a single-pass partition.
#
# v8's `transformPackageBody` (`tools/prototypes/v8/intended/reprobuild.nim`
# lines ~691-995) walks the package body in-place: each child is either
# a recognised DSL section (rewritten via a per-section lowerer) or a
# verbatim Nim statement (passed through unchanged). Production today
# uses TWO passes — `parsePackageDef` (data extraction over known
# sections) and `preservedTopLevelNodes` (the v8 "verbatim" branch).
# This helper formalises the seam.
#
# Returns:
#   sectionStmts:   a `StmtList` containing every recognised DSL section
#                   in original source order. Fed to `parsePackageDef`
#                   for legacy data extraction.
#   preservedStmts: a `StmtList` containing every non-section statement
#                   (let / var / for / proc / when / if / discard /
#                   plain call / …) in original source order. Emitted
#                   verbatim at module top level by the `package` macro.
#
# Skipped (neither bucket):
#   * Empty `discard` placeholders (`discard` with no operand).
#   * `nnkCommentStmt` doc-strings — metadata, not code.
#   * `nnkIncludeStmt` — see `preservedTopLevelNodes` for the rationale;
#     M6 will revisit.
#
# Why partition rather than rewrite in place? M1 keeps the legacy
# section-handler chain intact (executable / library / uses / config /
# outputs / etc.). M2-M8 will progressively replace those handlers with
# v8-style template invocations; the partition seam lets them migrate
# arm-by-arm without disturbing the unknown-Nim path.
# ---------------------------------------------------------------------------
proc partitionPackageBody*(body: NimNode):
    tuple[sectionStmts: NimNode; preservedStmts: NimNode] =
  result.sectionStmts = newStmtList()
  result.preservedStmts = newStmtList()
  if body.kind != nnkStmtList:
    # Single-statement body (rare — Nim parses `package foo: discard`
    # as a one-child stmt-list, but defensive). Treat as preserved.
    if body.kind notin {nnkEmpty, nnkCommentStmt, nnkIncludeStmt} and
       not (body.kind == nnkDiscardStmt and body.len > 0 and
            body[0].kind == nnkEmpty):
      result.preservedStmts.add(body.copyNimTree())
    return
  for stmt in body:
    if isKnownPackageSection(stmt):
      result.sectionStmts.add(stmt.copyNimTree())
      continue
    if stmt.kind == nnkDiscardStmt and stmt.len > 0 and
       stmt[0].kind == nnkEmpty:
      continue
    if stmt.kind == nnkCommentStmt:
      continue
    if stmt.kind == nnkIncludeStmt:
      continue
    result.preservedStmts.add(stmt.copyNimTree())

# ---------------------------------------------------------------------------
# DSL-port M3 — section-ownership discriminator.
#
# M2 review flagged a generalisation risk: when multiple milestone
# emitters share the section-head namespace (M2 owns ``config`` +
# ``versions``; M3 owns ``executable`` + ``library`` + ``files``; legacy
# ``parsePackageDef`` ALSO owns ``executable`` + ``library`` for the
# typed-tool wrapper emission), a per-entry tag on the partition output
# lets each emitter claim ownership precisely.
#
# The tag is INFORMATIONAL. M3 does NOT cause ``parsePackageDef`` to
# skip ``executable`` / ``library`` entries — production's typed-tool
# wrapper, cli interface emission, ``buildXxx*`` proc, and per-package
# const all live downstream of ``pkg.executables`` / ``pkg.libraries``,
# and breaking that chain would require porting all of M4-M8 in one
# milestone (out of scope). Instead M3 runs as an ADDITIONAL observer
# pass that records each artifact into a separate runtime sidecar
# (``dslPortArtifactRegistry``, see ``dsl_port_runtime.nim``). The tag
# is the seam M4+ uses to migrate downstream emission off the legacy
# records onto the new registry — when an arm is fully ported, that
# arm's section-head is rewritten as ``so*Artifact`` ONLY and the
# corresponding legacy parsePackageDef arm is deleted in lockstep.
#
# Why this is safe today:
#   * ``parsePackageDef`` populates ``pkg.executables`` (per
#     ``parseExecutable``) and ``pkg.libraries`` (per ``parseLibrary``)
#     — same as before M3.
#   * ``emitM3Artifacts`` (in ``macros_b.nim``) calls
#     ``registerArtifact`` for every recognised entry — a sidecar
#     append, no Nim code emitted from the artifact body itself.
#   * The runtime registries are disjoint: ``pkg.executables`` /
#     ``pkg.libraries`` live on the legacy ``PackageDef`` record;
#     ``dslPortArtifactRegistry`` lives on the new runtime sidecar.
#     Tests inspect one or the other; production wrapper emission
#     reads only the legacy record.
#
# ``files:`` is a corner case — the LEGACY ``parsePackageDef`` does NOT
# recognise ``files:`` at all (no arm exists for it). M3's emitter is
# therefore the sole consumer of ``files:`` entries; nothing is
# double-emitted.
# ---------------------------------------------------------------------------

type
  SectionOwnership* = enum
    ## Per-section claim on a partitioned section-list entry. The M2
    ## reviewer suggested this discriminator so M3+ emitters can mark
    ## ownership precisely. See the comment above for the ownership
    ## semantics today and the migration path M4+ follows.
    soLegacyParsePackageDef
      ## Default ownership: ``parsePackageDef`` consumes this entry
      ## (every section type prior to M2 / M3).
    soM2Config
      ## ``config:`` blocks — M2's ``emitM2ConfigDefaults`` reads scalar
      ## defaults from this entry into ``dslPortDefaults``. Legacy
      ## ``parsePackageDef`` ALSO reads variant declarations from the
      ## same body; the two emitters operate on disjoint per-entry
      ## subsets (see ``collectM2ConfigEntries``).
    soM2Versions
      ## ``versions:`` blocks — M2's ``emitM2Versions`` reads the
      ## per-version metadata into ``dslPortVersionRegistry``. Legacy
      ## ``parsePackageDef`` does NOT recognise ``versions:`` so this
      ## ownership is exclusive.
    soM3ExecutableArtifact
      ## ``executable <name>:`` blocks — M3's ``emitM3Artifacts``
      ## records the artifact into ``dslPortArtifactRegistry``. Legacy
      ## ``parsePackageDef``'s ``executable`` arm ALSO populates
      ## ``pkg.executables`` (the typed-tool wrapper sidecar); no Nim
      ## code is double-emitted because the two sidecars are disjoint.
    soM3LibraryArtifact
      ## ``library <name>:`` blocks — same dual-sidecar semantics as
      ## ``soM3ExecutableArtifact``.
    soM3FilesArtifact
      ## ``files <name>:`` blocks — exclusive ownership. The legacy
      ## ``parsePackageDef`` does NOT recognise ``files:`` (no arm
      ## exists for it), so M3's emitter is the sole consumer.
    soM4Build
      ## Package-level ``build:`` blocks — M4's
      ## ``emitM4BuildActions`` records each entry into
      ## ``dslPortBuildActions`` AND wraps the body in a
      ## ``beginBuildContext / try / finally endBuildContext`` pair so
      ## ``output(path)`` calls inside attribute to the package
      ## (empty ``artifactName``). The legacy
      ## ``collectBuildStatements`` walker ALSO emits the body inside
      ## ``buildXxxPackage*()`` for provider-mode dispatch; the two
      ## sidecars are disjoint (M4 surfaces actions/outputs via
      ## ``dslPortBuildActions`` / ``dslPortOutputs``; legacy surfaces
      ## via the synthesized proc). Nested ``build:`` blocks inside
      ## ``executable`` / ``library`` / ``files`` artifacts stay tagged
      ## as their parent artifact's ownership at the OUTER section
      ## level; M4's artifact-build emitter re-walks the artifact body
      ## to find them and DOES NOT introduce a separate tag for the
      ## nested case (there is no need — the outer artifact tag
      ## already routes the entry to M4's nested walker).
    soM5Service
      ## ``service <name>:`` blocks — M5's ``emitM5Services`` records
      ## each entry into ``dslPortServiceRegistry`` AND wraps the
      ## body in a ``beginServiceContext / try / finally
      ## finishServiceContext`` pair so the body-setters
      ## (``executable <ident>`` / ``args "..."``) route to the active
      ## frame. The legacy ``parsePackageDef`` walker does NOT
      ## recognise ``service:`` at all (no arm exists for it in
      ## ``macros_a.nim``), so M5's ownership is exclusive —
      ## symmetric with M3's ``files:`` treatment. M6+ widens the
      ## body-setter taxonomy (``on:`` triggers, ``hotReload``,
      ## ``reloadOnChange``, ``runtimeFile``); M5 records the
      ## remaining setters verbatim into ``DslServiceDef.bodyRepr``
      ## so the diagnostic surface stays open for the next
      ## milestone.
    soM9EVariant
      ## ``variant <configField>:`` blocks (M9.E) — drive per-variant
      ## ``uses:`` clauses for NDEM1-style closure selection. The legacy
      ## ``parsePackageDef`` does NOT recognise the top-level ``variant``
      ## section, so M9.E's ownership is exclusive (symmetric with M5's
      ## ``service:`` treatment). M9.E's emitter walks the body for
      ## ``\`case\` <enumValue>:`` arms and emits one
      ## ``registerVariantArm(...)`` call per arm.
    soM9EValidate
      ## ``validate:`` blocks (M9.E) — solver-time predicates evaluated
      ## over the current configurable values. Body is expected to be a
      ## single ``proc(): bool = ...`` literal; the emitter splices that
      ## closure verbatim into a ``registerValidateExpr(...)`` call.
      ## Exclusive ownership symmetric with ``soM9EVariant``.
    soM9GBootloader
      ## ``bootloader:`` blocks (M9.G) — per-package GRUB metadata for
      ## NDEM1 generation-switch rendering. Body recognises three top-
      ## level setters (``generationEntry`` / ``timeout`` /
      ## ``defaultEntry``) and zero or more ``menuEntry:`` bodies. The
      ## emitter lowers each setter to a ``registerBootloaderConfig``
      ## call and each ``menuEntry:`` to a ``registerBootloader
      ## MenuEntry`` call. The legacy ``parsePackageDef`` walker does
      ## NOT recognise ``bootloader:`` (no arm in ``macros_a.nim``), so
      ## M9.G's ownership is exclusive — symmetric with M5's ``service:``
      ## treatment.
    soM9HFetch
      ## ``fetch:`` blocks (M9.H) — pinned upstream source metadata
      ## (URL + hash + extract) so from-source recipes can drop their
      ## sibling pre-fetch scripts. Body recognises six setters
      ## (``url`` / ``gitUrl`` / ``gitRevision`` / ``sha256`` /
      ## ``blake3`` / ``extractStrip`` / ``extractedRoot``). The
      ## emitter lowers the body to a single ``registerFetchSpec(...)``
      ## call. The legacy ``parsePackageDef`` walker does NOT recognise
      ## ``fetch:`` (no arm in ``macros_a.nim``), so M9.H's ownership is
      ## exclusive — symmetric with M9.G's ``bootloader:`` treatment.
      ## NOTE: this is REGISTRATION + parser ONLY. The build-engine
      ## fetch action that consumes the registry is a separate
      ## milestone (M9.K).
    # M9.R.6.1 (2026-06-19): the five M9.I block ownerships
    # (``soM9IMesonOptions`` / ``soM9ICmakeFlags`` /
    # ``soM9IConfigureFlags`` / ``soM9IMakeFlags`` /
    # ``soM9INinjaFlags``) were removed alongside the
    # ``registerBuildFlag`` / ``registeredBuildFlags`` runtime
    # registry. Recipes now thread per-tool options through their
    # explicit ``build:`` body calling one of the M9.R.2b Layer-1
    # constructors (``meson_package(...)`` / ``cmake_package(...)``
    # / ``autotools_package(...)``) with the option seq inlined as
    # a constructor argument. A recipe that still declares one of
    # the five legacy block heads will hit the
    # ``soLegacyParsePackageDef`` fallback in
    # ``classifySectionStmt``; the legacy ``parsePackageDef`` walker
    # silently discards unknown sections, so the regression surfaces
    # downstream when the recipe's ``build:`` body's
    # ``meson_package(...)`` / etc. call doesn't receive the expected
    # option seq.

  ClassifiedSection* = object
    ## One classified section. ``stmt`` is a copy of the AST node from
    ## the partitioned section list; ``ownership`` is the discriminator
    ## the emitter dispatches on.
    stmt*: NimNode
    ownership*: SectionOwnership

proc classifySectionStmt(stmt: NimNode): SectionOwnership =
  ## Map a section-head name to its primary ownership tag. The
  ## ``executable`` / ``library`` / ``files`` arms map to the new M3
  ## tags; the ``config:`` / ``versions:`` arms map to the M2 tags;
  ## the package-level ``build:`` arm maps to the new M4 tag; the
  ## ``service:`` arm maps to the new M5 tag; everything else stays
  ## on the legacy path.
  let head = calleeName(stmt).normalize
  case head
  of "executable": soM3ExecutableArtifact
  of "library": soM3LibraryArtifact
  of "files": soM3FilesArtifact
  of "config": soM2Config
  of "versions": soM2Versions
  of "build": soM4Build
  of "service": soM5Service
  of "variant": soM9EVariant
  of "validate": soM9EValidate
  of "bootloader": soM9GBootloader
  of "fetch": soM9HFetch
  # M9.R.6.1: ``mesonoptions`` / ``cmakeflags`` / ``configureflags``
  # / ``makeflags`` / ``ninjaflags`` no longer routed to a dedicated
  # ownership — they fall through to ``soLegacyParsePackageDef``.
  # The legacy ``parsePackageDef`` walker silently ignores unknown
  # sections (it dispatches on a known-good arm set), so a recipe
  # that resurrects the legacy block sees it silently discarded
  # rather than tripping a compile-time diagnostic. The downstream
  # signal is that the recipe's ``build:`` body never receives the
  # expected option seq into its ``meson_package(...)`` /
  # ``cmake_package(...)`` / ``autotools_package(...)`` call. The
  # M9.R.5b sweep emptied every production recipe of these blocks
  # ahead of M9.R.6.1's parser-arm retirement.
  else: soLegacyParsePackageDef

proc classifyPackageSections*(sectionStmts: NimNode):
    seq[ClassifiedSection] =
  ## Wrap ``partitionPackageBody``'s section-list output in a
  ## per-entry ownership tag. Emitters that want to claim entries
  ## (e.g. ``emitM3Artifacts``) walk this seq and dispatch on
  ## ``entry.ownership``; emitters that want the raw section list
  ## (e.g. the legacy ``parsePackageDef``) continue to walk the raw
  ## ``NimNode`` directly. The two pathways co-exist by design — see
  ## the comment above ``SectionOwnership`` for the migration plan.
  result = @[]
  if sectionStmts.kind != nnkStmtList:
    return
  for stmt in sectionStmts:
    result.add(ClassifiedSection(
      stmt: stmt,
      ownership: classifySectionStmt(stmt)))
