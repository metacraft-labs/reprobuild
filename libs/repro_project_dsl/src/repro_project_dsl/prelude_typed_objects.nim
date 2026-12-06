## Project-DSL-Composition M5 — per-section typed-object prelude.
##
## Mirrors the v8 prototype's `intended/reprobuild.nim` prelude (lines
## 41-74). Each top-level `package <name>:` block, after M5, has a
## companion `PackageBuild["<name>"]` namespace addressable through
## section-accessor templates the `package` macro emits.
##
## The existing production DSL emits one per-package const named after
## the package (e.g. `reprobuild` for `package reprobuild:`) whose type
## is the per-package object `ReprobuildPackage`. M5 unifies the M3
## `Package[name]` cross-project handle with that existing const by
## attaching a `build*` template (and siblings) directly to the
## per-package object — see `macros_b.nim`'s `generatedCrossProjectAccessors`.
##
## Extending the section walker (cookbook):
##   1. Declare a new `PackageXxx[name: static string] = object` here.
##   2. Add a section-accessor template (`template xxx*(p: Package[name])`).
##   3. Teach `collectTopLevelBuildBindings` (or a sibling collector)
##      to walk that section keyword.
## No surgery on the `package` macro itself is required.

type
  Package*[name: static string] = object
    ## Generic compile-time handle for a producer package, parameterized
    ## by the static package name. Emitted as `const <name>* {.inject.}:
    ## Package["<name>"] = Package["<name>"]()` by the `package` macro
    ## when the body declares cross-project bindings AND the legacy
    ## per-package const shape is not already claimed by
    ## `wrapperCode`/`toolActionWrapperCode`.

  PackageBuild*[name: static string] = object
    ## Section handle for a package's `build:` block bindings. Per-binding
    ## accessor templates dispatch on this receiver type.

  UsesAuthorizedBuild*[name: static string] = object
    ## A ``PackageBuild[name]`` handle reached from the body of a package
    ## that names ``name`` in its ``uses:``. Only this receiver reads a
    ## binding; the accessor overload on the plain ``PackageBuild[name]``
    ## is a compile error naming the missing ``uses:`` entry
    ## (Project-Composition-And-Edge-References.md §"Workspace-graph
    ## implications": build references are restricted to projects named in
    ## ``uses:``).
    ##
    ## The ``package`` macro produces it, never the author: it rewrites
    ## every ``<project>.build.<binding>`` chain in its own body whose
    ## ``<project>`` is one of its declared ``uses:`` into
    ## ``reproUsesAuthorizedBuild(<project>.build, "<selector>").<binding>``,
    ## which authorizes only a handle of that selector's own package
    ## (``authorizeDeclaredBuildReferences`` in ``cross_project.nim``).
    ## A reference written anywhere else -- another package, a helper
    ## module, a template expanded from one -- is not rewritten, so the
    ## import that made the accessor visible does not authorize it.
    ## Constructing this type by hand is outside the authoring surface.

  PackageExecutables*[name: static string] = object
    ## Section handle reserved for future expansion.

  PackageLibraries*[name: static string] = object
    ## Section handle reserved for future expansion.

  PackageFiles*[name: static string] = object
    ## Section handle reserved for future expansion.

  PackageServices*[name: static string] = object
    ## Section handle reserved for future expansion.

## Section-accessor templates are emitted PER PACKAGE by `macros_b.nim`
## rather than as free generic templates here. The previous design
## (free `template build*[name: static string](p: Package[name])`)
## introduced an ambient `build` overload that collided with package-
## body `build:` section keywords during overload resolution of nested
## typed-tool calls like `buildNimUnittest.build(...)`. Per-package
## emission keeps `build` confined to the legacy `<TitleName>Package`
## receiver type, which is unique per package.

template reproUsesAuthorizedBuild*[N: static string](
    b: PackageBuild[N]; selector: static string): untyped =
  ## The ``package`` macro's authorization of one ``<project>.build``
  ## handle in its own body (see ``UsesAuthorizedBuild``). ``selector`` is
  ## the ``uses:`` entry the macro matched by spelling; the handle is
  ## authorized only when it is that project's. A name that merely spells
  ## the entry -- a local ``let producer = other`` -- leaves ``other``'s
  ## plain handle, whose accessor refuses and names ``other``.
  when N == selector:
    UsesAuthorizedBuild[N]()
  else:
    b

template reproUsesAuthorizedBuild*[T](x: T; selector: static string): T =
  ## Anything that is not a package's build handle passes through
  ## unchanged. The rewrite is syntactic, so it also reaches a
  ## ``<name>.build.<field>`` chain whose ``<name>`` happens to spell a
  ## ``uses:`` entry but whose ``build`` is something else (a typed-tool
  ## subcommand named ``build``, a field); this overload keeps that
  ## expression's meaning.
  x
