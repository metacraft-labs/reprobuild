## Standard-Configurations — the built-in ``buildType`` axis the Layer-2
## build operations (``compile`` / ``link``) consume.
##
## ``buildType`` is assumed to exist in every project: a recipe does NOT
## have to declare it for ``compile``/``link`` to pick optimization and
## debug-info defaults. ``currentBuildType()`` resolves it the same way
## ``operations/toolchain.currentCompiler()`` resolves the ``compiler``
## variant — thread-local override (tests) → solver-resolved ``buildType``
## variant → ``REPRO_VARIANTS`` env (so ``repro build --release`` works even
## for a recipe that never declared the variant) → the ``debug`` default.
##
## The default is ``debug``: like ``cargo build``, building your own project
## from the command line is a debug build. Systems that are *configured*
## rather than iterated on (e.g. a ReproOS image) set their own default by
## declaring ``buildType`` with a different default in their ``config:``
## block, and any build can override per-invocation with ``--release`` /
## ``--variant buildType=<value>``. Projects may also widen the value set
## (``pgo``, ``coverage``, …) by declaring the variant with extra enum
## values; ``parseBuildType`` maps the four standard names and falls back to
## ``debug`` for unknown values (the recipe that introduced them reads
## ``.value`` directly).
##
## The module also carries the ``debugInfo`` axis (below): whether the build
## produces debug information at all, which an explicit ``buildType`` decides
## unless ``debugInfo`` itself is given.

import std/[os, strutils, tables]

import repro_project_dsl
import ../configurables/variants

type
  BuildType* = enum
    ## The four standard build configurations (Standard-Configurations.md).
    btDebug          ## -O0 + debug info; assertions on. The default.
    btRelease        ## optimized, no debug info.
    btRelWithDebInfo ## optimized + debug info.
    btMinSizeRel     ## size-optimized.

const VariantName* = "buildType"

var
  buildTypeOverride {.threadvar.}: string
    ## Thread-local override for test fixtures that drive the operations
    ## without running the variant solver. Empty means "no override".

proc setBuildTypeOverride*(name: string) =
  ## Test-fixture helper. Pass ``""`` to clear the override.
  buildTypeOverride = name

proc parseBuildType*(name: string): BuildType =
  ## Map a ``buildType`` string onto the enum. Unknown / project-specific
  ## values fall back to ``btDebug`` — the operations are forgiving so a
  ## recipe that introduces an extra value (e.g. ``pgo``) without teaching
  ## the standard operations about it still gets a sane compile, while the
  ## recipe itself reads ``buildType.value`` to drive its custom edges.
  case name.toLowerAscii()
  of "debug": btDebug
  of "release": btRelease
  of "relwithdebinfo", "release-with-debug-info": btRelWithDebInfo
  of "minsizerel", "min-size-release": btMinSizeRel
  else: btDebug

proc variantFromEnv(name: string): string =
  ## Parse ``<name>=<value>`` out of ``REPRO_VARIANTS`` (the env var the
  ## ``--variant`` / ``--release`` CLI flags write). Returns "" when absent.
  ## The last assignment wins (``--release --debug`` is a debug build), as
  ## for every other reader of ``REPRO_VARIANTS`` and for the solver's
  ## ``prSet`` contributions (``variants.addPendingCliOverride``).
  result = ""
  for assignment in getEnv("REPRO_VARIANTS").split(','):
    let kv = assignment.split('=', 1)
    if kv.len == 2 and kv[0].strip() == name:
      result = kv[1].strip()

proc buildTypeFromEnv(): string =
  variantFromEnv(VariantName)

proc currentBuildType*(): BuildType =
  ## Resolve the active build type. Lookup order:
  ##   1. Thread-local override (test fixtures).
  ##   2. Solver-resolved ``buildType`` variant.
  ##   3. ``REPRO_VARIANTS`` env (recipe never declared the variant).
  ##   4. ``btDebug`` default.
  if buildTypeOverride.len > 0:
    return parseBuildType(buildTypeOverride)
  if hasSolverSolution():
    let sol = lastSolverSolution()
    if VariantName in sol.variants:
      return parseBuildType(sol.variants[VariantName])
  let fromEnv = buildTypeFromEnv()
  if fromEnv.len > 0:
    return parseBuildType(fromEnv)
  btDebug

type
  BuildTypeCompileFlags* = object
    ## gcc/clang compile flags derived from a build type.
    optimization*: string  ## ``-O`` level, e.g. "0", "2", "s".
    debugInfo*: bool       ## emit debug info (``-g``).

proc compileFlagsFor*(bt: BuildType): BuildTypeCompileFlags =
  ## The standard optimization / debug-info defaults per build type, mapped
  ## to the gcc/clang model (``-O<level>`` + ``-g``). Cf. Spack's
  ## ``build_type`` → ``CMAKE_BUILD_TYPE`` mapping.
  case bt
  of btDebug:          BuildTypeCompileFlags(optimization: "0", debugInfo: true)
  of btRelease:        BuildTypeCompileFlags(optimization: "2", debugInfo: false)
  of btRelWithDebInfo: BuildTypeCompileFlags(optimization: "2", debugInfo: true)
  of btMinSizeRel:     BuildTypeCompileFlags(optimization: "s", debugInfo: false)

proc currentCompileFlags*(): BuildTypeCompileFlags =
  ## Convenience: ``compileFlagsFor(currentBuildType())``.
  compileFlagsFor(currentBuildType())

# ---------------------------------------------------------------------------
# The ``debugInfo`` axis: whether a build's compiles and links produce debug
# information at all.
#
# It is a build-level choice, carried like ``buildType`` and ``targetTriple``:
# ``repro build --variant debugInfo=none`` (or ``=full``) reaches every
# compile and link the standard library drives, whether or not the recipe
# declared the variant. Every consumer turns the choice into FLAGS on the
# compile and the link, so debug information that is not wanted is never
# generated, rather than generated and stripped afterwards. Nothing about the
# choice depends on the target: a native and a cross compile of one edge get
# the same answer.
#
# Lookup order (``resolveDebugInfo``):
#   1. thread-local override (test fixtures);
#   2. the solver-resolved ``debugInfo`` variant (a recipe that declared it);
#   3. ``REPRO_VARIANTS`` (``--variant debugInfo=<value>``, last one wins);
#   4. an EXPLICIT ``buildType`` -- override, solver or ``REPRO_VARIANTS``,
#      never the implicit ``debug`` default -- through ``compileFlagsFor``:
#      debug / relWithDebInfo give ``full``, release / minSizeRel ``none``;
#   5. the consumer's own established default. The Layer-2 C operations
#      (``compile`` / ``link``) use the implicit ``debug`` build type's, which
#      is ``full`` (``currentDebugInfo``); ``nim.c`` uses Nim's own default,
#      which is ``none`` (``currentNimDebugInfo``): ``nim c`` emits no debug
#      information unless it is asked to (``--debugger:native``).
# ---------------------------------------------------------------------------

type
  DebugInfo* = enum
    ## Whether a build produces debug information.
    diNone = "none"  ## no debug information, generated by no compile or link
    diFull = "full"  ## full debug information (DWARF), kept in the image

const DebugInfoVariantName* = "debugInfo"

const
  NoDebugInfoCompileFlag* = "-g0"
    ## What a gcc / clang / ``zig cc`` compile is given under ``diNone``. It
    ## also cancels an earlier ``-g`` on the same command line
    ## (https://gcc.gnu.org/onlinedocs/gcc/Debugging-Options.html,
    ## ``-g0``: "Produce no debug information at all"). ``zig cc`` emits
    ## debug information by default, so leaving the flag out is not enough.
  NoDebugInfoLinkFlag* = "-Wl,-S"
    ## What a gcc / clang / ``zig cc`` link is given under ``diNone``: the
    ## linker writes no debug section, so objects this build did not compile
    ## itself contribute none either. That matters for ``zig cc``, which
    ## compiles a target's start-up objects and libc components (glibc's
    ## ``start.S`` / ``init.c``, musl's crt, compiler-rt) with DWARF that no
    ## compile flag of ours reaches: ``-g0`` on the compile, on the link, or
    ## any ``-O`` level but ``-Os`` leaves 10 debug sections in an armv7
    ## glibc hello world, and ``-Wl,-S`` leaves none (zig 0.14.1).
    ## ``-S`` is the one spelling GNU ld, lld, mold and Apple's ld64 all take
    ## (https://sourceware.org/binutils/docs/ld/Options.html, ``-S``
    ## ``--strip-debug``; lld and mold accept the same; ld64(1): "-S Do not
    ## put debug information (STABS or DWARF) in the output file"). GNU ld
    ## keeps ``.symtab`` under it. ``zig cc`` maps it to its own strip, which
    ## drops ``.symtab`` as well.

var
  debugInfoOverride {.threadvar.}: string
    ## Thread-local override for test fixtures. Empty means "no override".

proc setDebugInfoOverride*(name: string) =
  ## Test-fixture helper. Pass ``""`` to clear the override.
  debugInfoOverride = name

proc parseDebugInfo*(name: string): DebugInfo =
  ## Map a ``debugInfo`` string onto the enum. An unknown value is refused,
  ## not mapped onto a default: a misspelt ``--variant debugInfo=nnoe``
  ## must not silently produce the opposite of what was asked.
  case name.strip().toLowerAscii()
  of "none": diNone
  of "full": diFull
  else:
    raise newException(ValueError, "debugInfo: unknown value '" & name &
      "'; the values are `none` and `full`")

proc solvedVariant(name: string): string =
  ## The solver-resolved value of ``name``, or "" when no declaration names
  ## it. The read is skipped when the answer cannot hold ``name``
  ## (``solvedAnswerMayAssignAny``), so asking does not force a solve that
  ## nothing else in the build body needed: ``nim.c`` asks on every edge.
  if not solvedAnswerMayAssignAny([name]):
    return ""
  if hasSolverSolution():
    let sol = lastSolverSolution()
    if name in sol.variants:
      return sol.variants[name]
  ""

proc explicitBuildType*(): tuple[given: bool, buildType: BuildType] =
  ## The build type when something chose one -- a test override, a recipe
  ## that declared ``buildType`` (its declared default counts: that recipe
  ## chose it), or ``--release`` / ``--debug`` / ``--variant buildType=`` --
  ## and ``given = false`` when ``currentBuildType`` would only fall back to
  ## its implicit ``debug``. ``debugInfo`` needs the difference: the
  ## implicit default decides the C operations' debug information, but not
  ## ``nim.c``'s.
  if buildTypeOverride.len > 0:
    return (true, parseBuildType(buildTypeOverride))
  let solved = solvedVariant(VariantName)
  if solved.len > 0:
    return (true, parseBuildType(solved))
  let fromEnv = buildTypeFromEnv()
  if fromEnv.len > 0:
    return (true, parseBuildType(fromEnv))
  (false, btDebug)

proc resolveDebugInfo*(consumerDefault: DebugInfo): DebugInfo =
  ## The build's debug-information choice, with ``consumerDefault`` as the
  ## last step of the lookup order above (when neither ``debugInfo`` nor
  ## ``buildType`` was given).
  if debugInfoOverride.len > 0:
    return parseDebugInfo(debugInfoOverride)
  let solved = solvedVariant(DebugInfoVariantName)
  if solved.len > 0:
    return parseDebugInfo(solved)
  let fromEnv = variantFromEnv(DebugInfoVariantName)
  if fromEnv.len > 0:
    return parseDebugInfo(fromEnv)
  let bt = explicitBuildType()
  if bt.given:
    return (if compileFlagsFor(bt.buildType).debugInfo: diFull else: diNone)
  consumerDefault

proc currentDebugInfo*(): DebugInfo =
  ## The choice for the Layer-2 C operations (``compile`` / ``link``): with
  ## nothing given, the implicit ``debug`` build type's, which is ``full``.
  resolveDebugInfo(
    if compileFlagsFor(btDebug).debugInfo: diFull else: diNone)

proc currentNimDebugInfo*(): DebugInfo =
  ## The choice for ``nim.c``: with nothing given, Nim's own default, which
  ## is ``none`` -- what every ``nim.c`` image carried before the axis
  ## existed.
  resolveDebugInfo(diNone)
