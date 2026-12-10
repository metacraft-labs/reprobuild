## C / C++ (Autotools) language convention (Tier 2b) — Mode A
## "fine-grained" plugin (M28 per-source surface).
##
## Recognises a project whose ``reprobuild.nim`` ``uses:`` block lists
## a C compiler (``gcc``/``clang``) plus ``autoconf`` + ``automake`` +
## ``make``, AND ships ``configure.ac`` (or legacy ``configure.in``) +
## ``Makefile.am`` at the project root, AND declares at least one
## ``executable`` or ``library`` member.
##
## M17 shipped a hybrid surface — fine-grained configure stage plus a
## coarse-grained ``make`` build that delegated the per-source DAG to
## the generated Makefile. M28 graduates the build surface to Option A
## from the spec: per-source ``gcc -c`` + per-target link/archive actions
## lifted by parsing ``Makefile.am`` directly. The configure action is
## retained (it generates ``Makefile``/``config.h`` for tooling that
## inspects them and for projects where the convention chains to make)
## but no longer drives the build.
##
## **Approach** (Option A, simplified): ``Makefile.am`` parsing instead
## of ``make --print-data-base`` parsing. The two carry the same
## information for the M28 fixture set:
##
##   * ``bin_PROGRAMS = foo bar`` → two executables.
##   * ``foo_SOURCES = src/foo.c src/util.c`` → per-target source list.
##   * ``lib_LIBRARIES = libgreet.a`` → static library.
##   * ``libgreet_a_SOURCES = src/greet.c`` → per-library source list.
##
## Parsing ``Makefile.am`` instead of running ``make --print-data-base``
## means the per-source emit doesn't depend on configure having run yet.
## The convention spec called for ``make --print-data-base`` because that
## generalises to projects whose Makefile.am uses cpp conditionals etc.;
## the M28 fixture set fits the straightforward ``<target>_SOURCES = ...``
## shape that's parseable from ``Makefile.am`` directly. Projects that
## outgrow this should be flagged with a TODO; the spec's
## ``make --print-data-base`` route remains available as a follow-up.
##
## **Emitted actions** (per the spec):
##
##   1. ``ccpp-autotools-configure`` — one action running
##      ``autoreconf -fi`` (when ``configure`` isn't checked in) followed
##      by ``./configure`` via ``sh -c``. Produces ``Makefile`` +
##      ``config.h`` + ``<scratch>/configure.stamp``. The build actions
##      depend on it transitively so a stale configure forces a rebuild
##      cycle; the generated Makefile is no longer the build's source of
##      truth.
##   2. ``ccpp-autotools-compile-<member>-<source>`` — one per
##      ``.c`` listed in ``Makefile.am``'s ``<target>_SOURCES``. Argv
##      mirrors c_cpp_make's compile shape (``gcc -c -O2 -Wall -Wextra
##      -MD -MF <dep> -I <includes> -o <obj> <src>``).
##   3. ``ccpp-autotools-link-<member>`` (executable) or
##      ``ccpp-autotools-archive-<member>`` (static library).
##
## **Windows toolchain** (M28): the M9 harness's `Probe-Toolchain` for
## ``c-cpp-autotools`` prepends MSYS2's ``usr/bin`` to PATH so the
## extensionless ``autoreconf`` / ``automake`` shell scripts resolve.
## `env.ps1` also prepends that directory for ambient dev shells via
## `ensure-msys2-autotools.ps1`. On hosts without MSYS2 (or where pacman
## hasn't been invoked yet) recognition still returns ``false`` cleanly
## so the harness SKIPs with a precise reason.
##
## ## Mode B — Crude fallback (delegation)
##
## Mode A's per-source lift only understands the straightforward
## ``<target>_SOURCES`` shape. Real gnulib-using GNU packages
## (coreutils, gzip, tar, …) declare a ``Makefile.am`` that Mode A
## cannot translate faithfully: a recursive ``SUBDIRS = lib …`` that
## builds a gnulib sub-archive (``lib/libgnu.a``), ``noinst_LIBRARIES``
## helper archives pulled in through ``<target>_LDADD``, custom recipe
## rules / ``SUFFIXES`` blocks / ``*-hook`` targets, and ``automake``
## conditionals. Mode A would compile the listed sources but never
## build or link the gnulib sub-archive, so the link fails.
##
## Per ``reprobuild-specs/Language-Conventions/C-Cpp-Autotools.md``
## §"Triggers that escape to Mode B" (lines ~113-120) and §"Mode B —
## Crude fallback (delegation)" (lines ~121-137), the convention
## DETECTS these triggers in ``Makefile.am`` and DELEGATES the whole
## build to the package's own GNU build system, running the monitored
## sequence verbatim from the spec:
##
## .. code-block::
##
##     # Both shapes (from a per-action build dir):
##     <pkg>/configure --prefix=/ [--host=<triple>] \
##                     --disable-dependency-tracking
##     make -j<n>
##     make DESTDIR=<stage> install
##
## Each action runs under the engine's monitor (Phase-1 SIP-safe launch
## on macOS) so the real dependency set is captured by io-monitor rather
## than declared per-source. Artifacts are lifted from
## ``<stage>/{bin,lib,include,share}/`` and declared as the package's
## outputs (spec §137). The build is out-of-tree
## (``mkdir _build && cd _build`` per spec line 37) so the source tree
## stays clean.
##
## **Escape-trigger detection** (``detectModeBTrigger``): grounds in
## spec §113-120. A ``Makefile.am`` escapes to Mode B when it declares
## a recursive ``SUBDIRS`` (gnulib sub-archives live in a sub-dir),
## pulls a helper archive in via ``<target>_LDADD`` /
## ``noinst_LIBRARIES``, uses ``automake`` conditionals (``if FOO`` /
## ``endif``), declares a custom ``SUFFIXES`` recipe, or ships any
## custom recipe rule / ``*-hook`` / ``.PHONY`` target the per-source
## translator does not recognise. A package can also FORCE Mode B
## explicitly by setting ``REPRO_AUTOTOOLS_MODE=B`` in the environment
## or dropping a ``.repro-autotools-mode-b`` marker file at the project
## root (escape hatch for shapes the heuristic misses).
##
## **Caveats**:
##   * Requires ``autoreconf`` (i.e. autoconf + automake) and ``make``
##     and a compiler on PATH at convention-emit time. The recognise step
##     uses a Windows-aware exe search that treats extensionless MSYS2
##     wrapper scripts as valid (Nim's stdlib ``findExe`` only checks
##     ``.exe``/``.cmd``/``.bat`` on Windows).
##   * Requires ``sh`` on PATH (MSYS2 / Git Bash / Unix). The configure
##     script is ``/bin/sh`` and the autoreconf+configure compound runs
##     via ``sh -c``.
##   * Mode A per-source lift parses ``Makefile.am``; projects whose
##     ``Makefile.am`` escapes (gnulib shape etc.) route to Mode B.
##   * Mode A builds in-tree under ``.repro/build/<member>/``; Mode B
##     builds out-of-tree under ``.repro/build/_build/`` per the spec.

import std/[algorithm, os, osproc, strutils]

import repro_core
import repro_provider_runtime
import repro_project_dsl
import repro_standard_provider/convention
import repro_standard_provider/conventions/declared_tools
import repro_standard_provider/conventions/fetch_action

const
  ScratchDirName* = ".repro/build"
    ## Top-level scratch directory under the project root the Autotools
    ## convention writes into. Identical to other conventions'.

type
  CCppAutotoolsMemberKind = enum
    catmkExecutable
    catmkLibraryStatic

  CCppAutotoolsMember = object
    name: string
    kind: CCppAutotoolsMemberKind

  CCppAutotoolsEmitTarget = object
    ## Resolved member: the kind plus the list of ``.c`` files extracted
    ## from ``Makefile.am`` via ``<target>_SOURCES`` lines. Computed by
    ## ``resolveTarget``; an empty ``sourceFiles`` signals recognition
    ## failure.
    member: CCppAutotoolsMember
    sourceFiles: seq[string]
      ## Absolute paths to the ``.c`` files for this member.

proc readReprobuildSource(projectRoot: string): string =
  ## Read the project file (``repro.nim`` or legacy ``reprobuild.nim``)
  ## or return the empty string. See ``repro_core/project_file``.
  let match = resolveProjectFile(projectRoot)
  if match.path.len == 0:
    return ""
  try:
    readFile(extendedPath(match.path))
  except CatchableError:
    ""

proc usesIncludesAutotools(source: string): bool =
  ## True when ``uses:`` lists ``autoconf`` (or ``automake``) AND a C
  ## compiler (``gcc``/``clang``) AND ``make``. The spec demands all
  ## three families; the convention is conservative and requires every
  ## one.
  ##
  ## Reads both tool lists, ``nativeBuildDeps:`` and ``uses:``
  ## (``declared_tools``): a cross build declares its compiler in
  ## ``nativeBuildDeps:``.
  if source.len == 0:
    return false
  var sawCompiler = false
  var sawMake = false
  var sawAutotools = false
  var inBlock = false
  proc consume(token: string) {.closure.} =
    if token == "gcc" or token == "clang":
      sawCompiler = true
    if token == "make":
      sawMake = true
    if token == "autoconf" or token == "automake":
      sawAutotools = true
  for rawLine in source.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if stripped.len == 0:
      if inBlock:
        inBlock = false
      continue
    if inBlock:
      let leading = line.len > 0 and line[0] in {' ', '\t'}
      if not leading:
        inBlock = false
      else:
        for raw in stripped.split({',', ' ', '\t'}):
          let entry = raw.strip(chars = {' ', '\t', '"', '\'', ',', ';'})
          if entry.len == 0:
            continue
          let firstToken = entry.split({' ', '\t', '>', '<', '='})[0]
          consume(firstToken)
        continue
    let toolListHeader = declaredToolListHeader(stripped)
    if toolListHeader.len > 0:
      let payload = stripped[toolListHeader.len .. ^1].strip()
      if payload.len == 0:
        inBlock = true
      else:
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
          consume(firstToken)
  sawCompiler and sawMake and sawAutotools

proc extractExecutables(source: string): seq[string] =
  for rawLine in source.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if not stripped.startsWith("executable"):
      continue
    if stripped.len > len("executable") and
        stripped[len("executable")] notin {' ', '\t'}:
      continue
    let rest = stripped[len("executable") .. ^1].strip()
    if rest.len == 0:
      continue
    var name = ""
    for ch in rest:
      if ch in {' ', '\t', ':', ','}:
        break
      name.add(ch)
    if name.len > 0:
      result.add(name)

proc extractLibraries(source: string): seq[string] =
  for rawLine in source.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if not stripped.startsWith("library"):
      continue
    if stripped.len > len("library") and
        stripped[len("library")] notin {' ', '\t'}:
      continue
    let rest = stripped[len("library") .. ^1].strip()
    if rest.len == 0:
      continue
    var name = ""
    for ch in rest:
      if ch in {' ', '\t', ':', ','}:
        break
      name.add(ch)
    if name.len > 0:
      result.add(name)

proc extractMembers(source: string): seq[CCppAutotoolsMember] =
  for name in extractExecutables(source):
    result.add(CCppAutotoolsMember(name: name, kind: catmkExecutable))
  for name in extractLibraries(source):
    result.add(CCppAutotoolsMember(name: name, kind: catmkLibraryStatic))

proc extractFirstPackageName(source: string): string =
  ## DSL-port M9.K: heuristic scan for the first ``package <ident>:``
  ## declaration. Same shape as the sibling conventions' helpers — the
  ## lookup key for the M9.H ``registeredFetchSpec`` and M9.I
  ## ``registeredBuildFlags`` registries.
  for rawLine in source.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if not stripped.startsWith("package"):
      continue
    if stripped.len > len("package") and
        stripped[len("package")] notin {' ', '\t'}:
      continue
    let rest = stripped[len("package") .. ^1].strip()
    if rest.len == 0:
      continue
    var name = ""
    for ch in rest:
      if ch in {' ', '\t', ':', ','}:
        break
      name.add(ch)
    if name.len > 0:
      return name
  ""

proc hasConfigureSource(projectRoot: string): bool =
  ## True when ``configure.ac`` or legacy ``configure.in`` exists.
  fileExists(extendedPath(projectRoot / "configure.ac")) or
    fileExists(extendedPath(projectRoot / "configure.in"))

proc hasMakefileAm(projectRoot: string): bool =
  fileExists(extendedPath(projectRoot / "Makefile.am"))

proc hasGeneratedConfigure(projectRoot: string): bool =
  ## True when a generated ``configure`` script is checked in (the
  ## "released-tarball" shape). The convention prefers this — it skips
  ## the ``autoreconf -fi`` step.
  fileExists(extendedPath(projectRoot / "configure"))

proc findExeAnyExt(exe: string): string =
  ## Like ``std/os.findExe`` but on Windows ALSO considers the extension-
  ## less name (in addition to ``.exe``/``.cmd``/``.bat``). MSYS2 ships
  ## ``autoreconf`` / ``autoconf`` / ``automake`` as POSIX shell scripts
  ## without an extension; stock ``findExe`` misses those. We do the same
  ## PATH walk as Nim's stdlib but with an empty-extension first probe.
  if exe.len == 0:
    return ""
  let stockResult = findExe(exe)
  if stockResult.len > 0:
    return stockResult
  when defined(windows):
    let pathEnv = getEnv("PATH")
    for candidate in pathEnv.split(';'):
      if candidate.len == 0:
        continue
      let stripped = candidate.strip(chars = {' ', '"'})
      if stripped.len == 0:
        continue
      let probe = stripped / exe
      if fileExists(extendedPath(probe)):
        return probe
    return ""
  else:
    return ""

proc autoreconfExecutable(): string =
  ## M9.N Batch B: bare tool name; engine resolves via PATH plumbing.
  "autoreconf"

proc makeExecutable(): string =
  ## M9.N Batch B: bare tool name; engine resolves via PATH plumbing.
  ## The catalog dispatches to the platform-appropriate make
  ## (``mingw32-make`` on Windows when needed).
  "make"

proc shExecutable(): string =
  ## M9.N Batch B: bare tool name; engine resolves via PATH plumbing.
  "sh"

proc ccCompiler(): string =
  ## M9.N Batch B: bare tool name; engine resolves via PATH plumbing.
  "gcc"

proc arDriver(): string =
  ## M9.N Batch B: bare tool name; engine resolves via PATH plumbing.
  "ar"

proc parseMakefileAmVariables(content: string): seq[(string, string)] =
  ## Parse Make-style ``VAR = value`` and ``VAR += value`` assignments
  ## from a ``Makefile.am``. Returns variable name + the assigned tokens
  ## (whitespace-separated). Handles continuation lines (``\``) and ``+=``
  ## (concatenating onto the prior value). Comments (``#``) are dropped.
  ##
  ## The parser is deliberately minimal — it handles the M28 fixture set
  ## (``bin_PROGRAMS``, ``<target>_SOURCES``, ``lib_LIBRARIES``,
  ## ``<lib>_a_SOURCES``) but does NOT evaluate make variables or run
  ## cpp conditionals. Conditional ``Makefile.am`` is a follow-up.
  var pending = ""
  let lines = content.splitLines()
  var i = 0
  while i < lines.len:
    var line = lines[i]
    i += 1
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if stripped.len == 0 and pending.len == 0:
      continue
    if stripped.endsWith("\\"):
      pending.add(' ')
      pending.add(stripped[0 ..< ^1].strip())
      continue
    if pending.len > 0:
      pending.add(' ')
      pending.add(stripped)
    else:
      pending = stripped
    # Parse ``VAR = ...`` / ``VAR += ...`` / ``VAR := ...``. Make
    # accepts whitespace between the variable name and the assignment
    # operator (``FOO = bar`` is the canonical form); the scanner walks
    # past the identifier, then optional whitespace, then expects ``=``,
    # ``+=``, ``:=``, or fails (e.g. a rule line ``target: deps``).
    var nameEnd = -1
    for j in 0 ..< pending.len:
      let ch = pending[j]
      if ch == '=':
        nameEnd = j
        break
      if ch == '+' or ch == ':':
        if j + 1 < pending.len and pending[j + 1] == '=':
          nameEnd = j
          break
        # Bare ``:`` or ``+`` without ``=`` chaser — not an assignment.
        nameEnd = -1
        break
      if ch in {' ', '\t'}:
        continue
    var eqIdx = -1
    var opLen = 1
    if nameEnd >= 0:
      let ch = pending[nameEnd]
      case ch
      of '=':
        eqIdx = nameEnd
      of '+', ':':
        eqIdx = nameEnd
        opLen = 2
      else:
        discard
    if eqIdx > 0:
      let name = pending[0 ..< eqIdx].strip()
      let value = pending[eqIdx + opLen .. ^1].strip()
      if name.len > 0:
        result.add((name, value))
    pending = ""

proc parseMakefileAmTargets(content: string): seq[(string, string)] =
  ## Extract per-target source assignments. For each variable named
  ## ``<sanitised>_SOURCES`` whose ``<sanitised>`` matches a configured
  ## target name (Automake's mangling rule: ``[.\-+/]`` → ``_``), the
  ## caller iterates these directly. We return the raw (var, value)
  ## tuples; matching happens in ``resolveTarget``.
  for (name, value) in parseMakefileAmVariables(content):
    if name.endsWith("_SOURCES"):
      result.add((name, value))

proc sanitiseAutomakeName(value: string): string =
  ## Automake mangles target names for the ``<target>_SOURCES`` variable
  ## by replacing every ``.`` / ``-`` / ``+`` with ``_``. The convention
  ## reproduces that mangling to look up source assignments by member
  ## name (e.g. ``library greet`` => archive ``libgreet.a`` => variable
  ## ``libgreet_a_SOURCES``).
  for ch in value:
    if ch in {'.', '-', '+', '/'}:
      result.add('_')
    else:
      result.add(ch)

proc resolveAutotoolsTarget(projectRoot, makefileAmContent: string;
                            member: CCppAutotoolsMember):
                              CCppAutotoolsEmitTarget =
  ## Locate the source files for a single member by scanning
  ## ``Makefile.am`` for the matching ``<sanitised>_SOURCES`` line.
  ##
  ## Lookup keys:
  ##   * executable ``foo`` → ``foo_SOURCES``
  ##   * library ``greet`` → ``libgreet_a_SOURCES`` (matches automake's
  ##     ``lib_LIBRARIES = libgreet.a`` convention)
  result.member = member
  let sources = parseMakefileAmTargets(makefileAmContent)
  let keys = case member.kind
    of catmkExecutable:
      @[sanitiseAutomakeName(member.name) & "_SOURCES"]
    of catmkLibraryStatic:
      # Try the ``lib<name>.a`` mangling first (the convention's default)
      # then the bare ``<name>`` mangling (some projects declare
      # ``<name>_LIBRARIES`` directly).
      @[
        sanitiseAutomakeName("lib" & member.name & ".a") & "_SOURCES",
        sanitiseAutomakeName(member.name) & "_SOURCES",
      ]
  for key in keys:
    for (varName, value) in sources:
      if varName != key:
        continue
      var collected: seq[string] = @[]
      for raw in value.split({' ', '\t'}):
        let entry = raw.strip()
        if entry.len == 0:
          continue
        if entry.startsWith("$"):
          # Skip make-variable references; the parser doesn't evaluate
          # them. Future enhancement: chase simple ``$(FOO)`` indirection.
          continue
        let abs = projectRoot / entry
        collected.add(abs)
      collected.sort(system.cmp[string])
      result.sourceFiles = collected
      return

# ---------------------------------------------------------------------------
# Mode B — escape-trigger detection + crude delegation emit
#
# Grounded in C-Cpp-Autotools.md §"Triggers that escape to Mode B"
# (lines ~113-120) and §"Mode B — Crude fallback (delegation)"
# (lines ~121-137).
# ---------------------------------------------------------------------------

const
  ModeBMarkerFileName* = ".repro-autotools-mode-b"
    ## A package can force Mode B by dropping this marker file at its
    ## project root — an escape hatch for ``Makefile.am`` shapes the
    ## heuristic in ``detectModeBTrigger`` does not flag (spec is silent
    ## on a forcing mechanism; this is the minimal spec-consistent
    ## choice and noted for a spec clarification).
  ModeBEnvVar* = "REPRO_AUTOTOOLS_MODE"
    ## When set to ``B`` (case-insensitive) the convention forces Mode B
    ## for every recognised autotools project in the current invocation.
    ## Companion to ``ModeBMarkerFileName``; lets a caller opt the whole
    ## build into delegation without editing source trees.
  ModeBBuildSubdir* = "_build"
    ## Out-of-tree build directory under the scratch root. Per the spec
    ## (line 37) the provider "always builds out-of-tree
    ## (``mkdir _build && cd _build``)".
  ModeBStageSubdir* = "stage"
    ## DESTDIR staging root under the scratch dir. ``make install``
    ## writes ``<stage>/<prefix>/...``; with ``--prefix=/`` (spec line
    ## 128) the install tree lands at ``<stage>/{bin,lib,include,share}``
    ## (spec lines 136-137).

proc modeBForcedByEnv(): bool =
  ## True when ``REPRO_AUTOTOOLS_MODE`` resolves to ``B`` (case-folded).
  getEnv(ModeBEnvVar).strip().toLowerAscii() == "b"

proc looksLikeRecipeRule(line: string): bool =
  ## Heuristic: a ``Makefile.am`` line of the form ``target: deps`` that
  ## is NOT one of automake's recognised assignment forms. Custom recipe
  ## rules (``version.c: Makefile``, ``gzip.doc: gzip.1``) and explicit
  ## ``.PHONY`` / ``*-hook`` targets are the spec's escape triggers
  ## (§lines 115-116: "custom recipes", ".PHONY calling arbitrary
  ## scripts"). We treat any line whose first ``:`` precedes the first
  ## ``=`` (or where there is no ``=`` at all) as a rule, after ruling
  ## out ``:=`` make-style assignments.
  let stripped = line.strip()
  if stripped.len == 0 or stripped.startsWith("#"):
    return false
  let colonIdx = stripped.find(':')
  if colonIdx <= 0:
    return false
  # ``VAR := value`` is an assignment, not a rule.
  if colonIdx + 1 < stripped.len and stripped[colonIdx + 1] == '=':
    return false
  # ``double-colon`` rules (``target:: deps``) are still rules.
  let eqIdx = stripped.find('=')
  if eqIdx >= 0 and eqIdx < colonIdx:
    return false
  # The left-hand side must look like a make target (no spaces inside a
  # single target token before the colon, but multi-target rules like
  # ``a b: c`` are allowed — we just require the segment before ``:`` to
  # be non-empty and contain only target-name-ish characters / spaces).
  let lhs = stripped[0 ..< colonIdx].strip()
  if lhs.len == 0:
    return false
  for ch in lhs:
    if ch notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9',
                 '.', '_', '-', '/', '+', '$', '(', ')', ' ', '\t', '%'}:
      return false
  true

proc detectModeBTrigger*(makefileAmContent: string): bool =
  ## Decide whether a ``Makefile.am`` escapes Mode A's per-source lift
  ## and must be delegated to Mode B. Grounded in spec §lines 113-120.
  ##
  ## Triggers (any one is sufficient):
  ##   * recursive ``SUBDIRS`` — gnulib sub-archives (``lib/libgnu.a``)
  ##     live in a sub-directory Mode A never descends into; the
  ##     top-level link pulls them in via ``LDADD``. This is the gnulib
  ##     signature coreutils / gzip / tar all hit.
  ##   * ``noinst_LIBRARIES`` / ``check_LIBRARIES`` helper archives — not
  ##     installed products, linked into the real target via ``LDADD``;
  ##     Mode A's primary-only recogniser ignores them.
  ##   * any ``<target>_LDADD`` referencing a ``.a`` archive or a make
  ##     variable — the link needs a helper/sub-archive Mode A won't
  ##     build.
  ##   * ``automake`` conditionals (``if FOO`` / ``else`` / ``endif``)
  ##     — Mode A does not evaluate them, so the source list it lifts is
  ##     incomplete (spec line 118 family).
  ##   * a custom ``SUFFIXES`` block with its own recipe (spec line 115).
  ##   * any custom recipe rule / ``*-hook`` / ``.PHONY`` target (spec
  ##     lines 115-116).
  for (name, value) in parseMakefileAmVariables(makefileAmContent):
    let trimmed = name.strip()
    if trimmed == "SUBDIRS":
      # A bare ``SUBDIRS = .`` (single current-dir) is not recursive;
      # anything naming a real sub-directory is.
      for tok in value.split({' ', '\t'}):
        let t = tok.strip()
        if t.len > 0 and t != ".":
          return true
    if trimmed == "noinst_LIBRARIES" or trimmed == "check_LIBRARIES":
      if value.strip().len > 0:
        return true
    if trimmed == "SUFFIXES":
      if value.strip().len > 0:
        return true
    if trimmed.endsWith("_LDADD") or trimmed.endsWith("_LIBADD"):
      # Linking a static helper archive or a make-variable expansion is
      # the gnulib sub-archive pattern.
      for tok in value.split({' ', '\t'}):
        let t = tok.strip()
        if t.endsWith(".a") or t.startsWith("$"):
          return true
  # Line-oriented scan for conditionals + custom recipe rules.
  for rawLine in makefileAmContent.splitLines():
    var line = rawLine
    let commentIdx = line.find('#')
    if commentIdx >= 0:
      line = line[0 ..< commentIdx]
    let stripped = line.strip()
    if stripped.len == 0:
      continue
    # Automake conditionals.
    if stripped.startsWith("if ") or stripped == "else" or
        stripped == "endif" or stripped.startsWith("if\t"):
      return true
    # ``*-hook`` / ``*-local`` automake extension targets + ``.PHONY``
    # are explicit escape triggers (spec line 116).
    if stripped.startsWith(".PHONY"):
      return true
    if looksLikeRecipeRule(stripped):
      let lhs = stripped[0 ..< stripped.find(':')].strip()
      # ``install-exec-hook:``, ``check-local:``, ``dist-hook:`` etc. are
      # custom recipes; any non-assignment rule with a recipe body is a
      # Mode-A escape.
      if lhs.endsWith("-hook") or lhs.endsWith("-local") or
          lhs.contains('.') or lhs.contains('/') or
          lhs.contains('%') or lhs.contains('$'):
        return true
      # A plain word target with a recipe (e.g. ``gen-ChangeLog:``) is
      # also a custom rule the per-source translator cannot model.
      return true
  false

proc shouldUseModeB(projectRoot, makefileAmContent: string): bool =
  ## Final Mode-B routing decision: forced via env / marker file, or the
  ## ``Makefile.am`` content fires an escape trigger.
  if modeBForcedByEnv():
    return true
  if fileExists(extendedPath(projectRoot / ModeBMarkerFileName)):
    return true
  detectModeBTrigger(makefileAmContent)

proc cCppAutotoolsRecognize(projectRoot: string;
                            request: ProviderGraphRequest):
                              bool {.gcsafe.} =
  ## Recognition contract (M28):
  ##   * ``<projectRoot>/configure.ac`` (or legacy ``configure.in``)
  ##     exists.
  ##   * ``<projectRoot>/Makefile.am`` exists and resolves at least one
  ##     declared member to a non-empty source-file list.
  ##   * ``<projectRoot>/reprobuild.nim`` exists AND ``uses:`` lists
  ##     ``autoconf`` (or ``automake``) AND a compiler AND ``make``.
  ##   * at least one ``executable`` or ``library`` member is declared.
  ##   * a C compiler is on PATH.
  ##   * ``make`` (or ``mingw32-make`` on Windows) is on PATH.
  ##   * ``sh`` is on PATH (the configure script and the sh-c compound
  ##     both need it).
  ##   * EITHER a generated ``configure`` is checked in, OR
  ##     ``autoreconf`` is on PATH (so the convention can regenerate it).
  ##
  ## M9.N: tool availability (``gcc`` / ``make`` / ``sh`` /
  ## ``autoreconf`` on PATH) is NOT gated here. Recognition claims a
  ## recipe based on DECLARATION (``configure.ac`` + ``Makefile.am`` at
  ## projectRoot + ``uses:`` lists autotools tokens + per-member source
  ## resolution). Tool identity is resolved AFTER recognise, possibly
  ## via cache substitute or source build, so a host-PATH probe at
  ## recognise time is wrong.
  ##
  ## TODO(M9.N Batch B): resolve tool identity through engine instead of
  ## findExe at emit time.
  if not hasConfigureSource(projectRoot):
    return false
  if not hasMakefileAm(projectRoot):
    return false
  let source = readReprobuildSource(projectRoot)
  if source.len == 0:
    return false
  if not usesIncludesAutotools(source):
    return false
  let members = extractMembers(source)
  if members.len == 0:
    return false
  # M28 per-source lift: every declared member must resolve to at least
  # one source file from ``Makefile.am``.
  let makefileAmPath = projectRoot / "Makefile.am"
  let makefileAm = try: readFile(extendedPath(makefileAmPath)) except CatchableError: ""
  if makefileAm.len == 0:
    return false
  # Mode B escape (spec §lines 113-137): a gnulib-shaped ``Makefile.am``
  # (recursive SUBDIRS / helper archive LDADD / conditionals / custom
  # recipes) — or an explicit force — delegates the whole build to the
  # package's own GNU build system. Per-source resolution is irrelevant
  # there, so recognition accepts as soon as a member is declared.
  if shouldUseModeB(projectRoot, makefileAm):
    return true
  # Mode A per-source lift: every declared member must resolve to at
  # least one source file from ``Makefile.am``.
  for member in members:
    let resolved = resolveAutotoolsTarget(projectRoot, makefileAm, member)
    if resolved.sourceFiles.len == 0:
      return false
  true

proc scratchPathFor(projectRoot: string): string =
  projectRoot / ScratchDirName

proc memberScratchPath(projectRoot, member: string): string =
  scratchPathFor(projectRoot) / member

proc objDirFor(projectRoot, member: string): string =
  memberScratchPath(projectRoot, member) / "obj"

proc binaryPathFor(projectRoot, member: string): string =
  when defined(windows):
    memberScratchPath(projectRoot, member) / (member & ".exe")
  else:
    memberScratchPath(projectRoot, member) / member

proc staticLibraryPathFor(projectRoot, member: string): string =
  memberScratchPath(projectRoot, member) / ("lib" & member & ".a")

proc sanitizeNamePart(value: string): string =
  for ch in value:
    if ch in {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_', '.'}:
      result.add(ch)
    else:
      result.add('_')
  if result.len == 0:
    result = "x"

proc objFileFor(objDir, source: string): string =
  let base = extractFilename(source)
  let stem =
    if base.endsWith(".c"): base[0 ..< base.len - 2]
    else: base
  objDir / (sanitizeNamePart(stem) & ".o")

proc configureStampPath(projectRoot: string): string =
  ## The configure action's declared output. ``Makefile`` + ``config.h``
  ## are the headline outputs but the engine wants every declared output
  ## to exist after the action; we declare both the generated Makefile
  ## (always present) and a custom stamp so the action's success is
  ## recorded independently of the Makefile's mtime (which the make
  ## action would then overwrite). The stamp lives under the scratch
  ## dir so it doesn't pollute the source tree.
  scratchPathFor(projectRoot) / "configure.stamp"

proc collectAutotoolsSources(projectRoot: string): seq[string] =
  ## Every file relevant to the configure stage's invalidation set:
  ## ``configure.ac`` / ``configure.in``, every ``Makefile.am`` / ``*.m4``
  ## anywhere under ``projectRoot``, the checked-in ``configure`` script
  ## if present, and ``aclocal.m4`` / ``config.h.in`` when present.
  if not dirExists(extendedPath(projectRoot)):
    return @[]
  for path in [projectRoot / "configure.ac",
               projectRoot / "configure.in",
               projectRoot / "configure",
               projectRoot / "aclocal.m4",
               projectRoot / "config.h.in"]:
    if fileExists(extendedPath(path)):
      result.add(path)
  for entry in walkDirRec(projectRoot):
    let lower = entry.toLowerAscii
    if (ScratchDirName & "/") in entry.replace('\\', '/'):
      continue
    if "/.repro/" in entry.replace('\\', '/'):
      continue
    let base = extractFilename(entry).toLowerAscii
    if base == "makefile.am" or lower.endsWith(".m4"):
      result.add(entry)
  # De-dup while preserving order — ``walkDirRec`` may emit
  # ``configure.ac`` again if it sits alongside the .m4 files.
  var seen: seq[string] = @[]
  for path in result:
    if path notin seen:
      seen.add(path)
  result = seen

proc renderConfigureScript(needAutoreconf: bool;
                           configureFlags: seq[string]): string =
  ## sh-c command running ``autoreconf -fi`` (optionally) then
  ## ``./configure --prefix=/ --disable-dependency-tracking
  ## --disable-maintainer-mode <M9.K configureFlags>`` then touching the
  ## stamp.
  ##
  ## DSL-port M9.K: ``configureFlags`` (from the M9.I
  ## ``configureFlags:`` block, channel ``"configure"``) are appended
  ## verbatim to the ``./configure`` invocation in declaration order.
  var parts: seq[string] = @[]
  parts.add("set -e")
  if needAutoreconf:
    parts.add("autoreconf -fi")
  var configureCmd = "./configure --prefix=/ --disable-dependency-tracking " &
    "--disable-maintainer-mode"
  for flag in configureFlags:
    configureCmd.add(" \"")
    configureCmd.add(flag.replace("\"", "\\\""))
    configureCmd.add("\"")
  parts.add(configureCmd)
  parts.add("touch \"$REPRO_CONFIGURE_STAMP\"")
  parts.join("; ")

proc emitConfigureAction(projectRoot, shExe: string;
                         needAutoreconf: bool;
                         configureFlags: seq[string];
                         extraDeps: seq[string] = @[];
                         extraInputs: seq[string] = @[]):
                           tuple[action: BuildActionDef; stamp: string] =
  let stamp = configureStampPath(projectRoot)
  createDir(extendedPath(parentDir(stamp)))
  let script = renderConfigureScript(needAutoreconf, configureFlags)
  let escapedStamp = stamp.replace("\\", "/").replace("\"", "\\\"")
  let fullScript = "REPRO_CONFIGURE_STAMP=\"" & escapedStamp & "\"; " & script
  let argv = @[shExe, "-c", fullScript]
  var inputs = collectAutotoolsSources(projectRoot)
  for ei in extraInputs:
    if ei notin inputs:
      inputs.add(ei)
  let outputs = @[projectRoot / "Makefile", stamp]
  let action = buildAction(
    id = "ccpp-autotools-configure",
    call = inlineExecCall(argv, projectRoot),
    deps = extraDeps,
    inputs = inputs,
    outputs = outputs,
    pool = "compile",
    # M28 note: automaticMonitorPolicy() rather than
    # automaticMonitorPolicy() because the configure compound
    # (autoreconf + ./configure) spawns a fan-out of perl/m4/sh
    # subprocesses that io-monitor's DLL-interpose handles unreliably
    # on Windows (the second-level child of MSYS2's sh.exe deadlocks
    # waiting on a pipe that never drains). The configure action's
    # inputs list explicitly enumerates configure.ac + configure.in +
    # Makefile.am + every .m4 / aclocal.m4 / config.h.in under the
    # project root via ``collectAutotoolsSources`` so per-file
    # invalidation still works without monitoring.
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.configure",
    # M9.N Batch B: autoreconf + ./configure compound shells out to
    # autotools' perl/m4 cascade and probes the C compiler at
    # configure time.
    toolIdentityRefs = @["autoreconf", "make", "gcc", "sh"])
  (action, stamp)

proc emitCompileAction(projectRoot, ccExe: string;
                       member: CCppAutotoolsMember;
                       source, objFile, depFile: string;
                       configureStamp: string;
                       configureActionId: string): BuildActionDef =
  ## One ``gcc -c`` action for a single C source extracted from
  ## ``Makefile.am``.
  # ``-I projectRoot`` so generated headers (``config.h``) end up on
  # the include search path even though M28's fixture set doesn't use
  # one. Mirrors what automake does for in-tree builds.
  let includeFlags = block:
    var flags: seq[string] = @[]
    flags.add("-I")
    flags.add(projectRoot)
    let srcDir = projectRoot / "src"
    if dirExists(extendedPath(srcDir)):
      flags.add("-I")
      flags.add(srcDir)
    let topIncludeDir = projectRoot / "include"
    if dirExists(extendedPath(topIncludeDir)):
      flags.add("-I")
      flags.add(topIncludeDir)
    flags
  var argv = @[ccExe, "-c", "-O2", "-Wall", "-Wextra",
    "-MD", "-MF", depFile]
  for flag in includeFlags:
    argv.add(flag)
  argv.add("-o")
  argv.add(objFile)
  argv.add(source)
  let actionId = "ccpp-autotools-compile-" & sanitizeNamePart(member.name) &
    "-" & sanitizeNamePart(extractFilename(source))
  let kindTag = case member.kind
    of catmkExecutable: "executable"
    of catmkLibraryStatic: "library-static"
  # The compile depends on the configure stage having run so generated
  # headers (config.h) are available.  Inputs include both the source
  # AND the configure stamp so a stale configure forces a recompile.
  buildAction(
    id = actionId,
    call = inlineExecCall(argv, projectRoot),
    deps = @[configureActionId],
    inputs = @[source, configureStamp],
    outputs = @[objFile],
    pool = "compile",
    depfile = depFile,
    dependencyPolicy = makeDepfilePolicy(depFile),
    commandStatsId = "ccpp-autotools." & kindTag & ".compile",
    # M9.N Batch B: gcc compile step.
    toolIdentityRefs = @["gcc"])

proc emitLinkAction(projectRoot, ccExe: string;
                    member: CCppAutotoolsMember;
                    objFiles: seq[string];
                    compileActionIds: seq[string]): BuildActionDef =
  ## ``gcc -o <bin> <objs>`` link action for an ``executable`` member.
  let binaryOutput = binaryPathFor(projectRoot, member.name)
  createDir(extendedPath(parentDir(binaryOutput)))
  var argv = @[ccExe, "-o", binaryOutput]
  for obj in objFiles:
    argv.add(obj)
  buildAction(
    id = "ccpp-autotools-link-" & sanitizeNamePart(member.name),
    call = inlineExecCall(argv, projectRoot),
    deps = compileActionIds,
    inputs = objFiles,
    outputs = @[binaryOutput],
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.executable.link",
    # M9.N Batch B: gcc link step.
    toolIdentityRefs = @["gcc"])

proc emitArchiveAction(projectRoot, arExe: string;
                       member: CCppAutotoolsMember;
                       objFiles: seq[string];
                       compileActionIds: seq[string]): BuildActionDef =
  ## ``ar rcs lib<name>.a <objs>`` archive action for a static library.
  let archiveOutput = staticLibraryPathFor(projectRoot, member.name)
  createDir(extendedPath(parentDir(archiveOutput)))
  var argv = @[arExe, DeterministicArModifiers, archiveOutput]
  for obj in objFiles:
    argv.add(obj)
  buildAction(
    id = "ccpp-autotools-archive-" & sanitizeNamePart(member.name),
    call = inlineExecCall(argv, projectRoot),
    deps = compileActionIds,
    inputs = objFiles,
    outputs = @[archiveOutput],
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.library-static.archive",
    # M9.N Batch B: ar archive step.
    toolIdentityRefs = @["ar"])

proc emitForMember(projectRoot, ccExe, arExe: string;
                   target: CCppAutotoolsEmitTarget;
                   configureStamp: string;
                   configureActionId: string):
                     tuple[compiles: seq[BuildActionDef];
                           terminal: BuildActionDef] =
  let objDir = objDirFor(projectRoot, target.member.name)
  createDir(extendedPath(objDir))
  var compileActions: seq[BuildActionDef] = @[]
  var objFiles: seq[string] = @[]
  var compileIds: seq[string] = @[]
  for source in target.sourceFiles:
    let objFile = objFileFor(objDir, source)
    let depFile = objFile & ".d"
    objFiles.add(objFile)
    let action = emitCompileAction(projectRoot, ccExe, target.member,
      source, objFile, depFile, configureStamp, configureActionId)
    compileActions.add(action)
    compileIds.add(action.id)
  case target.member.kind
  of catmkExecutable:
    let link = emitLinkAction(projectRoot, ccExe, target.member, objFiles,
      compileIds)
    (compileActions, link)
  of catmkLibraryStatic:
    let archive = emitArchiveAction(projectRoot, arExe, target.member,
      objFiles, compileIds)
    (compileActions, archive)

proc syntheticPackage(projectRoot: string;
                      members: seq[CCppAutotoolsMember]): PackageDef =
  var name = "c_cpp_autotools_convention"
  if members.len > 0:
    name = sanitizeNamePart(members[0].name)
  let projectMatch = resolveProjectFile(projectRoot)
  let sourceFile =
    if projectMatch.path.len > 0: projectMatch.path
    else: projectRoot / LegacyProjectFileName
  PackageDef(
    packageName: name,
    sourceFile: sourceFile,
    hasDevEnv: false,
    devEnvBodyHash: "",
    toolUses: @[])

# ---------------------------------------------------------------------------
# Mode B emitters (spec §lines 121-137)
# ---------------------------------------------------------------------------

proc modeBBuildDir(projectRoot: string): string =
  ## Out-of-tree build dir (``<scratch>/_build``). Spec line 37 + 127.
  scratchPathFor(projectRoot) / ModeBBuildSubdir

proc modeBStageDir(projectRoot: string): string =
  ## DESTDIR staging root (``<scratch>/stage``). Spec line 131.
  scratchPathFor(projectRoot) / ModeBStageSubdir

proc modeBConfigureScriptDir(projectRoot: string): string =
  ## Directory that holds the ``configure`` script. For an in-tree
  ## source the project root; for a fetched tarball the extracted ``src``
  ## sub-tree. Mode B runs ``<pkg>/configure`` from the build dir, so we
  ## need the relative path back to this directory.
  if fileExists(extendedPath(projectRoot / "configure")) or
      fileExists(extendedPath(projectRoot / "configure.ac")):
    projectRoot
  elif fileExists(extendedPath(projectRoot / "src" / "configure")) or
      fileExists(extendedPath(projectRoot / "src" / "configure.ac")):
    projectRoot / "src"
  else:
    projectRoot

proc renderModeBConfigureScript(projectRoot: string;
                                needAutoreconf: bool;
                                configureFlags: seq[string];
                                hostTriple: string): string =
  ## sh-c body for the Mode-B configure action (spec §lines 124-129):
  ##
  ##   # Repo-checkout shape only:
  ##   autoreconf -fi <pkg-source-root>
  ##   # Both shapes (from a per-action build dir):
  ##   <pkg>/configure --prefix=/ [--host=<triple>] \
  ##                   --disable-dependency-tracking
  ##
  ## Runs out-of-tree: ``mkdir -p _build && cd _build`` then invokes the
  ## ``configure`` script via its path relative to the build dir.
  let srcDir = modeBConfigureScriptDir(projectRoot)
  let buildDir = modeBBuildDir(projectRoot)
  let escSrc = srcDir.replace("\\", "/").replace("\"", "\\\"")
  let escBuild = buildDir.replace("\\", "/").replace("\"", "\\\"")
  var parts: seq[string] = @[]
  parts.add("set -e")
  if needAutoreconf:
    # Repo-checkout shape — regenerate the build machinery in the source
    # tree before configuring (spec line 125).
    parts.add("autoreconf -fi \"" & escSrc & "\"")
  # Out-of-tree build directory (spec line 37 + 127).
  parts.add("mkdir -p \"" & escBuild & "\"")
  parts.add("cd \"" & escBuild & "\"")
  # Absolute path to the configure script keeps the invocation robust
  # regardless of the build dir's relative depth.
  var configureCmd = "\"" & escSrc & "/configure\" --prefix=/"
  if hostTriple.len > 0:
    configureCmd.add(" --host=\"")
    configureCmd.add(hostTriple.replace("\"", "\\\""))
    configureCmd.add("\"")
  configureCmd.add(" --disable-dependency-tracking")
  for flag in configureFlags:
    configureCmd.add(" \"")
    configureCmd.add(flag.replace("\"", "\\\""))
    configureCmd.add("\"")
  parts.add(configureCmd)
  parts.join("; ")

proc emitModeBConfigureAction(projectRoot, shExe: string;
                              needAutoreconf: bool;
                              configureFlags: seq[string];
                              hostTriple: string;
                              extraDeps: seq[string];
                              extraInputs: seq[string]): BuildActionDef =
  ## Mode-B configure action. Inputs are declared as the full package
  ## source tree (spec line 135 "Inputs declared as the full package
  ## source tree; io-monitor extends") plus any fetch-stamp dep; the
  ## monitor captures the rest. Output is the generated build-dir
  ## Makefile so downstream make actions sequence after it.
  let buildDir = modeBBuildDir(projectRoot)
  createDir(extendedPath(buildDir))
  let script = renderModeBConfigureScript(projectRoot, needAutoreconf,
    configureFlags, hostTriple)
  let argv = @[shExe, "-c", script]
  # Declare the full source tree as inputs (spec line 135). For a fetched
  # tarball the tree is materialised by the fetch action; we still list
  # the configure-relevant scaffolding so per-file invalidation works
  # before the first monitored run, and io-monitor extends the set.
  var inputs = collectAutotoolsSources(modeBConfigureScriptDir(projectRoot))
  for ei in extraInputs:
    if ei notin inputs:
      inputs.add(ei)
  let outputs = @[buildDir / "Makefile"]
  buildAction(
    id = "ccpp-autotools-modeb-configure",
    call = inlineExecCall(argv, projectRoot),
    deps = extraDeps,
    inputs = inputs,
    outputs = outputs,
    pool = "compile",
    # Monitored: io-monitor captures the real dependency set the
    # autoconf/m4 cascade + compiler probes read (spec line 135 + the
    # Phase-1 SIP-safe launch). Not degraded to declared-only.
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.modeb.configure",
    toolIdentityRefs = @["autoreconf", "make", "gcc", "sh"])

proc emitModeBMakeAction(projectRoot, makeExe: string;
                         jobs: int;
                         configureActionId: string): BuildActionDef =
  ## Mode-B ``make -j<n>`` action (spec line 130). Runs in the
  ## out-of-tree build dir; depends on the configure action.
  let buildDir = modeBBuildDir(projectRoot)
  let argv = @[makeExe, "-C", buildDir, "-j" & $jobs]
  buildAction(
    id = "ccpp-autotools-modeb-make",
    call = inlineExecCall(argv, projectRoot),
    deps = @[configureActionId],
    inputs = @[buildDir / "Makefile"],
    # The full compiled tree lands under the build dir; we don't
    # enumerate every object (the monitor + the install action's deps
    # carry sequencing). Declare a sentinel so the engine records
    # success.
    outputs = @[],
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.modeb.make",
    toolIdentityRefs = @["make", "gcc", "sh"])

proc emitModeBInstallAction(projectRoot, makeExe: string;
                            jobs: int;
                            makeActionId: string): BuildActionDef =
  ## Mode-B ``make DESTDIR=<stage> install`` action (spec line 131).
  ## Lifts the install tree into ``<stage>``. The tree itself is the
  ## declared artifact, including partial and empty installations.
  let buildDir = modeBBuildDir(projectRoot)
  let stageDir = modeBStageDir(projectRoot)
  createDir(extendedPath(stageDir))
  # Pass DESTDIR as a make command-line override (always wins over a
  # Makefile-level assignment) so the install tree is redirected into
  # the staging root rather than the real ``/``.
  let installArgv = @[makeExe, "-C", buildDir, "-j" & $jobs,
    "DESTDIR=" & stageDir, "install"]
  # Empty and partial installs are valid; the action owns the staged tree,
  # including its existence when make has nothing to install.
  let argv = @["sh", "-c", "mkdir -p " & quoteShell(stageDir) &
    " && " & installArgv.quoteShellCommand()]
  # Artifacts lifted from ``<stage>/{bin,lib,include,share}`` (spec
  # lines 136-137). With ``--prefix=/`` these land directly under
  # ``<stage>/{bin,lib,include,share}``.
  let outputs = @[stageDir]
  buildAction(
    id = "ccpp-autotools-modeb-install",
    call = inlineExecCall(argv, projectRoot),
    deps = @[makeActionId],
    inputs = @[],
    outputs = outputs,
    pool = "compile",
    dependencyPolicy = automaticMonitorPolicy(),
    commandStatsId = "ccpp-autotools.modeb.install",
    toolIdentityRefs = @["make", "gcc", "sh"])

proc emitModeBActions(projectRoot, shExe, makeExe: string;
                      needAutoreconf: bool;
                      configureFlags: seq[string];
                      hostTriple: string;
                      configureDeps: seq[string];
                      configureInputsExtra: seq[string]):
                        seq[BuildActionDef] =
  ## Emit the full Mode-B action triple: configure → make -j → make
  ## DESTDIR install (spec §lines 121-137). Returns the actions in
  ## dependency order so the caller can register them + build a target.
  # ``-j<n>``: cap at 8 like the DSL constructor (M9.R.14c.1) to bound
  # memory/CPU pressure; matches ``make -j<n>`` in the spec (line 130).
  let jobs = max(1, min(countProcessors(), 8))
  let configureAction = emitModeBConfigureAction(projectRoot, shExe,
    needAutoreconf, configureFlags, hostTriple, configureDeps,
    configureInputsExtra)
  let makeAction = emitModeBMakeAction(projectRoot, makeExe, jobs,
    configureAction.id)
  let installAction = emitModeBInstallAction(projectRoot, makeExe, jobs,
    makeAction.id)
  @[configureAction, makeAction, installAction]

proc cCppAutotoolsEmitFragment(projectRoot: string;
                               request: ProviderGraphRequest):
                                 GraphFragment {.gcsafe.} =
  ## Convention entry — emit configure + per-source + link/archive
  ## actions, hand the bundle to ``buildPackageFragment``.
  {.cast(gcsafe).}:
    let source = readReprobuildSource(projectRoot)
    let members = extractMembers(source)
    if members.len == 0:
      let projectMatch = resolveProjectFile(projectRoot)
      let projectFile =
        if projectMatch.path.len > 0: projectMatch.path
        else: projectRoot / LegacyProjectFileName
      raise newException(ValueError,
        "c-cpp-autotools convention: no executable or library members " &
          "declared in " & projectFile)
    let ccExe = ccCompiler()
    if ccExe.len == 0:
      raise newException(ValueError,
        "c-cpp-autotools convention: no C compiler on PATH")
    let arExe = arDriver()
    let makeExe = makeExecutable()
    if makeExe.len == 0:
      raise newException(ValueError,
        "c-cpp-autotools convention: no 'make' on PATH")
    let shExe = shExecutable()
    if shExe.len == 0:
      raise newException(ValueError,
        "c-cpp-autotools convention: no 'sh' on PATH; the configure " &
          "script and the autoreconf+configure compound require a " &
          "POSIX shell")
    let needAutoreconf = not hasGeneratedConfigure(projectRoot)
    if needAutoreconf and autoreconfExecutable().len == 0:
      raise newException(ValueError,
        "c-cpp-autotools convention: no 'autoreconf' on PATH and no " &
          "checked-in 'configure' script — cannot generate the build " &
          "scaffolding")
    let makefileAmPath = projectRoot / "Makefile.am"
    let makefileAm = try: readFile(extendedPath(makefileAmPath)) except CatchableError: ""
    if makefileAm.len == 0:
      raise newException(ValueError,
        "c-cpp-autotools convention: Makefile.am missing at " &
          makefileAmPath)
    # Spec §lines 113-137: a gnulib-shaped ``Makefile.am`` (recursive
    # SUBDIRS / helper-archive LDADD / conditionals / custom recipes) —
    # or an explicit force — escapes Mode A's per-source lift and
    # delegates the whole build to Mode B (configure → make -j → make
    # DESTDIR install). Decide once, up front, so Mode A's strict
    # per-member source resolution doesn't raise on a package destined
    # for delegation.
    let useModeB = shouldUseModeB(projectRoot, makefileAm)
    # DSL-port M9.K: look up the DSL package name and read the M9.H
    # fetch spec + M9.I configure flag seq against that key.
    let dslPackageName = extractFirstPackageName(source)
    let fetchSpec =
      if dslPackageName.len > 0: registeredFetchSpec(dslPackageName)
      else: DslFetchSpec()
    let hasFetch = fetchSpec.url.len > 0 and fetchSpec.hashHex.len > 0
    # M9.R.6.1: ``registeredBuildFlags`` registry retired; recipes route
    # configureFlags through an explicit ``build:`` calling
    # ``autotools_package(...)``.
    let configureFlags: seq[string] = @[]
    # Cross-compile triple (spec line 128 ``[--host=<triple>]`` + line
    # 109). The standard request carries no cross target in this
    # surface, so it stays empty (native build) — wired through here so
    # a future cross-aware request slots in without touching the
    # emitters.
    let hostTriple = ""
    let pkg = syntheticPackage(projectRoot, members)

    if useModeB:
      # ----- Mode B: crude delegation (spec §lines 121-137) -----
      let registerModeB = proc() =
        discard buildPool("compile", 8'u32)
        var allActions: seq[BuildActionDef] = @[]
        var configureDeps: seq[string] = @[]
        var configureInputsExtra: seq[string] = @[]
        if hasFetch:
          discard buildPool("fetch", 2'u32)
          let fetchAct = emitFetchAction(projectRoot, dslPackageName, fetchSpec)
          allActions.add(fetchAct)
          configureDeps.add(fetchAct.id)
          configureInputsExtra.add(fetchStampPath(projectRoot, fetchSpec.hashHex))
        for act in emitModeBActions(projectRoot, shExe, makeExe,
            needAutoreconf, configureFlags, hostTriple,
            configureDeps, configureInputsExtra):
          allActions.add(act)
        defaultTarget(target("default", allActions))
      result = buildPackageFragment(pkg, request, registerModeB,
        includeDefault = false)
      return

    # ----- Mode A: fine-grained per-source build (primary) -----
    var targets: seq[CCppAutotoolsEmitTarget] = @[]
    for member in members:
      let target = resolveAutotoolsTarget(projectRoot, makefileAm, member)
      if target.sourceFiles.len == 0:
        raise newException(ValueError,
          "c-cpp-autotools convention: no .c sources resolved for " &
            "member '" & member.name & "' under " & projectRoot &
            " (looked for a matching <target>_SOURCES line in " &
            makefileAmPath & ")")
      targets.add(target)
    let registerAll = proc() =
      discard buildPool("compile", 8'u32)
      var allActions: seq[BuildActionDef] = @[]
      var configureDeps: seq[string] = @[]
      var configureInputsExtra: seq[string] = @[]
      if hasFetch:
        discard buildPool("fetch", 2'u32)
        let fetchAct = emitFetchAction(projectRoot, dslPackageName, fetchSpec)
        allActions.add(fetchAct)
        configureDeps.add(fetchAct.id)
        configureInputsExtra.add(fetchStampPath(projectRoot, fetchSpec.hashHex))
      let configurePair = emitConfigureAction(projectRoot, shExe,
        needAutoreconf, configureFlags, configureDeps,
        configureInputsExtra)
      allActions.add(configurePair.action)
      for target in targets:
        let emitted = emitForMember(projectRoot, ccExe, arExe, target,
          configurePair.stamp, configurePair.action.id)
        for a in emitted.compiles:
          allActions.add(a)
        allActions.add(emitted.terminal)
      defaultTarget(target("default", allActions))
    result = buildPackageFragment(pkg, request, registerAll,
      includeDefault = false)

proc cCppAutotoolsConvention*(): LanguageConvention =
  LanguageConvention(
    name: "c-cpp-autotools",
    recognize: cCppAutotoolsRecognize,
    emitFragment: cCppAutotoolsEmitFragment)
