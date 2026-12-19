proc identText(node: NimNode): string =
  case node.kind
  of nnkIdent, nnkSym:
    result = $node
  of nnkAccQuoted:
    result = ""
    for child in node:
      result.add(identText(child))
  of nnkOutTy:
    # The Nim keyword ``out`` is parsed as an ``OutTy`` node when it
    # appears in a position that could begin an ``out T`` parameter
    # type annotation. In CLI parameter declarations (``flag out is
    # string``) and ``outputs`` statements the name ``out`` is a plain
    # identifier, so we project ``OutTy`` back to its literal spelling
    # rather than calling ``repr`` (which produces ``"out string"`` or
    # similar when the OutTy node has children).
    result = "out"
  else:
    result = node.repr

proc stringLiteral(node: NimNode): string =
  ## The `else` branch is load-bearing and is NOT a value accessor: several
  ## call sites pass an identifier on purpose (``executable foo`` names its
  ## binary with an ident, ``call`` heads, interface command names), and rely
  ## on getting the ident's spelling back.
  ##
  ## That makes it the wrong helper for a *value* field. On a `const` or a
  ## `func` call it returns the SOURCE TEXT, which the emitters then
  ## `escForCode` into the generated literal — so `sha256 = PinnedSha` reaches
  ## the registry as the 9-character string `PinnedSha`. No error, no warning,
  ## a plausible wrong value in the one field where wrong is most expensive.
  ## Value fields must use `exprCode` below instead.
  case node.kind
  of nnkStrLit..nnkTripleStrLit:
    result = node.strVal
  else:
    result = node.repr

proc isStrLit(node: NimNode): bool =
  not node.isNil and node.kind in {nnkStrLit..nnkTripleStrLit}

proc exprCode(node: NimNode): string =
  ## Source text for a *value* field, to be spliced VERBATIM into the
  ## generated literal so the Nim COMPILER evaluates it rather than this
  ## macro. Transform, don't evaluate.
  ##
  ## A literal is still normalised through `escape()` so the emitted source is
  ## byte-identical to what the previous `escForCode(stringLiteral(...))` path
  ## produced — the literal case must not shift at all. Anything else is
  ## emitted unchanged and resolved in the call-site scope, which is what
  ## makes a shared vocabulary (`condaUrl(...)`, `binDir(plConda)`) usable at
  ## the point of declaration.
  if node.isNil: "\"\""
  elif node.isStrLit: node.strVal.escape()
  else: node.repr

proc litText(node: NimNode): string =
  ## The value, but ONLY when it is a literal — otherwise the empty string.
  ##
  ## Macro-time validation (whitelists, relative-path checks) can only inspect
  ## text it actually has. Callers must treat "" as "not knowable here" and
  ## skip the check rather than reject the declaration: the alternative is
  ## refusing every expression, which is the restriction being removed.
  if node.isStrLit: node.strVal else: ""

proc requireStrLit(node: NimNode; what: string): string =
  ## For the fields the macro genuinely must KNOW, because it uses the text to
  ## do something at compile time — deduplicate it, generate a file from it,
  ## key a table by it. Those cannot take an expression, and the honest answer
  ## is to say so.
  ##
  ## What they must not do is call `stringLiteral` and accept its `.repr`
  ## fallback, which turns `alias = ShortFlag` into the alias "ShortFlag" —
  ## wrong, silent, and discovered only when the flag fails to parse.
  if not node.isStrLit:
    error(what & " must be a string literal: it is used at compile time and " &
      "the macro cannot evaluate an expression here", node)
  node.strVal

proc foldStrLitConcat(node: NimNode; what: string): string =
  ## Like `requireStrLit`, but folds a `"a" & "b" & "c"` chain of string
  ## literals into one compile-time string.
  ##
  ## `requireStrLit` exists to refuse EXPRESSIONS whose value the macro cannot
  ## know. A concatenation of literals is not one of those: every operand is
  ## present in the AST, so the text IS knowable and refusing it would only
  ## force the author onto one unwrappable line. The distinction is kept
  ## narrow on purpose — only `&`, only between string literals; anything
  ## else still goes through `requireStrLit`'s error.
  ##
  ## Added for M6's `nonDeterminism ... justification = "..."`, which is
  ## prose: a rule that made the reason hard to write would be a rule that
  ## encouraged short, uninformative reasons.
  if node.kind == nnkInfix and node.len == 3 and node[0].eqIdent("&"):
    return foldStrLitConcat(node[1], what) & foldStrLitConcat(node[2], what)
  requireStrLit(node, what)

proc codeOrEmpty(code: string): string =
  ## Emit-side companion to `exprCode`. An unset field holds no source at all,
  ## and splicing "" would produce `field: ,` — a syntax error in the generated
  ## literal rather than the empty string that was meant.
  if code.len == 0: "\"\"" else: code

proc stringSeqLiteral(node: NimNode): seq[string] =
  let values =
    if node.kind == nnkPrefix and node.len == 2 and node[0].eqIdent("@"):
      node[1]
    else:
      node
  if values.kind notin {nnkBracket, nnkPar}:
    error("expected a string sequence literal", node)
  for item in values:
    result.add(requireStrLit(item, "string sequence element"))

proc intLiteral(node: NimNode; fallback: int): int =
  case node.kind
  of nnkIntLit..nnkUInt64Lit:
    int(node.intVal)
  else:
    fallback

proc boolLiteral(node: NimNode; fallback: bool): bool =
  if node.kind == nnkIdent:
    case ($node).normalize
    of "true": true
    of "false": false
    else: fallback
  else:
    fallback

proc recordedSourceFile(node: NimNode): string =
  ## The file of `node`'s source site as the DSL RECORDS it in the compiled
  ## program. Nim's line information is always absolute; a recipe-relative
  ## provider compile names the recipe's own files relative to it instead
  ## (`recipeSourceName`), so the provider binary describes the copy of the
  ## recipe it runs beside and may be served to another copy
  ## (Hermetic-Builds-And-Path-Independence.md §"Engine-internal recipe
  ## compiles"). Every site the DSL serializes goes through this proc or
  ## `lineFile`; a raw `lineInfoObj().filename` in emitted code would put the
  ## recipe's absolute path into the binary and make it location-bound.
  ## Compile-time-only uses (reading the file, resolving a sibling) keep the
  ## absolute name.
  recipeSourceName(node.lineInfoObj().filename)

proc recordedSourceDir(node: NimNode): string =
  ## The directory of `node`'s recorded source file (`recordedSourceFile`):
  ## absolute under an anchor or outside a recipe-relative compile, relative
  ## to the recipe otherwise -- `.` for the recipe's own directory, never
  ## the empty string, which a reader takes for "not recorded".
  let dir = parentDir(recordedSourceFile(node))
  if dir.len == 0: "." else: dir

proc lineFile(node: NimNode): tuple[file: string; line: int] =
  ## The source site the DSL RECORDS for `node`: `recordedSourceFile` and
  ## the line.
  (recordedSourceFile(node), node.lineInfoObj().line)

proc calleeName(node: NimNode): string =
  if node.kind in {nnkCall, nnkCommand} and node.len > 0:
    identText(node[0])
  else:
    ""

proc namedValue(node: NimNode; name: string): NimNode =
  if node.kind == nnkExprEqExpr and identText(node[0]).normalize ==
      name.normalize:
    node[1]
  else:
    nil

# The ``cli:`` grammar is clispec's; reprobuild's build-graph vocabulary in
# it (roles, outputs, dependencyPolicy, nonDeterminism, subTools, ...) is the
# extension in ``cli_extension.nim``.
include "cli_extension"

proc parseLockFileDesignation(stmt: NimNode; owner: string): string =
  ## Named-Lock-Files NLF-M7 (§4.3) — the one-line designation
  ## ``lockFile <name>`` written at an artifact or at a package.
  ##
  ## The argument is a bare identifier, not a string, and §4.9 says why that
  ## is the design and not a preference: "Being a bare **symbol** rather than
  ## a string is what makes this diagnostic possible … strings are for names
  ## that cross a boundary and cannot be checked; symbols are for names the
  ## compiler can verify."
  ##
  ## Both spellings the parser meets are accepted: ``lockFile hostTools``
  ## (Command, argument at [1]) and ``lockFile: hostTools`` (Call with a
  ## synthetic StmtList), the same unwrap ``name:`` already needs.
  if stmt.len < 2:
    error("lockFile expects a declared lock-file name, e.g. " &
      "`lockFile hostTools` (" & owner & ")", stmt)
  var nameNode = stmt[1]
  if nameNode.kind == nnkStmtList and nameNode.len == 1:
    nameNode = nameNode[0]
  if nameNode.kind notin {nnkIdent, nnkSym, nnkAccQuoted}:
    error("lockFile expects a bare identifier naming a declared lock file, " &
      "not " & $nameNode.kind & " (" & owner & ")", nameNode)
  identText(nameNode)

proc parseExecutable(packageName: string; node: NimNode): ExecutableDef =
  ## Accepts the same two shapes ``parseLibrary`` does — and says so here
  ## because ``parseLibrary``'s own docstring already claims to "mirror
  ## parseExecutable" on exactly this point:
  ##
  ##   ``executable foo``                — bare command, no body.
  ##   ``executable foo:`` + indented body — ``name:`` / ``lockFile`` /
  ##                                         ``cli:`` / the implicit-target
  ##                                         hook / ``discard``.
  ##
  ## The bare form used to CRASH the macro. ``let body = node[2]`` ran
  ## unconditionally, and a bare ``executable foo`` parses to a two-child
  ## ``nnkCommand`` — so the author got ``Error: index 2 not in 0 .. 1``
  ## pointing into ``macros_a.nim``, with nothing naming their own
  ## declaration or telling them a body was required. ``parseLibrary``
  ## has had the arity guard since M12 and ``library foo`` is covered by
  ## ``test_library_macro.nim``'s "Case 1"; the executable side simply
  ## never grew either.
  ##
  ## NOTE for recipe authors, because the guard makes the bare form parse
  ## and NOT because it makes it advisable: ``binaryName`` defaults to the
  ## Nim IDENT, so a bare ``executable ctCli`` declares an artifact named
  ## ``ctCli``. Whenever the on-disk basename differs from the ident —
  ## hyphenated or snake_case names, which is most of them — write the
  ## explicit ``name:``.
  let loc = lineFile(node)
  if node.len < 2:
    error("executable expects a name", node)
  result.exportName = identText(node[1])
  result.binaryName = result.exportName
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  if node.len < 3:
    return
  let body = node[2]
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    case calleeName(stmt).normalize
    of "name":
      # ``name: "value"`` parses as ``Call(Ident "name", StmtList(StrLit
      # "value"))`` because the colon introduces a block. Unwrap the
      # synthetic StmtList so the literal extraction sees the raw
      # StrLit (otherwise ``stringLiteral`` falls back to ``node.repr``
      # and yields ``"\n\"value\""``, a bug that silently corrupted
      # every package's binary basename until this fix). Authors may
      # also write ``name "value"`` (Command form) — that variant lands
      # the StrLit directly at ``stmt[1]`` and skips the unwrap.
      var nameNode = stmt[1]
      if nameNode.kind == nnkStmtList and nameNode.len == 1:
        nameNode = nameNode[0]
      result.binaryName = stringLiteral(nameNode)
    of "lockfile":
      result.lockFile = parseLockFileDesignation(stmt,
        "executable " & result.exportName)
    of "cli":
      # One source-order pass over the block (clispec's grammar, this
      # repository's ``cli_extension`` vocabulary): ``outputs`` statements
      # are validated against the parameters visible where they appear, and
      # every subcommand inherits what its enclosing scopes declared.
      result.commands.add(parseReproCliBlock(packageName, result.exportName,
        stmt[1]))
    else:
      # Named-Targets M0: detect the
      # ``implicitTargetName(call: T): string = body`` shape, which
      # Nim parses as ``Call(ObjConstr(Ident "implicitTargetName",
      # ExprColonExpr(call, T)), StmtList(...))``. We only flip the
      # inspection bit here; ``collectImplicitTargetNameHooks`` (in
      # ``macros_b``) emits the actual proc. The M1 engine reads
      # ``hasImplicitTargetNameHook`` to decide whether to invoke it.
      if stmt.kind in {nnkCall, nnkCommand} and stmt.len == 2 and
          stmt[0].kind == nnkObjConstr and stmt[0].len >= 1 and
          identText(stmt[0][0]).normalize == "implicittargetname":
        result.hasImplicitTargetNameHook = true
        # Named-Targets M1: capture the user-written parameter type from
        # the first ``ExprColonExpr`` (``call: T``) so the wrapper
        # emitted at every typed-tool call site can construct a ``T``
        # instance from the call's flag values. We deliberately use the
        # raw ``.repr`` form: Nim parses generic types like
        # ``MyCall[Foo]`` as a single AST node and we want to round-trip
        # whatever the author wrote (including qualified names from
        # imported modules).
        if stmt[0].len >= 2 and stmt[0][1].kind == nnkExprColonExpr and
            stmt[0][1].len == 2:
          result.implicitTargetNameHookCallType = stmt[0][1][1].repr

proc libraryKindLiteral(node: NimNode; fallback: LibraryKind): LibraryKind =
  ## Parse a ``kind:`` value inside a ``library foo:`` body. Accepts
  ## either an identifier (``static``, ``shared``, ``both``,
  ## ``header-only`` / ``headerOnly``), an ``AccQuoted`` form (e.g.
  ## `` `header-only` ``), or a string literal of the same tokens. Raises
  ## a compile-time error for unrecognised inputs so typos surface early
  ## instead of silently producing ``lkStatic``.
  discard fallback
  var text: string
  case node.kind
  of nnkStrLit..nnkTripleStrLit:
    text = node.strVal
  of nnkAccQuoted:
    # `` `header-only` `` parses to ``AccQuoted(header, -, only)``.
    # Reconstruct the original token by concatenating the children.
    text = ""
    for child in node:
      text.add(identText(child))
  else:
    text = identText(node)
  let norm = text.normalize
  case norm
  of "static", "lkstatic":
    lkStatic
  of "shared", "lkshared", "dynamic":
    lkShared
  of "both", "lkboth":
    lkBoth
  of "header-only", "headeronly", "lkheaderonly":
    lkHeaderOnly
  else:
    error("library kind must be one of: static, shared, both, header-only " &
      "(got '" & text & "')", node)
    lkStatic

proc parseOutputDef(packageName: string; node: NimNode): OutputDef =
  ## Recipe-Val M8: parse a single ``output <name>:`` entry inside a
  ## package's ``outputs:`` block. The body grammar mirrors
  ## ``parseLibrary``: optional ``paths = ["..."]`` line + optional
  ## ``inheritsDefault: true``. Everything else is forward-compat ignored.
  discard packageName
  let loc = lineFile(node)
  if node.len < 2:
    error("output expects a name", node)
  result.name = identText(node[1])
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  if node.len < 3:
    return
  let body = node[2]
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    case calleeName(stmt).normalize
    of "paths":
      if stmt.len < 2:
        error("output paths = requires a value", stmt)
      # ``paths = ["bin/*"]`` parses to ``Call(paths, StmtList(Bracket))``
      # or ``Asgn(paths, Bracket)`` depending on shape; handle both.
      var valueNode = stmt[1]
      while valueNode.kind == nnkStmtList and valueNode.len == 1:
        valueNode = valueNode[0]
      result.paths = stringSeqLiteral(valueNode)
    of "inheritsdefault":
      if stmt.len < 2:
        error("output inheritsDefault: requires a bool value", stmt)
      var valueNode = stmt[1]
      while valueNode.kind == nnkStmtList and valueNode.len == 1:
        valueNode = valueNode[0]
      result.inheritsDefault = boolLiteral(valueNode, false)
    of "discard":
      discard
    else:
      # Unknown body member — silently ignore for forward compatibility.
      discard

proc parseOutputsBlock(packageName: string; node: NimNode;
                       outputs: var seq[OutputDef]) =
  ## Recipe-Val M8: parse the package-block ``outputs:`` section.
  ## Body shape: one ``output <name>:`` call per logical Nix-style
  ## output. The orchestrator validates uniqueness; this proc only
  ## extracts the data.
  if node.len < 2:
    return
  let body = node[node.len - 1]
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    if calleeName(stmt).normalize == "output":
      outputs.add(parseOutputDef(packageName, stmt))

proc parseSourceGitlinks(libraryName: string; stmt: NimNode):
    seq[GitlinkSourceRequirement] =
  ## Cross-Repo-Source-Consumption §4.2a.2a: the bounded ``sourceGitlinks``
  ## form. It accepts ONLY a literal sequence of normalized
  ## repository-relative paths::
  ##
  ##   sourceGitlinks:
  ##     "src/isonim/layout/yoga"
  ##
  ## (or ``sourceGitlinks: "a"`` / ``sourceGitlinks "a"`` for one path).
  ## Everything else is a compile error rather than the library body's
  ## usual unknown-member warning: the declaration is mandatory source
  ## semantics, so a statement inside it that does nothing must not compile.
  ## In particular no action, command, script, pool, environment, output,
  ## branch or revision field exists — the URL and commit come from the
  ## selected source's ``.gitmodules`` and gitlink, and acquisition is the
  ## engine's fixed operation, not a program the recipe supplies.
  let ctx = "library " & libraryName & " sourceGitlinks"
  if stmt.len < 2:
    error(ctx & ": requires at least one literal gitlink path", stmt)
  var items: seq[NimNode] = @[]
  for i in 1 ..< stmt.len:
    let arg = stmt[i]
    if arg.kind == nnkStmtList:
      for child in arg:
        items.add(child)
    else:
      items.add(arg)
  if items.len == 0:
    error(ctx & ": requires at least one literal gitlink path", stmt)
  for item in items:
    case item.kind
    of nnkStrLit, nnkRStrLit, nnkTripleStrLit:
      let path = item.strVal
      let problem = gitlinkRequirementPathProblem(path)
      if problem.len > 0:
        error(ctx & ": '" & path & "' " & problem & "; a gitlink path is " &
          "a normalized repository-relative path such as " &
          "\"src/vendor/lib\"", item)
      result.add(GitlinkSourceRequirement(relativePath: path))
    of nnkCommentStmt:
      discard
    else:
      let member = calleeName(item)
      error(ctx & ": only literal gitlink path strings are accepted" &
        (if member.len > 0: ", not '" & member & "'" else: "") &
        "; the URL and commit are derived from the source's .gitmodules " &
        "and gitlink, and no action, command, script, pool, environment, " &
        "output, branch or revision field exists", item)

proc parseLibrary(packageName: string; node: NimNode): LibraryDef =
  ## Mirrors ``parseExecutable``. Accepts two shapes:
  ##
  ##   ``library foo``                — bare command, no body. Defaults
  ##                                    to ``kind = lkStatic``.
  ##   ``library foo:`` + indented body — body may be ``discard`` or
  ##                                       carry a ``kind: <name>`` line.
  ##
  ## The body grammar deliberately stays minimal in M12: a single
  ## ``kind:`` setter is the only recognised field. Future fields plug in
  ## here without breaking older sources.
  discard packageName
  let loc = lineFile(node)
  if node.len < 2:
    error("library expects a name", node)
  result.name = identText(node[1])
  result.kind = lkStatic
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  if node.len < 3:
    return
  let body = node[2]
  if body.kind != nnkStmtList:
    return
  for stmt in body:
    case calleeName(stmt).normalize
    of "lockfile":
      result.lockFile = parseLockFileDesignation(stmt,
        "library " & result.name)
    of "kind":
      if stmt.len < 2:
        error("library kind: requires a value", stmt)
      # ``kind: shared`` parses to ``Call(kind, StmtList(shared))``; the
      # ``StmtList`` wraps a single identifier (or AccQuoted for
      # ``header-only``). Walk through to the leaf so
      # ``libraryKindLiteral`` sees the bare ident/literal.
      var valueNode = stmt[1]
      while valueNode.kind == nnkStmtList and valueNode.len == 1:
        valueNode = valueNode[0]
      result.kind = libraryKindLiteral(valueNode, result.kind)
    of "exportedpath":
      # Cross-Repo-Source-Consumption SC-11 (§4.2a.4): the optional
      # ``exportedPath: "<dir>"`` setter names the producer-relative Nim
      # library source root a consumer threads onto its ``nim c --path:``.
      # Defaults (empty) to the convention ``"src"`` at the splice seam.
      # ``exportedPath: "lib"`` parses to ``Call(exportedPath,
      # StmtList(<lit>))``; walk to the leaf string literal.
      #
      # The value is stored as the ``.repr`` of the source node and inlined
      # VERBATIM into the generated source, so the outer ``parseStmt``
      # re-parses it in the call-site scope and the Nim compiler evaluates it.
      # This is the same "reparse" hook the typed-output ``pathExpr`` uses
      # ("Inline the user's pathExpr source verbatim", below).
      #
      # It used to demand ``nnkStrLit``. That restriction came from the macro
      # re-serialising a known value back into source text: to emit a literal
      # you must first BE a literal. Storing the expression instead means a
      # `const`, a `func` call such as ``sharedLibDir(plConda)``, or anything
      # else the compiler can fold is accepted without the macro evaluating —
      # or even inspecting — it.
      if stmt.len < 2:
        error("library exportedPath: requires a string value", stmt)
      var pathNode = stmt[1]
      while pathNode.kind == nnkStmtList and pathNode.len == 1:
        pathNode = pathNode[0]
      # NOTE the two lifetimes of this field. On the macro-time ``LibraryDef``
      # built here it carries the EXPRESSION SOURCE; on the runtime
      # ``LibraryDef`` produced by the emitted literal it carries the evaluated
      # VALUE. They are different instances, and the emitter is the seam.
      result.exportedPath = pathNode.repr
    of "sourcegitlinks":
      result.sourceGitlinks.add(parseSourceGitlinks(result.name, stmt))
      var seen: seq[string] = @[]
      for req in result.sourceGitlinks:
        let key = gitlinkPortableCaseKey(req.relativePath)
        if key in seen:
          error("library " & result.name & " sourceGitlinks: '" &
            req.relativePath & "' is declared twice (paths are compared " &
            "case-insensitively, as they collide on macOS and Windows)", stmt)
        seen.add(key)
    of "discard":
      discard
    # Members this parser does not handle but ANOTHER pass does. The library
    # body is walked more than once, so "parseLibrary ignores it" is not the
    # same as "nobody consumes it" — which is precisely why this arm could not
    # simply be turned into an error.
    #
    # The cross-pass inventory for a ``library <name>:`` body:
    #
    #   kind, exportedPath,
    #   sourceGitlinks, discard      → here
    #   build                        → emitM4ArtifactBuildLowering, which
    #                                  re-classifies the body and claims
    #                                  soM4Build (macros_b.nim)
    #   cli                          → emitM6CliLowering, which head-matches
    #                                  ``cli`` on any M3 artifact body,
    #                                  library included
    #
    # Nothing else is claimed by anything.
    of "build", "cli":
      discard
    else:
      # Claimed by nobody, so it does nothing at all. Warn rather than error:
      # this arm is on the path of every library declaration in the tree, and
      # a forward-compatible member may exist that predates this check.
      #
      # The case that motivates saying anything is `when`: a
      # ``when defined(windows): exportedPath: "Library/bin"`` inside a library
      # body compiles cleanly and sets NOTHING, which is the blocker for
      # expressing per-platform library layout (see
      # docs/runtime-library-dependencies.md). `calleeName` returns "" for a
      # `when`, so name it explicitly instead of printing an empty quote.
      case stmt.kind
      of nnkCommentStmt:
        discard
      of nnkDiscardStmt:
        # The `of "discard":` arm above is DEAD CODE and always has been: a
        # bare `discard` parses as nnkDiscardStmt, and `calleeName` returns ""
        # for anything that is not a Call/Command. It has been reaching the
        # catch-all since M12 and being silently ignored — which happened to
        # be the right outcome, so nothing ever surfaced it. Making the
        # catch-all speak is what exposed it: 307 of the 321 library-body
        # statements in the tree are bare `discard`, so this would have
        # warned on almost every library declaration.
        #
        # The arm above is left in place: it costs nothing and correctly
        # handles `discard` written as a call. This is the shape that
        # actually occurs.
        discard
      of nnkWhenStmt:
        warning("a `when` inside a library body is not evaluated — the " &
          "parser walks the statements literally, so neither branch's " &
          "setters are applied and the declaration is silently left at its " &
          "defaults", stmt)
      else:
        let member = calleeName(stmt)
        if member.len > 0:
          warning("unknown library body member '" & member &
            "' — recognised members are kind, exportedPath, " &
            "sourceGitlinks, build, cli and discard; this statement is " &
            "ignored", stmt)
        else:
          warning("this statement in a library body is not a recognised " &
            "member and is ignored; recognised members are kind, " &
            "exportedPath, sourceGitlinks, build, cli and discard", stmt)

proc selectorFromConstraint(value: string): string =
  let parts = value.strip().splitWhitespace()
  if parts.len == 0:
    ""
  else:
    parts[0]

proc packageNameText(name: NimNode): string =
  ## The canonical package name a ``package`` declaration names. It is a
  ## selector string, like a ``uses:`` selector, so besides the identifier
  ## form (``package just:``) it may be written as a string literal
  ## (``package "7zip":``) — the only spelling of a name that is not a Nim
  ## identifier, such as one starting with a digit. A Nim keyword may also
  ## be written backtick-quoted (`` package `nil`: ``). Every Nim identifier
  ## the macro emits is derived from it through ``selectorModuleName``, which
  ## escapes a digit-led or keyword name (``pkg_7zip``, ``pkg_nil``).
  case name.kind
  of nnkStrLit, nnkRStrLit, nnkTripleStrLit:
    if name.strVal.strip().len == 0:
      error("a package name must not be empty", name)
    result = name.strVal
  else:
    result = identText(name)

proc packageMarkerName(packageName: string): string =
  "reprobuildPackageMarker_" & selectorModuleName(packageName)

proc normalizedImportBase(path: string): string =
  result = path.replace('\\', '/').strip()
  while result.endsWith("/") and result.len > 0:
    result.setLen(result.len - 1)

proc compileTimeDefineValue(name: string): bool =
  case name.normalize
  of "linux":
    result = defined(linux)
  of "macosx", "macos", "darwin":
    result = defined(macosx)
  of "windows", "win32":
    result = defined(windows)
  of "posix":
    result = defined(posix)
  else:
    result = false

proc variantSelectorName(expr: NimNode): string =
  ## Spec-Implementation M2d: recognise the ``<variant>.value`` form
  ## used by variant-conditioned ``uses:`` arms. Returns the variant
  ## name (e.g. ``"compiler"`` for ``compiler.value``) or the empty
  ## string when the expression is not a ``.value`` selector. Bare
  ## ``<variant>`` (no trailing ``.value``) is also accepted so
  ## ``if enableTLS: ...`` shorthand works without ``.value``.
  if expr.kind == nnkDotExpr and expr.len == 2 and
      expr[0].kind in {nnkIdent, nnkSym} and
      expr[1].kind in {nnkIdent, nnkSym} and
      identText(expr[1]).normalize == "value":
    return identText(expr[0])
  if expr.kind in {nnkIdent, nnkSym}:
    return identText(expr)
  ""

proc literalCaseLabel(label: NimNode): string =
  ## Lower a ``case`` arm's label literal into the gate value string
  ## the solver expects. ``of "gcc": ...`` yields ``"gcc"``; ``of true:
  ## ...`` yields ``"true"``; integer labels yield their decimal repr.
  ## Returns the empty string when the label is not a literal (or is the
  ## empty string); ``variantCaseGate`` refuses such an arm at compile time
  ## rather than lowering it ungated.
  case label.kind
  of nnkStrLit..nnkTripleStrLit:
    label.strVal
  of nnkIdent, nnkSym:
    case identText(label).normalize
    of "true": "true"
    of "false": "false"
    else: ""
  of nnkIntLit..nnkInt64Lit:
    $label.intVal
  else:
    ""

# ---------------------------------------------------------------------------
# Variant gates in a dependency block: the admissible shapes, and the refusal
# of every other one.
#
# Configurable-System §"`uses:` Resolution Driven by Variants": every arm of a
# variant-conditioned dependency is statically enumerable from the recipe
# source, so one metadata-fetch wave covers all of them (Core-Invariants
# §"Static Metadata Is The Hot Path"), and the solver receives each entry with
# the ONE (variant, value) pair that selects it -- `ConditionalGate` holds
# exactly one. Inside a dependency block a variant may therefore condition
# entries only as
#
#   * `if <boolVariant>.value:` (or `if <boolVariant>:`) with an optional
#     single `else:` -- gated `true` / `false`;
#   * `case <variant>.value:` (or `case <variant>:`) whose `of` arms each
#     carry exactly one literal label, with no `else:` arm;
#
# and never nested inside another variant arm. Every other `if` / `case`
# shape is a compile-time error. The predecessor lowered each of them with the
# OUTER gate -- usually none -- so its entries became unconditional
# dependencies, silently: both arms of `if v.value == "x": a else: b`, a
# `case` `else:` arm, a multi-label `of`, and the inner arms of a nested gate
# all landed on the dependency floor whatever the variant said.
#
# reprobuild-pm issue 2026-11-12-every-arm-is-statically-enumerable-but-the-
# canonical-example-computes-its-uses.md.
# ---------------------------------------------------------------------------

const VariantDependencyForms =
  "every arm of a variant-conditioned dependency must be statically " &
  "enumerable from the recipe source, so that one metadata fetch covers " &
  "all of them and the solver sees each entry under the one variant value " &
  "that selects it. Inside a dependency block a variant may condition " &
  "entries only as `case <variant>.value:` with exactly one literal label " &
  "per `of` arm and no `else:` arm, or as `if <boolVariant>.value:` with " &
  "an optional `else:`; use `when` for a condition on compile-time facts"

proc constructText(node: NimNode): string =
  ## The construct as the author wrote it, on one line, for a diagnostic.
  let text = node.repr.strip()
  let newline = text.find('\n')
  if newline >= 0: text[0 ..< newline].strip() else: text

proc refuseVariantDependencyShape(construct, why: string; node: NimNode) =
  ## Stop the compile at ``node`` with the shared refusal.
  error(construct & " in a dependency block " & why & "; " &
    VariantDependencyForms, node)

proc refuseNestedVariantGate(construct, outerVariant: string;
                             node: NimNode) =
  refuseVariantDependencyShape(construct,
    "is nested inside an arm gated on variant `" & outerVariant &
      "`, and an entry carries at most one variant gate, so the inner " &
      "condition would be lost", node)

proc membershipVariant(cond: NimNode): string =
  ## ``<element> in <variant>.value`` / ``notin``: the multi-valued variant
  ## it tests, or "".
  if cond.kind == nnkInfix and cond.len == 3 and
      cond[0].kind in {nnkIdent, nnkSym} and
      identText(cond[0]).normalize in ["in", "notin"]:
    return variantSelectorName(cond[2])
  ""

proc variantIfGate(node: NimNode; outerVariant: string): string =
  ## The bool variant an ``if`` in a dependency block gates on. Refuses, at
  ## compile time, every ``if`` that is not ``if <v>.value:`` / ``if <v>:``
  ## with an optional single ``else:``, and any ``if`` inside a gated arm.
  let head = "`if " & constructText(node[0][0]) & "`"
  if outerVariant.len > 0:
    refuseNestedVariantGate(head, outerVariant, node)
  for i in 1 ..< node.len:
    if node[i].kind in {nnkElifBranch, nnkElifExpr}:
      refuseVariantDependencyShape(
        "`elif " & constructText(node[i][0]) & "`",
        "turns `" & head[1 .. ^2] & "` into a chain whose arms are " &
          "selected by more than one condition, which no single variant " &
          "value names", node[i])
  let cond = node[0][0]
  let member = membershipVariant(cond)
  if member.len > 0:
    error(head & " in a dependency block is a membership gate on a " &
      "multi-valued variant (`" & member & "`). Gating a dependency on a " &
      "multi-valued variant is not implemented yet: the solver has no " &
      "multi-valued variants, so the gate cannot be lowered, and it is " &
      "refused rather than made unconditional. Until it is implemented, " &
      "declare a bool variant per member and gate on it with " &
      "`if <boolVariant>.value:`", node)
  result = variantSelectorName(cond)
  if result.len == 0:
    refuseVariantDependencyShape(head,
      "is not a variant gate: its condition is not a bare " &
        "`<variant>.value` (or `<variant>`) selector, and the arms of an " &
        "arbitrary condition are not enumerable", node)

proc variantCaseGate(node: NimNode; outerVariant: string): string =
  ## The variant a ``case`` in a dependency block gates on. Refuses, at
  ## compile time, every ``case`` that is not ``case <v>.value:`` /
  ## ``case <v>:`` with one literal label per ``of`` arm and no ``else:``,
  ## and any ``case`` inside a gated arm.
  let head = "`case " & constructText(node[0]) & "`"
  if outerVariant.len > 0:
    refuseNestedVariantGate(head, outerVariant, node)
  result = variantSelectorName(node[0])
  if result.len == 0:
    refuseVariantDependencyShape(head,
      "is not a variant gate: its selector is not a bare " &
        "`<variant>.value` (or `<variant>`) selector, and the arms of an " &
        "arbitrary expression are not enumerable", node)
  for i in 1 ..< node.len:
    let branch = node[i]
    case branch.kind
    of nnkOfBranch:
      let labels = branch.len - 1
      var labelText: seq[string]
      for j in 0 ..< labels:
        labelText.add(constructText(branch[j]))
      let arm = "`of " & labelText.join(", ") & "` in " & head
      if labels != 1:
        refuseVariantDependencyShape(arm,
          "has " & $labels & " labels, and each `of` arm must carry " &
            "exactly one, the variant value that selects it", branch)
      let label = branch[0]
      if literalCaseLabel(label).len == 0:
        let why =
          if label.kind in {nnkStrLit..nnkTripleStrLit}:
            "has an empty label, which names no variant value"
          else:
            "has a label that is not a literal (a string, an integer, " &
              "`true` or `false`), so the source does not say which " &
              "variant value selects it"
        refuseVariantDependencyShape(arm, why, branch)
    of nnkElse:
      refuseVariantDependencyShape("the `else:` arm of " & head,
        "stands for every value no `of` arm names, which the source does " &
          "not enumerate; write one `of` arm per value instead", branch)
    else:
      refuseVariantDependencyShape(
        "`" & constructText(branch) & "` in " & head,
        "is not an `of <literal>:` arm", branch)

const
  DepKindTarget* = "target"
    ## ``uses:`` / ``buildDeps:`` — HOST-platform libraries the produced
    ## binaries link against.
  DepKindNative* = "native"
    ## ``nativeBuildDeps:`` — BUILD-platform tools and code generators.
  DepKindRuntime* = "runtime"
    ## ``runtimeDeps:`` — HOST-platform tools/libraries needed at run time.

proc usesEntryAddStmt(accum: NimNode; constraint: NimNode;
                      policyPath: seq[string];
                      gateVariant, gateValue, depKind: string): NimNode =
  ## One ``<accum>.add(PackageUseDef(...))`` with every field a literal.
  ##
  ## Nothing here needs to run at the author's scope: the constraint is a
  ## string literal, so the selector, the source location and the policy path
  ## are all known while the macro is looking at the node. Baking them means
  ## the lowered expression calls no function at all, which is what keeps it
  ## total -- see the `tryConstExpr` note on `withPlatformVocabulary`, where a
  ## `raise` from a staged expression would be swallowed rather than fail the
  ## compile.
  let loc = lineFile(constraint)
  let selector = selectorFromConstraint(constraint.strVal)
  var policyBracket = newNimNode(nnkBracket)
  for segment in policyPath:
    policyBracket.add(newLit(segment))
  let ctor = nnkObjConstr.newTree(
    bindSym"PackageUseDef",
    nnkExprColonExpr.newTree(ident("rawConstraint"), newLit(constraint.strVal)),
    nnkExprColonExpr.newTree(ident("packageSelector"), newLit(selector)),
    nnkExprColonExpr.newTree(ident("executableName"), newLit(selector)),
    nnkExprColonExpr.newTree(ident("policyPath"),
      newCall(ident("@"), policyBracket)),
    nnkExprColonExpr.newTree(ident("sourceFile"), newLit(loc.file)),
    nnkExprColonExpr.newTree(ident("sourceLine"), newLit(loc.line)),
    nnkExprColonExpr.newTree(ident("gateVariant"), newLit(gateVariant)),
    nnkExprColonExpr.newTree(ident("gateValue"), newLit(gateValue)),
    nnkExprColonExpr.newTree(ident("depKind"), newLit(depKind)))
  newCall(nnkDotExpr.newTree(accum, ident("add")), ctor)

proc lowerUsesBody(node: NimNode; accum: NimNode; policyPath: seq[string];
                   gateVariant, gateValue, depKind: string; outStmts: NimNode)

proc lowerUsesWhen(node: NimNode; accum: NimNode; policyPath: seq[string];
                   gateVariant, gateValue, depKind: string): NimNode =
  ## Rebuild the ``when`` with its CONDITIONS UNTOUCHED and each branch body
  ## replaced by the statements that branch contributes.
  ##
  ## This is the whole point of the lowering. The condition is copied into
  ## generated code and the compiler decides it, so every condition Nim can
  ## evaluate works -- `const` comparisons, `declared()`, a call to a `func`,
  ## anything added to the language later. The macro never asks what the
  ## condition means, which is what it has no business doing.
  result = newNimNode(nnkWhenStmt)
  for branch in node:
    case branch.kind
    of nnkElifBranch, nnkElifExpr:
      if branch.len >= 2:
        let body = newNimNode(nnkStmtList)
        lowerUsesBody(branch[1], accum, policyPath, gateVariant, gateValue,
          depKind, body)
        result.add(nnkElifBranch.newTree(branch[0], body))
    of nnkElse, nnkElseExpr:
      if branch.len >= 1:
        let body = newNimNode(nnkStmtList)
        lowerUsesBody(branch[0], accum, policyPath, gateVariant, gateValue,
          depKind, body)
        result.add(nnkElse.newTree(body))
    else:
      discard

proc lowerUsesBody(node: NimNode; accum: NimNode; policyPath: seq[string];
                   gateVariant, gateValue, depKind: string; outStmts: NimNode) =
  ## Lower a dependency block into statements that append to ``accum``.
  ##
  ## Walks the block with one deliberate asymmetry between the two kinds of
  ## conditional a dependency block can contain:
  ##
  ##   * ``when`` is a COMPILE-TIME question. It is emitted verbatim and the
  ##     compiler answers it.
  ##   * ``if <variant>.value`` / ``case <variant>.value`` are NOT questions
  ##     for the compiler at all. Their arms are recorded as solver gates that
  ##     `finalizeVariants()` resolves later, so both arms contribute entries,
  ##     each tagged with the gate it came from. Emitting these as runtime
  ##     `if`s would ask the wrong evaluator at the wrong time and lose the
  ##     gate.
  ##
  ## Conflating the two is the mistake to avoid here: they look alike in the
  ## source and mean opposite things.
  case node.kind
  of nnkStrLit..nnkTripleStrLit:
    outStmts.add(usesEntryAddStmt(accum, node, policyPath, gateVariant,
      gateValue, depKind))
  of nnkStmtList:
    for child in node:
      lowerUsesBody(child, accum, policyPath, gateVariant, gateValue, depKind,
        outStmts)
  of nnkWhenStmt:
    outStmts.add(lowerUsesWhen(node, accum, policyPath, gateVariant, gateValue,
      depKind))
  of nnkCall, nnkCommand:
    let name = calleeName(node)
    if node.len > 0 and name.len > 0:
      for i in 1 ..< node.len:
        if node[i].kind == nnkStmtList:
          lowerUsesBody(node[i], accum, policyPath & @[name], gateVariant,
            gateValue, depKind, outStmts)
        else:
          lowerUsesBody(node[i], accum, policyPath, gateVariant, gateValue,
            depKind, outStmts)
  of nnkIfStmt, nnkIfExpr:
    # A variant gate, NOT a compile-time branch: both arms contribute, each
    # tagged with the variant value that selects it, and `finalizeVariants()`
    # resolves it from the solver later. Recursion continues through
    # `lowerUsesBody`, so a `when` written inside an arm is still emitted for
    # the compiler rather than handed to an evaluator.
    #
    # Only `if <boolVariant>.value:` with an optional `else:` is a gate.
    # Every other shape is refused by `variantIfGate`: the predecessor lowered
    # it with the outer gate, usually none, which made its entries
    # unconditional dependencies without a word.
    let variant = variantIfGate(node, gateVariant)
    for branch in node:
      case branch.kind
      of nnkElifBranch, nnkElifExpr:
        lowerUsesBody(branch[^1], accum, policyPath, variant, "true",
          depKind, outStmts)
      of nnkElse, nnkElseExpr:
        lowerUsesBody(branch[^1], accum, policyPath, variant, "false",
          depKind, outStmts)
      else:
        discard
  of nnkCaseStmt:
    # ``case <variant>.value: of "gcc": ...`` -- one gate per arm value, on
    # the same reasoning as the `if` form above. `variantCaseGate` refuses
    # every arm the source does not enumerate.
    let variant = variantCaseGate(node, gateVariant)
    for i in 1 ..< node.len:
      let branch = node[i]
      lowerUsesBody(branch[^1], accum, policyPath, variant,
        literalCaseLabel(branch[0]), depKind, outStmts)
  of nnkCommentStmt, nnkDiscardStmt, nnkEmpty:
    discard
  else:
    # An entry the macro cannot read as text: a `const`, or any other
    # expression yielding the constraint. Hand it to `packageUseEntry` and let
    # the compiler produce the string.
    #
    # The predecessor matched string literals only and let everything else
    # fall through a silent `discard`, so a constraint named rather than
    # spelled vanished from the floor exactly the way one behind an
    # unmodelled `when` did. Same defect, second doorway.
    let loc = lineFile(node)
    var policyBracket = newNimNode(nnkBracket)
    for segment in policyPath:
      policyBracket.add(newLit(segment))
    outStmts.add(newCall(nnkDotExpr.newTree(accum, ident("add")),
      newCall(bindSym"packageUseEntry",
        node,
        newCall(ident("@"), policyBracket),
        newLit(loc.file), newLit(loc.line),
        newLit(gateVariant), newLit(gateValue), newLit(depKind))))

proc lowerUsesBlock*(node: NimNode; depKind: string): NimNode =
  ## Lower one dependency block into an expression yielding its entries.
  ##
  ## Shaped as a `block:` so it is an expression stage 1 can hand to the
  ## compiler for a `static seq[PackageUseDef]` parameter, exactly as
  ## `platforms` hands over its constraint list.
  let accum = genSym(nskVar, "reproUses")
  let body = newNimNode(nnkStmtList)
  body.add(nnkVarSection.newTree(nnkIdentDefs.newTree(
    accum,
    nnkBracketExpr.newTree(bindSym"seq", bindSym"PackageUseDef"),
    newCall(ident("@"), newNimNode(nnkBracket)))))
  lowerUsesBody(node, accum, @[], "", "", depKind, body)
  body.add(accum)
  nnkBlockStmt.newTree(newEmptyNode(), body)

proc parseNixPackageProvisioning(node: NimNode): NixPackageProvisioningDef =
  let loc = lineFile(node)
  if calleeName(node).normalize != "nixpackage" or node.len < 2:
    error("provisioning expects nixPackage \"selector\", executablePath = \"bin/name\"",
      node)
  # As in ``parseTarballProvisioning``, the string fields on the macro-time def
  # carry emittable SOURCE; the emitters splice them verbatim.
  #
  # Two fields are deliberately NOT expression-valued, because the macro makes
  # structural decisions from their text and cannot make them from an opaque
  # expression:
  #
  #   * the positional selector — tested for the ``nixpkgs#`` prefix and SLICED
  #     to build the default lock identity;
  #   * ``expressionFile`` — resolved here against the declaring file's
  #     directory, which is knowable only at macro time.
  #
  # Both now say so instead of silently taking the source text. Everything else
  # — including ``nixpkgsRev`` / ``nixpkgsNarHash``, the fields ~227 catalog
  # entries repeat verbatim — accepts an expression, so a shared
  # ``CanonicalNixpkgsRev`` const can be named once and referenced.
  if not node[1].isStrLit:
    error("nixPackage selector must be a string literal: the macro tests it " &
      "for the \"nixpkgs#\" prefix and slices it to derive lockIdentity", node[1])
  let selectorText = node[1].strVal
  result.selector = exprCode(node[1])
  result.packageId = result.selector
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  var
    executablePathNode, expressionFileNode: NimNode = nil
    nixpkgsRefNode, nixpkgsRevNode, nixpkgsNarHashNode: NimNode = nil
    lockIdentityNode: NimNode = nil
  for i in 2 ..< node.len:
    let executablePathValue = namedValue(node[i], "executablePath")
    if not executablePathValue.isNil:
      executablePathNode = executablePathValue
      result.executablePath = exprCode(executablePathValue)
    let expressionFileValue = namedValue(node[i], "expressionFile")
    if not expressionFileValue.isNil:
      expressionFileNode = expressionFileValue
      if not expressionFileValue.isStrLit:
        error("nixPackage expressionFile must be a string literal: it is " &
          "resolved against the declaring file's directory at compile time",
          expressionFileValue)
      result.expressionFile = expressionFileValue.strVal
    let nixpkgsRefValue = namedValue(node[i], "nixpkgsRef")
    if not nixpkgsRefValue.isNil:
      nixpkgsRefNode = nixpkgsRefValue
      result.nixpkgsRef = exprCode(nixpkgsRefValue)
    let nixpkgsRevValue = namedValue(node[i], "nixpkgsRev")
    if not nixpkgsRevValue.isNil:
      nixpkgsRevNode = nixpkgsRevValue
      result.nixpkgsRev = exprCode(nixpkgsRevValue)
    let nixpkgsNarHashValue = namedValue(node[i], "nixpkgsNarHash")
    if not nixpkgsNarHashValue.isNil:
      nixpkgsNarHashNode = nixpkgsNarHashValue
      result.nixpkgsNarHash = exprCode(nixpkgsNarHashValue)
    let packageIdValue = namedValue(node[i], "packageId")
    if not packageIdValue.isNil:
      result.packageId = exprCode(packageIdValue)
    let lockIdentityValue = namedValue(node[i], "lockIdentity")
    if not lockIdentityValue.isNil:
      lockIdentityNode = lockIdentityValue
      result.lockIdentity = exprCode(lockIdentityValue)
    let versionValue = namedValue(node[i], "version")
    if not versionValue.isNil:
      result.version = exprCode(versionValue)
  if selectorText.len == 0:
    error("nixPackage selector must not be empty", node)
  # Presence is a property of the NODE now: an expression-valued nixpkgsRev is
  # present even though nothing here can know what it evaluates to.
  if not nixpkgsRevNode.isNil and nixpkgsRefNode.isNil:
    result.nixpkgsRef = "(\"github:NixOS/nixpkgs/\" & (" & result.nixpkgsRev & "))"
  let hasNixpkgsRef = not nixpkgsRefNode.isNil or not nixpkgsRevNode.isNil
  if hasNixpkgsRef and not selectorText.startsWith("nixpkgs#"):
    error("nixPackage nixpkgsRef/nixpkgsRev metadata applies only to nixpkgs# selectors",
      node)
  if lockIdentityNode.isNil:
    if hasNixpkgsRef:
      # Built as an EMITTED expression so it follows an expression-valued ref
      # or narHash. The selector suffix is a compile-time constant because the
      # selector is required to be a literal above.
      var parts = @[result.nixpkgsRef]
      if not nixpkgsNarHashNode.isNil:
        parts.add("\"?narHash=\"")
        parts.add(result.nixpkgsNarHash)
      parts.add(("#" & selectorText["nixpkgs#".len .. ^1]).escape())
      result.lockIdentity = "(" & parts.join(" & ") & ")"
    else:
      result.lockIdentity = result.selector
  if executablePathNode.isNil:
    error("nixPackage requires executablePath = \"bin/name\"", node)
  let executablePathText = litText(executablePathNode)
  if executablePathText.len > 0 and
      (executablePathText.isAbsolute or executablePathText.startsWith("..")):
    error("nixPackage executablePath must be relative to the realized output",
      node)
  if executablePathNode.isStrLit and executablePathText.len == 0:
    error("nixPackage requires executablePath = \"bin/name\"", node)
  if result.expressionFile.len > 0 and not result.expressionFile.isAbsolute:
    result.expressionFile = loc.file.splitPath.head / result.expressionFile
  # ``expressionFile`` stays a macro-time VALUE (it was just resolved against
  # the source directory), so it is the one field the emitters must still
  # quote. Do it here so every emitter can treat the record uniformly.
  if not expressionFileNode.isNil:
    result.expressionFile = result.expressionFile.escape()

proc unsafeRelativePath(value: string): bool =
  let normalized = value.replace('\\', '/')
  if normalized.len == 0 or normalized.startsWith("/"):
    return true
  for part in normalized.split('/'):
    if part == "..":
      return true

const TarballInstallMethods* = ["extract", "installer-silent",
    "msys2-pacman", "source-bootstrap", "installer-msi",
    "installer-nsis-bundle", "installer-nsis", "installer-inno-setup",
    "app-bundle", "pkg-install"]
  ## GM4b: the closed set a ``tarball installMethod = "..."`` accepts. It is
  ## the token set of ``packages_schema.InstallMethod``, which this module
  ## cannot import (the stdlib depends on the DSL, not the reverse);
  ## ``t_tarball_archive_detail_fields`` asserts the two stay equal.

proc parseTarballArchiveDetail(node: NimNode;
                               detail: var TarballArchiveDetail): bool =
  ## GM4b: one named argument of a ``tarball`` statement that belongs to the
  ## archive-realization detail (``TarballArchiveDetail``). Returns true when
  ## ``node`` was such an argument. Strings are kept as EXPRESSION SOURCE,
  ## like every other tarball field; repeatable arguments (one per value,
  ## like ``mirror`` and ``prune``) append.
  if node.kind != nnkExprEqExpr:
    return false
  let name = identText(node[0]).normalize
  let value = node[1]
  case name
  of "version": detail.version = exprCode(value)
  of "sha512": detail.sha512 = exprCode(value)
  of "sha1": detail.sha1 = exprCode(value)
  of "installmethod":
    let text = litText(value)
    if text.len > 0 and text notin TarballInstallMethods:
      error("tarball installMethod must be one of " &
        TarballInstallMethods.join("|") & "; got '" & text & "'", node)
    detail.installMethod = exprCode(value)
  of "extractpath": detail.extractPath = exprCode(value)
  of "extraexecutable":
    let text = litText(value)
    if text.len > 0 and text.unsafeRelativePath:
      error("tarball extraExecutable must be relative to the realized " &
        "prefix", node)
    detail.extraExecutables.add(exprCode(value))
  of "installerarg": detail.installerArgs.add(exprCode(value))
  of "pacmanpackage": detail.pacmanPackages.add(exprCode(value))
  of "bootstraparg": detail.bootstrapArgv.add(exprCode(value))
  of "env":
    let text = litText(value)
    if text.len > 0 and (text.find('=') <= 0):
      error("tarball env must be \"NAME=value\"; got '" & text & "'", node)
    detail.env.add(exprCode(value))
  of "nested7z": detail.nested7z = boolLiteral(value, false)
  of "msiadmininstall": detail.msiAdminInstall = boolLiteral(value, false)
  of "preinstall": detail.preInstall.add(exprCode(value))
  of "preinstallunrecognized":
    detail.preInstallUnrecognized.add(exprCode(value))
  of "launcheremit": detail.launcherEmit.add(exprCode(value))
  of "cpulevel": detail.cpuLevel = exprCode(value)
  of "cpufeatures": detail.cpuFeatures = exprCode(value)
  of "appbundle": detail.appBundle = exprCode(value)
  of "bundleid": detail.bundleId = exprCode(value)
  of "teamid": detail.teamId = exprCode(value)
  of "installerapp": detail.installerApp = exprCode(value)
  of "elfinterpreter", "elfrunpath", "elfpatchdir", "gcclinkspecs":
    # Prefix-relative paths, like ``extraExecutable``: realization resolves
    # each inside the realized prefix and must not be pointed outside it.
    let text = litText(value)
    if text.len > 0 and text.unsafeRelativePath:
      error("tarball " & identText(node[0]) & " must be relative to the " &
        "realized prefix", node)
    case name
    of "elfinterpreter": detail.elfInterpreter = exprCode(value)
    of "elfrunpath": detail.elfRunpath.add(exprCode(value))
    of "elfpatchdir": detail.elfPatchDirs.add(exprCode(value))
    else: detail.gccLinkSpecs = exprCode(value)
  of "gccspecdefault":
    # ``<spec>:<text>``, not a path: GCC spec text appended to one spec of
    # the written specs file. A literal must name its spec.
    let text = litText(value)
    if text.len > 0 and (':' notin text or text.split(':', 1)[0].strip().len == 0):
      error("tarball gccSpecDefault must be `<spec>:<text>`", node)
    detail.gccSpecDefaults.add(exprCode(value))
  of "elfruntimepackage":
    # A package selector, not a path: the package whose realized prefix the
    # relocation paths are resolved in.
    let text = litText(value)
    if text.len > 0 and (text.contains('/') or text.contains('\\') or
        text.strip() != text):
      error("tarball elfRuntimePackage must name a package", node)
    detail.elfRuntimePackage = exprCode(value)
  of "executableextraalias":
    # A file name beside the executable, like ``executableAlias``.
    let text = litText(value)
    if text.len > 0 and (text.contains('/') or text.contains('\\') or
        text == "." or text == ".."):
      error("tarball executableExtraAlias must be a file name", node)
    detail.executableExtraAliases.add(exprCode(value))
  else:
    return false
  true

const
  MacosAppInstallMethods = ["app-bundle", "pkg-install", "installer-silent"]
    ## GM4c: the install methods a record that names an ``appBundle`` may
    ## declare. ``app-bundle`` and ``installer-silent`` (an installer
    ## application, with ``installerApp``) are realized by the home archive
    ## realizer; ``pkg-install`` is a vendor shape declared for completeness
    ## and refused at realization (Store-And-Installation-Layout.md § macOS
    ## Application Bundles, "Installer applications" and "Shapes this does
    ## not cover").
  AppBundleArchiveTypes = ["dmg", "pkg", "zip", "tar.gz", "tar.xz",
    "tar.bz2"]
    ## GM4c: the archive types an ``app-bundle`` realization unpacks.
  InstallerAppArchiveTypes = ["dmg", "zip", "tar.gz", "tar.xz", "tar.bz2"]
    ## The archive types an installer application is copied out of. Not
    ## ``pkg``: a flat installer package that must run is ``pkg-install``.

proc validMacosTeamId(text: string): bool =
  ## Apple team identifiers are ten upper-case letters and digits.
  if text.len != 10:
    return false
  for ch in text:
    if ch notin {'A'..'Z', '0'..'9'}:
      return false
  true

proc validateMacosAppRecord(node: NimNode) =
  ## GM4c: authoring-time rules for the macOS application fields. A record
  ## that names an ``appBundle`` must say which bundle it delivers and who
  ## signs it, because realization refuses anything it cannot verify against
  ## those declarations. Only LITERAL values are inspected; an expression is
  ## validated where it is evaluated (the realizer re-checks every rule).
  ##
  ## A macOS ``installer-silent`` record (an installer application,
  ## Store-And-Installation-Layout.md § Installer applications) also names
  ## the installer (``installerApp``) and its unattended arguments, and its
  ## ``appBundle`` / ``executablePath`` are paths in the INSTALLED prefix.
  var methodNode, appBundleNode, bundleIdNode, teamIdNode, versionNode,
    archiveNode, exeNode, sha256Node, installerAppNode: NimNode = nil
  var installerArgCount = 0
  var extraExecutableNodes: seq[NimNode] = @[]
  for i in 1 ..< node.len:
    let arg = node[i]
    if arg.kind != nnkExprEqExpr:
      continue
    case identText(arg[0]).normalize
    of "extraexecutable": extraExecutableNodes.add arg[1]
    of "installmethod": methodNode = arg[1]
    of "appbundle": appBundleNode = arg[1]
    of "bundleid": bundleIdNode = arg[1]
    of "teamid": teamIdNode = arg[1]
    of "version": versionNode = arg[1]
    of "archivetype": archiveNode = arg[1]
    of "executablepath": exeNode = arg[1]
    of "sha256": sha256Node = arg[1]
    of "installerapp": installerAppNode = arg[1]
    of "installerarg": inc installerArgCount
    else: discard
  let methodText = litText(methodNode)
  let anyAppField = not appBundleNode.isNil or not bundleIdNode.isNil or
    not teamIdNode.isNil
  # An installer-silent record is an installer APPLICATION when it names one
  # or any application field; one without either is a Windows installer.
  let installerApp = methodText == "installer-silent" and
    (not installerAppNode.isNil or anyAppField)
  let wantsApp = methodText == "app-bundle" or
    methodText == "pkg-install" or installerApp
  if not installerAppNode.isNil and methodText != "installer-silent":
    error("tarball installerApp names the installer application of a " &
      "macOS installer-silent record; declare installMethod = " &
      "\"installer-silent\"" &
      (if methodText.len > 0: ", not '" & methodText & "'" else: ""), node)
  if not wantsApp and not anyAppField:
    return
  if anyAppField and methodNode.isNil:
    error("tarball appBundle / bundleId / teamId describe a macOS " &
      "application; declare installMethod = \"app-bundle\" (or the " &
      "vendor shape it has)", node)
  if anyAppField and methodText.len > 0 and
      methodText notin MacosAppInstallMethods:
    error("tarball appBundle / bundleId / teamId describe a macOS " &
      "application; installMethod must be one of " &
      MacosAppInstallMethods.join("|") & ", got '" & methodText & "'", node)
  if installerApp and installerAppNode.isNil:
    error("a macOS installer-silent tarball is an installer application: " &
      "it needs installerApp = \"<Installer>.app\", the installer's path " &
      "inside the archive", node)
  if appBundleNode.isNil or bundleIdNode.isNil or teamIdNode.isNil:
    error("a macOS application tarball needs appBundle = \"<Name>.app\", " &
      "bundleId = \"<CFBundleIdentifier>\" and teamId = \"<signing team>\"; " &
      "realization verifies the bundle against all three", node)
  if wantsApp and versionNode.isNil:
    error("a macOS application tarball needs version = \"<" &
      "CFBundleShortVersionString>\"", node)
  if wantsApp and sha256Node.isNil:
    # The archive is attached or expanded before any signature is checked,
    # so its bytes must be pinned by a strong digest first.
    error("a macOS application tarball needs sha256 = \"<digest>\"; " &
      "sha512 / sha1 alone are not accepted for an application archive",
      node)
  if installerApp and installerArgCount == 0:
    # Nothing is appended to the declared arguments, so an installer run
    # without any would install interactively, or to its default location.
    error("a macOS installer application tarball needs its unattended " &
      "arguments as installerArg = \"...\" (install4j: \"-q\", \"-dir\", " &
      "\"${install_dir}/<Product>\")", node)
  let teamText = litText(teamIdNode)
  if teamIdNode.isStrLit and not validMacosTeamId(teamText):
    error("tarball teamId must be a 10-character Apple team identifier " &
      "(upper-case letters and digits); got '" & teamText & "'", node)
  let bundleText = litText(appBundleNode)
  if appBundleNode.isStrLit:
    if bundleText.unsafeRelativePath or not bundleText.endsWith(".app"):
      error("tarball appBundle must be a relative path inside the archive " &
        "that names a .app bundle; got '" & bundleText & "'", node)
  if methodText == "app-bundle":
    let archiveText = litText(archiveNode)
    if archiveNode.isNil or (archiveNode.isStrLit and
        archiveText.toLowerAscii() notin AppBundleArchiveTypes):
      error("an app-bundle tarball's archiveType must be one of " &
        AppBundleArchiveTypes.join("|") & "; got '" & archiveText & "'",
        node)
    let exeText = litText(exeNode)
    if appBundleNode.isStrLit and exeNode.isStrLit:
      let leaf = bundleText.replace('\\', '/').split('/')[^1]
      if not exeText.startsWith(leaf & "/"):
        error("an app-bundle tarball's executablePath is relative to the " &
          "realized prefix, which holds the bundle at its root: it must " &
          "start with '" & leaf & "/'; got '" & exeText & "'", node)
    if appBundleNode.isStrLit:
      # The commands an application exports (Store-And-Installation-
      # Layout.md § macOS Application Bundles, "Command line") are paths
      # inside its bundle, relative to the prefix like executablePath.
      let leaf = bundleText.replace('\\', '/').split('/')[^1]
      for extraNode in extraExecutableNodes:
        if not extraNode.isStrLit:
          continue
        let extraText = litText(extraNode)
        var inside = extraText.startsWith(leaf & "/")
        for part in extraText.replace('\\', '/').split('/'):
          if part.len == 0 or part == "." or part == "..":
            inside = false
        if not inside:
          error("an app-bundle tarball's extraExecutable names a command " &
            "inside the bundle, relative to the realized prefix: it must " &
            "start with '" & leaf & "/' and contain no '.' or '..' " &
            "component; got '" & extraText & "'", node)
  if installerApp:
    let archiveText = litText(archiveNode)
    if archiveNode.isNil or (archiveNode.isStrLit and
        archiveText.toLowerAscii() notin InstallerAppArchiveTypes):
      error("an installer application tarball's archiveType must be one " &
        "of " & InstallerAppArchiveTypes.join("|") & " (a flat installer " &
        "package that must run is installMethod pkg-install); got '" &
        archiveText & "'", node)
    let installerText = litText(installerAppNode)
    if installerAppNode.isStrLit and (installerText.unsafeRelativePath or
        not installerText.endsWith(".app")):
      error("tarball installerApp must be a relative path inside the " &
        "archive that names a .app bundle; got '" & installerText & "'",
        node)
    if appBundleNode.isStrLit:
      # The first component is the placed item: the bundle itself, or the
      # folder holding it -- never a bundle with another bundle inside. One
      # or two components: the folder identity pins only the bundles
      # directly in the placed folder, so the product must be one of them.
      let parts = bundleText.replace('\\', '/').split('/')
      if parts.len > 2:
        error("an installer application's appBundle is the product bundle " &
          "in the installed prefix, as '<Name>.app' or '<Folder>/<Name>.app' " &
          "(one or two components); got '" & bundleText & "'", node)
      for part in parts:
        if part.len == 0 or part == "." or part.startsWith("."):
          error("an installer application's appBundle has an empty, '.' or " &
            "hidden component; got '" & bundleText & "'", node)
      if parts.len > 1 and parts[0].endsWith(".app"):
        error("an installer application's appBundle is the product bundle " &
          "in the installed prefix; its first component is the placed item " &
          "(the bundle, or the folder holding it), which must not itself " &
          "be a .app bundle; got '" & bundleText & "'", node)
    let exeText = litText(exeNode)
    if appBundleNode.isStrLit and exeNode.isStrLit and
        not exeText.startsWith(bundleText & "/"):
      error("an installer application's executablePath is relative to the " &
        "installed prefix and lies inside the product bundle: it must " &
        "start with '" & bundleText & "/'; got '" & exeText & "'", node)

proc listLiteralCodes(node: NimNode; field: string): seq[string] =
  ## The element expressions of a ``@[...]`` (or ``[...]``) literal, each as
  ## splice-ready source. A list-valued tarball field is written as a list
  ## literal so the recipe reads as the declaration it is; any other
  ## expression is refused rather than guessed at.
  var bracket = node
  if node.kind == nnkPrefix and node.len == 2 and node[0].eqIdent("@"):
    bracket = node[1]
  if bracket.kind != nnkBracket:
    error("tarball " & field & " must be a list literal, @[...]", node)
  for element in bracket:
    result.add(exprCode(element))

proc parseGemBuildArgs(node: NimNode): seq[(string, seq[string])] =
  ## ``gemBuildArgs = @[("nokogiri", @["--use-system-libraries", ...]), ...]``:
  ## one ``(gem, @[args])`` pair per gem.
  var bracket = node
  if node.kind == nnkPrefix and node.len == 2 and node[0].eqIdent("@"):
    bracket = node[1]
  if bracket.kind != nnkBracket:
    error("tarball gemBuildArgs must be a list literal of (gem, @[args]) " &
      "pairs", node)
  for element in bracket:
    if element.kind notin {nnkPar, nnkTupleConstr} or element.len != 2:
      error("tarball gemBuildArgs entries are (gem, @[args]) pairs", element)
    result.add((exprCode(element[0]),
      listLiteralCodes(element[1], "gemBuildArgs argument list")))

proc parseTarballProvisioning(node: NimNode): TarballProvisioningDef =
  let loc = lineFile(node)
  if calleeName(node).normalize != "tarball":
    error("provisioning expects tarball url = \"...\", sha256 = \"...\", executablePath = \"bin/name\"",
      node)
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  # NOTE the two lifetimes of these fields. On the macro-time
  # ``TarballProvisioningDef`` built here every string field carries the
  # EXPRESSION SOURCE (already quoted when it came from a literal); on the
  # runtime instance produced by the emitted literal it carries the evaluated
  # VALUE. The emitters in ``packageLiteral`` / ``contributionLiteral`` are the
  # seam, and they splice these verbatim — no ``escForCode``.
  result.archiveType = "\"tar.gz\""
  result.stripComponents = 0
  # Keep the argument nodes so presence, literalness and value stay separable.
  # ``.len == 0`` can no longer stand in for "absent": an absent field and one
  # set to an expression are different states, and only the first is an error.
  var
    urlNode, sha256Node, executablePathNode: NimNode = nil
    cpuNode, osNode: NimNode = nil
    packageIdNode, lockIdentityNode: NimNode = nil
    stripComponentsNode: NimNode = nil
  for i in 1 ..< node.len:
    if parseTarballArchiveDetail(node[i], result.detail):
      continue
    let urlValue = namedValue(node[i], "url")
    if not urlValue.isNil:
      urlNode = urlValue
      result.url = exprCode(urlValue)
    let mirrorValue = namedValue(node[i], "mirror")
    if not mirrorValue.isNil:
      result.mirrors.add(exprCode(mirrorValue))
    # Repeatable, like ``mirror``: one ``prune = "<path>"`` per path dropped
    # from the extracted prefix. Repetition rather than a list literal keeps
    # the grammar uniform with every other named argument here, and keeps
    # each dropped path on its own line where a comment can justify it.
    let pruneValue = namedValue(node[i], "prune")
    if not pruneValue.isNil:
      result.prunePaths.add(exprCode(pruneValue))
    # ``nonRedistributable = true`` keeps a realized prefix out of the
    # SHARED cache. Only the literal matters, which is why it goes through
    # ``boolLiteral`` rather than ``exprCode``: a policy this one is not
    # something a recipe should be able to compute, because the answer has
    # to be readable in the recipe by whoever reviews the licence.
    let nonRedistributableValue = namedValue(node[i], "nonRedistributable")
    if not nonRedistributableValue.isNil:
      result.nonRedistributable = boolLiteral(nonRedistributableValue, false)
    # ``launcher = "node"`` says the declared payload is a SCRIPT and names
    # the interpreter that runs it. Paired with ``executableAlias``, which
    # supplies the name the generated launcher takes.
    let launcherValue = namedValue(node[i], "launcher")
    if not launcherValue.isNil:
      result.launcher = exprCode(launcherValue)
    # ``closureManifest = "closures/<name>.manifest"`` names a committed
    # list of additional archives to unpack into the prefix, for a package
    # whose entry point does not run without its dependencies.
    let closureManifestValue = namedValue(node[i], "closureManifest")
    if not closureManifestValue.isNil:
      result.closureManifest = exprCode(closureManifestValue)
    # The gem-closure step: a committed manifest of pinned gems installed
    # offline into the realized Ruby prefix, the provisioned packages their
    # native extensions are built with, per-gem build arguments, and the
    # reviewed list of gems admitted as prebuilt platform gems.
    let gemClosureValue = namedValue(node[i], "gemClosure")
    if not gemClosureValue.isNil:
      result.gemClosure = exprCode(gemClosureValue)
    let gemBuildUsesValue = namedValue(node[i], "gemBuildUses")
    if not gemBuildUsesValue.isNil:
      result.gemBuildUses = listLiteralCodes(gemBuildUsesValue,
        "gemBuildUses")
    let gemBuildArgsValue = namedValue(node[i], "gemBuildArgs")
    if not gemBuildArgsValue.isNil:
      result.gemBuildArgs = parseGemBuildArgs(gemBuildArgsValue)
    let gemSubstitutionsValue = namedValue(node[i], "gemSubstitutions")
    if not gemSubstitutionsValue.isNil:
      result.gemSubstitutions = listLiteralCodes(gemSubstitutionsValue,
        "gemSubstitutions")
    let sha256Value = namedValue(node[i], "sha256")
    if not sha256Value.isNil:
      sha256Node = sha256Value
      result.sha256 = exprCode(sha256Value)
    let archiveTypeValue = namedValue(node[i], "archiveType")
    if not archiveTypeValue.isNil:
      result.archiveType = exprCode(archiveTypeValue)
    # Optional second name for the realized executable. When present the
    # realize step places a copy beside the declared one under this name,
    # which is how an upstream that ships a triple-suffixed binary gets
    # invoked by the plain name its consumers use.
    let executableAliasValue = namedValue(node[i], "executableAlias")
    if not executableAliasValue.isNil:
      result.executableAlias = exprCode(executableAliasValue)
    let executablePathValue = namedValue(node[i], "executablePath")
    if not executablePathValue.isNil:
      executablePathNode = executablePathValue
      result.executablePath = exprCode(executablePathValue)
    let stripComponentsValue = namedValue(node[i], "stripComponents")
    if not stripComponentsValue.isNil:
      stripComponentsNode = stripComponentsValue
      result.stripComponents = intLiteral(stripComponentsValue, 0)
    let packageIdValue = namedValue(node[i], "packageId")
    if not packageIdValue.isNil:
      packageIdNode = packageIdValue
      result.packageId = exprCode(packageIdValue)
    let lockIdentityValue = namedValue(node[i], "lockIdentity")
    if not lockIdentityValue.isNil:
      lockIdentityNode = lockIdentityValue
      result.lockIdentity = exprCode(lockIdentityValue)
    let cpuValue = namedValue(node[i], "cpu")
    if not cpuValue.isNil:
      cpuNode = cpuValue
      result.cpu = exprCode(cpuValue)
    let osValue = namedValue(node[i], "os")
    if not osValue.isNil:
      osNode = osValue
      result.os = exprCode(osValue)
  # Presence is checked on the NODE; emptiness of the emitted code would also
  # be true for `url = ""`, which is a different mistake and keeps its own
  # diagnostic below.
  if urlNode.isNil:
    error("tarball requires url = \"...\"", node)
  if result.gemClosure.len == 0 and (result.gemBuildUses.len > 0 or
      result.gemBuildArgs.len > 0 or result.gemSubstitutions.len > 0):
    error("tarball gemBuildUses, gemBuildArgs and gemSubstitutions " &
      "describe a gemClosure step; declare gemClosure = \"<manifest>\"",
      node)
  # GM4b: an upstream that publishes no SHA-256 (Maven and the .NET SDK
  # publish SHA-512, Free Pascal only SHA-1) is pinned by the digest it does
  # publish. One of the three is still required.
  let hasAlternativeDigest =
    result.detail.sha512.len > 0 or result.detail.sha1.len > 0
  if sha256Node.isNil and not hasAlternativeDigest:
    error("tarball requires sha256 = \"...\" (or sha512 / sha1 when " &
      "upstream publishes no SHA-256)", node)
  if executablePathNode.isNil:
    error("tarball requires executablePath = \"bin/name\"", node)
  validateMacosAppRecord(node)
  if urlNode.isStrLit and urlNode.strVal.len == 0:
    error("tarball requires url = \"...\"", node)
  if not sha256Node.isNil and sha256Node.isStrLit and
      sha256Node.strVal.len == 0:
    error("tarball requires sha256 = \"...\"", node)
  if executablePathNode.isStrLit and executablePathNode.strVal.len == 0:
    error("tarball requires executablePath = \"bin/name\"", node)
  # Text-inspecting checks run only where there is text to inspect. An
  # expression is validated at its own call site by the type system, and by
  # the runtime consumers of the realized prefix.
  let executablePathText = litText(executablePathNode)
  if executablePathText.len > 0 and executablePathText.unsafeRelativePath:
    error("tarball executablePath must be relative to the realized prefix", node)
  if not stripComponentsNode.isNil and
      stripComponentsNode.kind notin {nnkIntLit..nnkUInt64Lit}:
    # `intLiteral` silently substitutes its fallback, so a non-literal here
    # would quietly mean 0. Say so instead.
    error("tarball stripComponents must be an integer literal", node)
  if result.stripComponents < 0:
    error("tarball stripComponents must not be negative", node)
  let cpuText = litText(cpuNode)
  # `armv7` is the cache's family for every supported 32-bit ARM target
  # (`packages_schema.parsePlatformCpuToken`); a `tarball` arm keyed by it is
  # how a TARGET-platform component (`packages/rust_std.nim`) is catalogued
  # for the Add-On Mode appliances (ReproOS-Add-On-Mode A15).
  if cpuText.len > 0 and
      cpuText.toLowerAscii() notin ["any", "x86_64", "aarch64", "armv7"]:
    error("tarball cpu must be one of any|x86_64|aarch64|armv7; got '" &
      cpuText & "'", node)
  let osText = litText(osNode)
  if osText.len > 0 and
      osText.toLowerAscii() notin ["any", "windows", "linux", "macos", "darwin"]:
    error("tarball os must be one of any|windows|linux|macos|darwin; got '" &
      osText & "'", node)
  # The derived defaults are now derived in the EMITTED code, so they follow
  # an expression-valued url/sha256 instead of capturing its source text.
  if packageIdNode.isNil:
    result.packageId = result.url
  if lockIdentityNode.isNil:
    # The derived identity names the digest that pins the archive, in the
    # precedence realization verifies it (sha256, then sha512, then sha1).
    result.lockIdentity =
      if not sha256Node.isNil:
        "(\"sha256:\" & (" & result.sha256 & "))"
      elif result.detail.sha512.len > 0:
        "(\"sha512:\" & (" & result.detail.sha512 & "))"
      else:
        "(\"sha1:\" & (" & result.detail.sha1 & "))"

proc parseScoopProvisioning(node: NimNode): ScoopProvisioningDef =
  let loc = lineFile(node)
  if calleeName(node).normalize != "scoopapp":
    error("provisioning expects scoopApp bucket = \"main\", app = \"ripgrep\", " &
      "version = \"14.1.0\", executablePath = \"<exe>\"", node)
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  result.requiresExecutionProfileChecksum = true
  # String fields carry emittable SOURCE; see ``parseTarballProvisioning``.
  # Nothing here decides anything structural from the text, so every string
  # field accepts an expression — the presence and mutual-exclusion rules are
  # properties of which arguments were WRITTEN, which the nodes still answer.
  var
    bucketNode, appNode, versionNode, preferredVersionNode: NimNode = nil
    manifestChecksumNode, executablePathNode: NimNode = nil
    packageIdNode, lockIdentityNode: NimNode = nil
    requiresExecProfileNode: NimNode = nil
  for i in 1 ..< node.len:
    let bucketValue = namedValue(node[i], "bucket")
    if not bucketValue.isNil:
      bucketNode = bucketValue
      result.bucket = exprCode(bucketValue)
    let appValue = namedValue(node[i], "app")
    if not appValue.isNil:
      appNode = appValue
      result.app = exprCode(appValue)
    let versionValue = namedValue(node[i], "version")
    if not versionValue.isNil:
      versionNode = versionValue
      result.version = exprCode(versionValue)
    let preferredVersionValue = namedValue(node[i], "preferredVersion")
    if not preferredVersionValue.isNil:
      preferredVersionNode = preferredVersionValue
      result.preferredVersion = exprCode(preferredVersionValue)
    let manifestChecksumValue = namedValue(node[i], "manifestChecksum")
    if not manifestChecksumValue.isNil:
      manifestChecksumNode = manifestChecksumValue
      result.manifestChecksum = exprCode(manifestChecksumValue)
    let manifestUrlValue = namedValue(node[i], "manifestUrl")
    if not manifestUrlValue.isNil:
      result.manifestUrl = exprCode(manifestUrlValue)
    let executablePathValue = namedValue(node[i], "executablePath")
    if not executablePathValue.isNil:
      executablePathNode = executablePathValue
      result.executablePath = exprCode(executablePathValue)
    let requiresExecProfileValue = namedValue(node[i],
      "requiresExecutionProfileChecksum")
    if not requiresExecProfileValue.isNil:
      requiresExecProfileNode = requiresExecProfileValue
      result.requiresExecutionProfileChecksum = boolLiteral(
        requiresExecProfileValue, true)
    let packageIdValue = namedValue(node[i], "packageId")
    if not packageIdValue.isNil:
      packageIdNode = packageIdValue
      result.packageId = exprCode(packageIdValue)
    let lockIdentityValue = namedValue(node[i], "lockIdentity")
    if not lockIdentityValue.isNil:
      lockIdentityNode = lockIdentityValue
      result.lockIdentity = exprCode(lockIdentityValue)
  if bucketNode.isNil or (bucketNode.isStrLit and bucketNode.strVal.len == 0):
    error("scoopApp requires bucket = \"<name>\"", node)
  if appNode.isNil or (appNode.isStrLit and appNode.strVal.len == 0):
    error("scoopApp requires app = \"<name>\"", node)
  if not versionNode.isNil and not preferredVersionNode.isNil:
    error("scoopApp accepts version OR preferredVersion, not both", node)
  if versionNode.isNil and preferredVersionNode.isNil:
    error("scoopApp requires version = \"<exact>\" or preferredVersion = " &
      "\"<range>\"", node)
  if executablePathNode.isNil:
    error("scoopApp requires executablePath = \"<relative-path>\"", node)
  let executablePathText = litText(executablePathNode)
  if executablePathNode.isStrLit and
      (executablePathText.len == 0 or executablePathText.unsafeRelativePath):
    error("scoopApp executablePath must be a relative path inside the " &
      "Scoop app prefix", node)
  # ``boolLiteral`` shares the silent-fallback shape of ``intLiteral``: a
  # non-literal quietly meant `true`, which is the SAFE default here but still
  # not what was written. Reject rather than reinterpret.
  if not requiresExecProfileNode.isNil and
      requiresExecProfileNode.kind notin {nnkIdent, nnkSym} and
      requiresExecProfileNode.kind notin {nnkNilLit}:
    error("scoopApp requiresExecutionProfileChecksum must be true or false",
      node)
  # Derived identities become emitted expressions over whatever the fields
  # hold, instead of macro-time concatenation of the macro's view of them.
  let versionCode =
    if versionNode.isNil: result.preferredVersion else: result.version
  if packageIdNode.isNil:
    result.packageId = "(" & result.bucket & " & \"/\" & " & result.app &
      " & \"@\" & " & versionCode & ")"
  if lockIdentityNode.isNil:
    result.lockIdentity =
      if not manifestChecksumNode.isNil:
        "(\"scoop:\" & " & result.bucket & " & \"/\" & " & result.app &
          " & \":\" & " & result.manifestChecksum & ")"
      else:
        "(\"scoop:\" & " & result.bucket & " & \"/\" & " & result.app &
          " & \"@\" & " & versionCode & ")"

proc parseEnvironmentPrefixProvisioning(node: NimNode):
    EnvironmentPrefixProvisioningDef =
  ## ``environmentPrefix "SQLITE_PREFIX", libraries = @["libsqlite3"],
  ## headers = @["sqlite3.h"]`` (Package-Model.md §"Environment-provided
  ## library prefixes"). Literals only: the arm is data the engine checks
  ## against the prefix, so a value computed in the recipe has no place in it.
  let loc = lineFile(node)
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  proc strSeq(value: NimNode; what: string): seq[string] =
    var lit = value
    if lit.kind == nnkPrefix and lit.len == 2 and lit[0].eqIdent("@"):
      lit = lit[1]
    if lit.kind != nnkBracket:
      error("environmentPrefix " & what & " expects @[\"...\"] of string " &
        "literals", value)
    for item in lit:
      result.add(requireStrLit(item, "environmentPrefix " & what))
  for i in 1 ..< node.len:
    let arg = node[i]
    if arg.kind in {nnkStrLit, nnkRStrLit, nnkTripleStrLit}:
      if result.variable.len > 0:
        error("environmentPrefix names one variable", arg)
      result.variable = arg.strVal
      continue
    let libs = namedValue(arg, "libraries")
    if not libs.isNil:
      result.libraries = strSeq(libs, "libraries")
      continue
    let headers = namedValue(arg, "headers")
    if not headers.isNil:
      result.headers = strSeq(headers, "headers")
      continue
    error("environmentPrefix accepts \"<VARIABLE>\", libraries = @[...], " &
      "headers = @[...]; got " & arg.repr, arg)
  if result.variable.len == 0:
    error("environmentPrefix needs the name of the variable holding the " &
      "prefix, e.g. environmentPrefix \"SQLITE_PREFIX\"", node)
  if result.libraries.len == 0:
    error("environmentPrefix needs libraries = @[...]: the files that make " &
      "the prefix the library, which the engine checks and hashes", node)

proc collectProvisioning(node: NimNode;
                         nixOutput: var seq[NixPackageProvisioningDef];
                         tarballOutput: var seq[TarballProvisioningDef];
                         scoopOutput: var seq[ScoopProvisioningDef];
                         envOutput: var seq[EnvironmentPrefixProvisioningDef]) =
  case node.kind
  of nnkStmtList:
    for child in node:
      collectProvisioning(child, nixOutput, tarballOutput, scoopOutput,
        envOutput)
  of nnkCall, nnkCommand:
    if calleeName(node).normalize == "environmentprefix":
      envOutput.add(parseEnvironmentPrefixProvisioning(node))
    elif calleeName(node).normalize == "nixpackage":
      nixOutput.add(parseNixPackageProvisioning(node))
    elif calleeName(node).normalize == "tarball":
      tarballOutput.add(parseTarballProvisioning(node))
    elif calleeName(node).normalize == "scoopapp":
      scoopOutput.add(parseScoopProvisioning(node))
    elif calleeName(node).normalize in ["brewcask", "brewformula"]:
      # Homebrew records are bridge records for consumers that still install
      # through Homebrew; Reprobuild never realizes them, so a package's own
      # realizations cannot include one (Provisioning-Contributions.md
      # §"Homebrew bridge records").
      error(calleeName(node) & " is a contribution-only Homebrew bridge " &
        "record: declare it in a provisioningFor block of a Homebrew " &
        "contribution catalog, not in a package's provisioning:", node)
    else:
      error("unsupported provisioning form: " & node.repr, node)
  else:
    discard

proc parseVariantDeclaration(stmt: NimNode; pendingDoc: string;
                             output: var seq[VariantDecl]) =
  ## Spec-Implementation M1: recognise the two ``variant`` spellings
  ## inside a ``config:`` block and append a ``VariantDecl`` to
  ## ``output``. Other declaration shapes are silently skipped — the
  ## ``config:`` block accepts non-variant scalar metadata
  ## (``sourceRepository = "..."``) that the M1 surface treats as
  ## informational.
  ##
  ## Supported AST shapes:
  ##
  ##   * ``name: variant T = default`` →
  ##     ``Call(Ident name, StmtList(Command(Ident variant,
  ##       ExprEqExpr(typeExpr, defaultExpr))))``
  ##
  ##   * ``name: T = default`` paired with a leading ``## @variant``
  ##     doc directive →
  ##     ``Call(Ident name, StmtList(Asgn(typeExpr, defaultExpr)))``
  ##     plus a previous ``nnkCommentStmt`` whose content contains
  ##     ``@variant`` on its own line.
  let loc = lineFile(stmt)
  proc tagFromDocDirective(): bool =
    for line in pendingDoc.splitLines():
      var trimmed = line.strip()
      while trimmed.len > 0 and trimmed[0] == '#':
        trimmed = trimmed[1 .. ^1]
      trimmed = trimmed.strip()
      if trimmed == "@variant":
        return true
    false
  proc cleanDescription(): string =
    var lines: seq[string] = @[]
    for line in pendingDoc.splitLines():
      var trimmed = line.strip()
      while trimmed.len > 0 and trimmed[0] == '#':
        trimmed = trimmed[1 .. ^1]
      let stripped = trimmed.strip()
      if stripped == "@variant": continue
      if stripped.startsWith("@id "):
        continue
      lines.add(stripped)
    result = lines.join("\n").strip()
  proc explicitIdFromDocDirective(): string =
    for line in pendingDoc.splitLines():
      var trimmed = line.strip()
      while trimmed.len > 0 and trimmed[0] == '#':
        trimmed = trimmed[1 .. ^1]
      let stripped = trimmed.strip()
      if stripped.startsWith("@id "):
        return stripped[4 .. ^1].strip()
    ""

  if stmt.kind == nnkCall and stmt.len == 2 and
      stmt[0].kind in {nnkIdent, nnkSym} and
      stmt[1].kind == nnkStmtList and stmt[1].len == 1:
    let nameStr = identText(stmt[0])
    let inner = stmt[1][0]
    # Shape 1: ``name: variant T = default``
    if inner.kind == nnkCommand and inner.len == 2 and
        inner[0].kind in {nnkIdent, nnkSym} and
        identText(inner[0]).normalize == "variant" and
        inner[1].kind == nnkExprEqExpr and inner[1].len == 2:
      let typeRepr = inner[1][0].repr
      let defaultRepr = inner[1][1].repr
      output.add(VariantDecl(
        name: nameStr,
        nimType: typeRepr,
        defaultExpr: defaultRepr,
        description: cleanDescription(),
        explicitId: explicitIdFromDocDirective(),
        sourceFile: loc.file,
        sourceLine: loc.line))
      return
    # Shape 2: ``name: T = default`` plus ``@variant`` directive.
    if inner.kind == nnkAsgn and inner.len == 2 and
        tagFromDocDirective():
      let typeRepr = inner[0].repr
      let defaultRepr = inner[1].repr
      output.add(VariantDecl(
        name: nameStr,
        nimType: typeRepr,
        defaultExpr: defaultRepr,
        description: cleanDescription(),
        explicitId: explicitIdFromDocDirective(),
        sourceFile: loc.file,
        sourceLine: loc.line))
      return

proc collectConfigSection(body: NimNode; output: var seq[VariantDecl]) =
  ## Spec-Implementation M1: walk the ``config:`` block body, peeling
  ## leading doc comments per declaration so the ``@variant`` directive
  ## attaches to the next declaration. Non-variant declarations
  ## (``name = "value"``) are silently accepted as informational
  ## metadata; the M1 surface does not register them as Configurables.
  if body.kind != nnkStmtList:
    return
  var pendingDoc = ""
  for stmt in body:
    if stmt.kind == nnkCommentStmt:
      if pendingDoc.len > 0: pendingDoc.add "\n"
      pendingDoc.add stmt.strVal
      continue
    parseVariantDeclaration(stmt, pendingDoc, output)
    pendingDoc = ""

proc zigCrossAutoInjectShellTools(pkg: var PackageDef) =
  ## A package that declares `zig` in ``nativeBuildDeps:`` builds for a zig
  ## cross target through `cross_zig`, whose wrapper edge is a shell script
  ## running ``sh`` and coreutils. Those are the adapter's tools, so they
  ## are added here rather than asked of every recipe: ``sh`` and
  ## ``install-file`` join ``nativeBuildDeps:`` unless already declared
  ## there (Reprobuild-Standard-Library.md, `cross_zig`, amended 2026-11-01).
  ## ``install-file`` is the stdlib's realization of GNU coreutils
  ## (``packages/coreutils_install``, `nixpkgs#coreutils`), whose directory
  ## carries ``rm``, ``mkdir`` and ``chmod``. It is not the catalog's
  ## ``coreutils``: that name has no realization in the catalog, and inside
  ## the catalog's own tree its from-source recipe
  ## (``packages/source/coreutils``) is found first as a workspace sibling,
  ## so a zig recipe there was refused in Nix mode (reprobuild-pm issue
  ## 2026-11-01-zig-recipes-unrealisable-in-nix-mode-coreutils-has-no-realisation).
  ##
  ## Expansion time for the same reason as the Qt6 pass below: tool
  ## identities are allocated from the dependency lists the macro emits, so
  ## a use added when the constructor runs would never be resolved. They are
  ## resolved whenever an edge names them, which includes a native build
  ## through zig (``go_package(staticCgo = true)``).
  var hasZig = false
  var declared: seq[string] = @[]
  for use in pkg.nativeBuildDeps:
    declared.add(use.executableName)
    if use.executableName == "zig":
      hasZig = true
  if not hasZig:
    return
  for tool in ["sh", "install-file"]:
    if tool in declared:
      continue
    pkg.generatedDeps.add("native\x00" & tool)
    pkg.nativeBuildDeps.add(PackageUseDef(
      rawConstraint: tool,
      packageSelector: tool,
      executableName: tool,
      policyPath: @[],
      sourceFile: pkg.sourceFile,
      sourceLine: pkg.sourceLine,
      gateVariant: "",
      gateValue: "",
      depKind: DepKindNative))

proc m9r15pAutoInjectQt6Transitive(pkg: var PackageDef) =
  ## DSL-port M9.R.15p.0.1 — auto-inject ``libxkbcommon`` + ``mesa`` as
  ## buildDeps whenever any ``qt6-*`` dep is declared on the package
  ## (in either ``buildDeps:`` / ``uses:`` or ``nativeBuildDeps:``).
  ##
  ## Why at macro-expansion time? The from-source resolver allocates
  ## tool identities from ``pkg.toolUses`` at macro expansion (the
  ## ``packageUseSeqLiteral`` fold at line ~1487 feeds
  ## ``ProjectInterface.toolUses``). The runtime-only
  ## ``m9r15oCollectQt6TransitiveCmakeDeps`` helper (M9.R.15o.1) reaches
  ## the cache-vars channel but the search-path channel silently drops
  ## because that channel is populated from tool identities established
  ## at expansion time, not when the constructor runs in the ``build:``
  ## body.
  ##
  ## Adding the deps here means every Qt6Gui consumer (KF6 modules /
  ## Plasma / KWin / qt6-wayland / ...) gets the FindXKB +
  ## find_dependency(GLESv2) channels wired transparently without
  ## per-recipe boilerplate. M9.R.15n.3-5 + M9.R.15o.2-4 hand-patched
  ## six recipes; M9.R.15p.0.2 retires that boilerplate.
  ##
  ## Dedup is by ``executableName`` (the first whitespace-split token
  ## of the constraint, e.g. ``"libxkbcommon"``). A recipe that already
  ## declares ``libxkbcommon`` by hand (any constraint, any kind) is
  ## NOT double-injected; a recipe that declares one of the two but
  ## not the other gets only the missing one. Determinism: the two
  ## auto-injected entries always land in the same (``libxkbcommon``,
  ## then ``mesa``) order at the END of ``pkg.toolUses``, AFTER any
  ## user-declared entries.
  var hasQt6 = false
  for use in pkg.toolUses:
    if use.executableName.toLowerAscii().startsWith("qt6"):
      hasQt6 = true
      break
  if not hasQt6:
    for use in pkg.nativeBuildDeps:
      if use.executableName.toLowerAscii().startsWith("qt6"):
        hasQt6 = true
        break
  if not hasQt6:
    return
  var hasXkb = false
  var hasMesa = false
  for use in pkg.toolUses:
    let name = use.executableName.toLowerAscii()
    if name == "libxkbcommon":
      hasXkb = true
    elif name == "mesa":
      hasMesa = true
  for use in pkg.nativeBuildDeps:
    let name = use.executableName.toLowerAscii()
    if name == "libxkbcommon":
      hasXkb = true
    elif name == "mesa":
      hasMesa = true
  if not hasXkb:
    pkg.generatedDeps.add("build\x00libxkbcommon >=1.5")
    pkg.toolUses.add(PackageUseDef(
      rawConstraint: "libxkbcommon >=1.5",
      packageSelector: "libxkbcommon",
      executableName: "libxkbcommon",
      policyPath: @[],
      sourceFile: pkg.sourceFile,
      sourceLine: pkg.sourceLine,
      gateVariant: "",
      gateValue: ""))
  if not hasMesa:
    pkg.generatedDeps.add("build\x00mesa >=23.3")
    pkg.toolUses.add(PackageUseDef(
      rawConstraint: "mesa >=23.3",
      packageSelector: "mesa",
      executableName: "mesa",
      policyPath: @[],
      sourceFile: pkg.sourceFile,
      sourceLine: pkg.sourceLine,
      gateVariant: "",
      gateValue: ""))

proc platformTokenText(node: NimNode): string =
  ## The spelling of one ``platforms:`` entry.
  ##
  ## Three node shapes reach here and all three are the SAME token to a
  ## reader:
  ##
  ##   * ``[windows]``            — an ident; the form the milestone writes;
  ##   * ``[x86_64-windows]``     — Nim parses the hyphen as an infix ``-``,
  ##     so the node is an ``nnkInfix`` tree that has to be folded back into
  ##     the spelling the author typed. Refusing it would mean the paired
  ##     form could only ever be written quoted, which reads worse than the
  ##     bare form beside it and would be a trap nobody expects;
  ##   * ``["x86_64-windows"]``   — a string literal; the escape hatch for
  ##     any token that is not a legal Nim expression.
  case node.kind
  of nnkStrLit..nnkTripleStrLit: node.strVal
  of nnkIdent, nnkSym: $node
  of nnkInfix:
    if node.len == 3 and node[0].eqIdent("-"):
      let lhs = platformTokenText(node[1])
      let rhs = platformTokenText(node[2])
      if lhs.len > 0 and rhs.len > 0: lhs & "-" & rhs else: ""
    else:
      ""
  else: ""

proc concatenatedStrLit(node: NimNode): tuple[ok: bool; text: string] =
  ## A string literal, or a chain of them joined with ``&``.
  ##
  ## ``requireStrLit`` alone would be right in principle — the macro reads the
  ## text at compile time and cannot evaluate an expression — but it would
  ## force every ``msg =`` onto one unwrapped line, and a diagnostic message
  ## is exactly the field an author wants to write in prose. Folding a
  ## literal-only ``&`` chain here keeps the compile-time guarantee and lets
  ## the source wrap.
  if node.isStrLit:
    return (true, node.strVal)
  if node.kind == nnkInfix and node.len == 3 and node[0].eqIdent("&"):
    let lhs = concatenatedStrLit(node[1])
    if lhs.ok:
      let rhs = concatenatedStrLit(node[2])
      if rhs.ok:
        return (true, lhs.text & rhs.text)
  (false, "")

proc isResolvedPlatformsForm(stmt: NimNode): bool =
  ## Is this the CANONICAL ``platforms <expr>`` form — one command argument
  ## that is an ordinary Nim expression?
  ##
  ##   platforms [windows]
  ##   platforms [x86_64 * windows, aarch64 * windows]
  ##   platforms desktopPlatforms
  ##
  ## Stage 1 of the ``package`` macro hands that expression to the compiler
  ## inside ``withPlatformVocabulary``, so by the time the section handler runs
  ## the VALUES are already known and there is nothing here to parse. The
  ## legacy shapes (``platforms: [windows]`` with a colon block, or a trailing
  ## ``msg =``) are not this, and keep their macro-time token walk below.
  stmt.kind == nnkCommand and stmt.len == 2 and
    stmt[1].kind notin {nnkExprEqExpr, nnkAsgn, nnkStmtList}

proc applyResolvedPlatforms(stmt: NimNode; pkg: var PackageDef;
                            resolved: seq[PlatformConstraintDef];
                            docComment: string) =
  ## Record the constraints stage 1 already evaluated.
  ##
  ## No token parsing happens here, and that is the point of the redesign: a
  ## misspelled ``windwos`` never reaches this proc, because it failed earlier
  ## as an undeclared identifier with the compiler's own caret. What IS still
  ## checked are the things a VALUE can get wrong — an empty list, a repeated
  ## coordinate, a cpu/os string a computed expression invented — because
  ## ``platforms someSeq`` can produce all three and the const vocabulary
  ## cannot rule them out.
  ##
  ## Diagnostics point at ``stmt``, which stage 1 deliberately left in the
  ## body for exactly this reason. Per-entry carets are not available for a
  ## computed expression (there are no per-entry nodes), so every message
  ## names the offending coordinate in its text rather than relying on the
  ## caret alone.
  pkg.platformsDeclared = true
  pkg.platformsMessage = docComment
  let loc = lineFile(stmt)

  proc describe(c: PlatformConstraintDef): string =
    if c.cpu == "any" and c.os == "any": "any"
    elif c.cpu == "any": c.os
    elif c.os == "any": c.cpu
    else: c.cpu & "-" & c.os

  proc rejectMarkers(raw, axis, noun, expected: string) =
    ## The vocabulary helpers are total by necessity -- see the comment above
    ## ``narrowPlatformAxis``: an unhandled exception raised while evaluating
    ## a ``static`` argument is DROPPED and the VM carries on (upstream
    ## nim-lang/Nim#22623), so a helper that raised would turn a malformed
    ## declaration into a silently wrong one rather than a compile error.
    ## They encode the failure in the value instead, and this is where it
    ## becomes a compile error, at the author's line.
    if raw.startsWith(PlatformAxisConflict):
      let parts = raw[PlatformAxisConflict.len .. ^1].split('|')
      error("platforms: this entry narrows to both '" & parts[0] & "' and '" &
        parts[1] & "' on the " & axis & " axis. One coordinate names one " &
        noun & "; write two entries if you meant either of them.", stmt)
    if raw.startsWith(PlatformAxisUnknown):
      error("platforms: unknown platform token '" &
        raw[PlatformAxisUnknown.len .. ^1] & "'. Expected " & expected &
        ", or a <cpu>-<os> pair such as x86_64-windows. Microarchitecture " &
        "levels (x86-64-v2, …) are a different axis and are not accepted " &
        "here.", stmt)

  for entry in resolved:
    var constraint = entry
    rejectMarkers(constraint.cpu, "CPU", "CPU family",
      "one of " & KnownPlatformCpuTokens.join(" | "))
    rejectMarkers(constraint.os, "OS", "operating system",
      "one of " & KnownPlatformOsTokens.join(" | "))
    constraint.cpu = canonicalPlatformCpuToken(
      if constraint.cpu.len == 0: "any" else: constraint.cpu)
    constraint.os = canonicalPlatformOsToken(
      if constraint.os.len == 0: "any" else: constraint.os)
    if constraint.cpu notin KnownPlatformCpuTokens:
      error("platforms: '" & entry.cpu & "' is not a CPU family. Expected " &
        "one of " & KnownPlatformCpuTokens.join(" | ") & ". (This value came " &
        "from an expression rather than one of the platform consts, so the " &
        "compiler could not reject it earlier.)", stmt)
    if constraint.os notin KnownPlatformOsTokens:
      error("platforms: '" & entry.os & "' is not an operating system. " &
        "Expected one of " & KnownPlatformOsTokens.join(" | ") & ". (This " &
        "value came from an expression rather than one of the platform " &
        "consts, so the compiler could not reject it earlier.)", stmt)
    constraint.sourceFile = loc.file
    constraint.sourceLine = loc.line
    for existing in pkg.declaredPlatforms:
      if existing.cpu == constraint.cpu and existing.os == constraint.os:
        error("platforms: '" & describe(constraint) & "' is named twice. A " &
          "coordinate declared twice says nothing the first one did not, so " &
          "it is a copy-paste slip rather than a wider declaration.", stmt)
    pkg.declaredPlatforms.add(constraint)

  if pkg.declaredPlatforms.len == 0:
    error("platforms: must name at least one platform. An empty list would " &
      "declare a package that can exist nowhere, which is never what an " &
      "author means; delete the declaration to leave availability inferred " &
      "from the provisioning arms.", stmt)

proc parsePlatformsSection(stmt: NimNode; pkg: var PackageDef) =
  ## PMC-1 — the LEGACY ``platforms:`` shapes, parsed from source text.
  ##
  ##   platforms: [windows]
  ##   platforms: [x86_64-windows, aarch64-windows]
  ##   platforms:
  ##     [windows]
  ##     msg = "Chocolatey is a Windows package manager; it has no " &
  ##       "POSIX build."
  ##   platforms [windows], msg = "…"
  ##
  ## Kept working because recipes in the wild use them, NOT because they are
  ## the recommended spelling. Everything this proc does by reading
  ## identifiers as text is what ``DSL-Macro-Authoring-Guide.md`` lists as the
  ## anti-pattern: ``windows`` here is not a symbol, so a typo produces this
  ## proc's message rather than the compiler's, name resolution answers to
  ## this walker rather than to Nim's scope rules, and ``platforms: someSeq``
  ## cannot work. The canonical ``platforms <expr>`` form (see
  ## ``isResolvedPlatformsForm``) has none of those properties, and new
  ## recipes should use it.
  var bracket: NimNode = nil
  var message = ""
  var sawMessage = false

  proc takeMessage(valueNode: NimNode) =
    if sawMessage:
      error("platforms: msg may be given only once", valueNode)
    let folded = concatenatedStrLit(valueNode)
    if not folded.ok:
      error("platforms: msg must be a string literal (or a `&` chain of " &
        "them) in this legacy form: the macro reads it at compile time and " &
        "cannot evaluate an expression here. The canonical form has no " &
        "`msg` at all — write the reason as a `##` doc comment above " &
        "`platforms <expr>` and it becomes the message.", valueNode)
    message = folded.text
    sawMessage = true

  proc consume(node: NimNode) =
    case node.kind
    of nnkBracket:
      if not bracket.isNil:
        error("platforms: expects exactly one [...] list", node)
      bracket = node
    of nnkPrefix:
      # ``@[windows]`` — accepted so the list reads the same as every other
      # seq literal in the DSL.
      if node.len == 2 and node[0].eqIdent("@"):
        consume(node[1])
      else:
        error("unsupported platforms: entry: " & node.repr, node)
    of nnkExprEqExpr, nnkAsgn:
      if identText(node[0]).normalize in ["msg", "message", "reason"]:
        takeMessage(node[1])
      else:
        error("platforms: accepts only `msg = \"...\"` alongside the list; " &
          "got `" & identText(node[0]) & "`", node)
    of nnkStmtList:
      for child in node:
        if child.kind == nnkCommentStmt:
          continue
        consume(child)
    of nnkCommentStmt:
      discard
    else:
      error("platforms: expects a [...] list of platform tokens; got " &
        node.repr & ". The canonical form is `platforms [windows]` — one " &
        "command argument, no colon — where the entries are ordinary " &
        "expressions the compiler resolves.", node)

  for i in 1 ..< stmt.len:
    consume(stmt[i])
  if bracket.isNil:
    error("platforms: requires a list, e.g. `platforms: [windows]`", stmt)

  pkg.platformsDeclared = true
  pkg.platformsMessage = message
  for entry in bracket:
    let token = platformTokenText(entry)
    if token.len == 0:
      error("platforms: entries must be identifiers or string literals " &
        "(the macro reads them at compile time and cannot evaluate an " &
        "expression here); got " & entry.repr, entry)
    let parsed = parsePlatformConstraintToken(token)
    if not parsed.ok:
      error("unknown platform token '" & token & "' in platforms:. " &
        "Expected an OS (" & KnownPlatformOsTokens.join(" | ") & "), a CPU " &
        "family (" & KnownPlatformCpuTokens.join(" | ") & "), or a " &
        "<cpu>-<os> pair such as x86_64-windows. Microarchitecture levels " &
        "(x86-64-v2, …) are not part of this axis.", entry)
    var constraint = PlatformConstraintDef(cpu: parsed.cpu, os: parsed.os)
    let entryLoc = lineFile(entry)
    constraint.sourceFile = entryLoc.file
    constraint.sourceLine = entryLoc.line
    for existing in pkg.declaredPlatforms:
      if existing.cpu == constraint.cpu and existing.os == constraint.os:
        error("duplicate platform '" & token & "' in platforms:", entry)
    pkg.declaredPlatforms.add(constraint)
  if pkg.declaredPlatforms.len == 0:
    error("platforms: must name at least one platform. An empty list would " &
      "declare a package that can exist nowhere, which is never what an " &
      "author means; delete the block to leave availability inferred from " &
      "the provisioning arms.", stmt)

proc lintArmsAgainstDeclaredPlatforms(body: NimNode; pkg: PackageDef) =
  ## PMC-1 lint: an arm whose ``os =`` / ``cpu =`` falls outside the declared
  ## ``platforms:`` is a typo, and before PMC-1 nothing could catch it — a
  ## Windows-only package carrying an ``os = "linux"`` tarball produced no
  ## diagnostic anywhere, it just silently offered an arm no consumer of that
  ## package could ever legitimately select.
  ##
  ## Only LITERAL ``cpu`` / ``os`` values are checked. An expression is not
  ## knowable at macro time and is skipped rather than rejected, the same rule
  ## ``litText`` documents for every other macro-time whitelist.
  if not pkg.platformsDeclared:
    return

  proc declaredCovers(cpuText, osText: string): bool =
    let constraint = PlatformConstraintDef(
      cpu: canonicalPlatformCpuToken(cpuText),
      os: canonicalPlatformOsToken(osText))
    # An arm is inside the declaration when SOME declared coordinate covers
    # it. ``platformConstraintMatchesHost`` asks the same question with the
    # roles swapped (does this host fall inside this coordinate?), and the
    # arm's own (cpu, os) is exactly a host coordinate.
    for declared in pkg.declaredPlatforms:
      if platformConstraintMatchesHost(declared, constraint.cpu, constraint.os):
        return true
    false

  proc describeDeclared(): string =
    var parts: seq[string] = @[]
    for declared in pkg.declaredPlatforms:
      if declared.cpu == "any" and declared.os == "any": parts.add("any")
      elif declared.cpu == "any": parts.add(declared.os)
      elif declared.os == "any": parts.add(declared.cpu)
      else: parts.add(declared.cpu & "-" & declared.os)
    "[" & parts.join(", ") & "]"

  proc checkEntry(entry: NimNode; what: string) =
    var cpuText = ""
    var osText = ""
    for i in 1 ..< entry.len:
      let cpuValue = namedValue(entry[i], "cpu")
      if not cpuValue.isNil: cpuText = litText(cpuValue)
      let osValue = namedValue(entry[i], "os")
      if not osValue.isNil: osText = litText(osValue)
      # ``tarball(url = …, os = "linux")`` reaches here as a call whose
      # arguments are nnkExprEqExpr children of a nnkPar / nnkCall node.
      if entry[i].kind in {nnkPar, nnkCall, nnkCommand}:
        for j in 0 ..< entry[i].len:
          let nestedCpu = namedValue(entry[i][j], "cpu")
          if not nestedCpu.isNil: cpuText = litText(nestedCpu)
          let nestedOs = namedValue(entry[i][j], "os")
          if not nestedOs.isNil: osText = litText(nestedOs)
    if cpuText.len == 0 and osText.len == 0:
      return
    if declaredCovers(cpuText, osText):
      return
    let armDesc =
      (if cpuText.len > 0: "cpu = \"" & cpuText & "\"" else: "") &
      (if cpuText.len > 0 and osText.len > 0: ", " else: "") &
      (if osText.len > 0: "os = \"" & osText & "\"" else: "")
    error("package '" & pkg.packageName & "' declares platforms: " &
      describeDeclared() & ", but this " & what & " arm targets " & armDesc &
      ", which is outside it. Either widen platforms: or fix the arm — an " &
      "arm no declared platform can select is unreachable, and before PMC-1 " &
      "nothing said so.", entry)

  for stmt in body:
    if calleeName(stmt).normalize != "provisioning":
      continue
    if stmt.len < 2:
      continue
    let armBody = stmt[stmt.len - 1]
    if armBody.kind != nnkStmtList:
      continue
    for entry in armBody:
      let armName = calleeName(entry).normalize
      case armName
      of "tarball":
        checkEntry(entry, "tarball")
      of "scoopapp", "scooppackage":
        # A Scoop arm is Windows by construction; it carries no ``os =``.
        if not declaredCovers("", "windows"):
          error("package '" & pkg.packageName & "' declares platforms: " &
            describeDeclared() & ", but a scoopApp arm is Windows-only by " &
            "construction. Either widen platforms: to include windows or " &
            "drop the arm.", entry)
      else:
        discard

proc parseMiBLiteral(text: string; node: NimNode): int =
  ## ``"<N>MiB"`` or ``"<N>GiB"`` (whole numbers only) as MiB. The unit is
  ## spelled out because a hook's peak is stated by a person and read by one:
  ## ``"8GiB"`` cannot be mistaken for bytes.
  var digits = ""
  var unit = ""
  for ch in text:
    if ch in {'0'..'9'} and unit.len == 0: digits.add(ch)
    else: unit.add(ch)
  if digits.len == 0 or digits.len > 7 or unit notin ["MiB", "GiB"]:
    error("vcsHookAdmission: expectMem must be a string like \"512MiB\" " &
      "or \"8GiB\" (a whole number and MiB or GiB); got \"" & text & "\"",
      node)
  result = parseInt(digits)
  if unit == "GiB": result = result * 1024
  if result <= 0:
    error("vcsHookAdmission: expectMem must be more than zero", node)

proc parseVcsHookAdmission(stmt: NimNode; packageName: string;
                           earlier: seq[VcsHookAdmissionDef]):
    VcsHookAdmissionDef =
  ## One ``vcsHookAdmission`` clause (see ``VcsHookAdmissionDef``). Every
  ## argument is a literal: ``repro hooks ensure`` needs the values without
  ## evaluating the recipe.
  if stmt.len < 2 or not stmt[1].isStrLit:
    error("vcsHookAdmission expects a stage first, as a string literal: " &
      "\"pre-commit\" or \"pre-push\"", stmt)
  result.stage = stmt[1].strVal
  if result.stage notin ["pre-commit", "pre-push"]:
    error("vcsHookAdmission: the stage must be \"pre-commit\" or " &
      "\"pre-push\" (the stages whose chained hook the dispatcher runs " &
      "before the commit or push); got \"" & result.stage & "\"", stmt[1])
  for previous in earlier:
    if previous.stage == result.stage:
      error("vcsHookAdmission: stage \"" & result.stage & "\" is declared " &
        "twice in package '" & packageName & "'", stmt[1])
  var sawWidth = false
  var sawMem = false
  for i in 2 ..< stmt.len:
    let arg = stmt[i]
    if arg.kind != nnkExprEqExpr or arg[0].kind notin {nnkIdent, nnkSym}:
      error("vcsHookAdmission: after the stage, give named arguments: " &
        "width = MIN..PREF, expectMem = \"8GiB\", and optionally " &
        "lane = \"name\"", arg)
    case arg[0].strVal.normalize
    of "width":
      let r = arg[1]
      if r.kind != nnkInfix or r[0].strVal != ".." or
          r[1].kind != nnkIntLit or r[2].kind != nnkIntLit:
        error("vcsHookAdmission: width must be a literal range MIN..PREF " &
          "of whole slots, for example 1..4", r)
      result.minSlots = int(r[1].intVal)
      result.preferredSlots = int(r[2].intVal)
      if result.minSlots < 1 or result.preferredSlots < result.minSlots:
        error("vcsHookAdmission: width needs 1 <= MIN <= PREF", r)
      sawWidth = true
    of "expectmem":
      if not arg[1].isStrLit:
        error("vcsHookAdmission: expectMem must be a string literal such " &
          "as \"8GiB\"", arg[1])
      result.expectMemMiB = parseMiBLiteral(arg[1].strVal, arg[1])
      sawMem = true
    of "lane":
      if not arg[1].isStrLit or arg[1].strVal.len == 0:
        error("vcsHookAdmission: lane must be a non-empty string literal",
          arg[1])
      for ch in arg[1].strVal:
        if ch notin {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}:
          error("vcsHookAdmission: lane may hold letters, digits, '-', " &
            "'_' and '.' only", arg[1])
      result.lane = arg[1].strVal
    else:
      error("vcsHookAdmission: unknown argument '" & arg[0].strVal &
        "'; expected width, expectMem or lane", arg)
  if not sawWidth or not sawMem:
    error("vcsHookAdmission: width and expectMem are both required (the " &
      "figures admission needs before the daemon has learned the stage)",
      stmt)

proc parsePackageDef(name: NimNode; body: NimNode;
                     resolvedPlatforms: seq[PlatformConstraintDef] = @[];
                     resolvedToolProvisioning: string = "";
                     resolvedUses: seq[PackageUseDef] = @[]):
    PackageDef =
  ## ``resolvedPlatforms`` carries the values stage 1 of the ``package`` macro
  ## already had the compiler evaluate. It is consulted only for the canonical
  ## ``platforms <expr>`` form; the legacy shapes still parse their own tokens,
  ## and a package with no ``platforms`` declaration ignores it entirely.
  let loc = lineFile(name)
  result.packageName = packageNameText(name)
  result.sourceFile = loc.file
  result.sourceLine = loc.line
  # The doc comment immediately preceding a statement documents THAT
  # statement, the way it does everywhere else in Nim. Same accumulate-then-
  # reset shape as ``parseVariantsSection``'s ``pendingDoc`` above, one level
  # out: this walks the PACKAGE body where that walks a ``config:`` body. The
  # two are not factored into a shared helper because the shape is three lines
  # and the loops they live in are otherwise unrelated.
  #
  # ``platforms`` is the only section that reads it so far, so the tracker is
  # reset by any non-comment statement and nothing else has to know about it.
  var pendingDocComment = ""
  for stmt in body:
    if stmt.kind == nnkCommentStmt:
      if pendingDocComment.len > 0: pendingDocComment.add("\n")
      pendingDocComment.add(stmt.strVal)
      continue
    let docForStmt = pendingDocComment
    pendingDocComment = ""
    if calleeName(stmt).normalize == "executable":
      result.executables.add(parseExecutable(result.packageName, stmt))
    elif calleeName(stmt).normalize == "library":
      result.libraries.add(parseLibrary(result.packageName, stmt))
    elif calleeName(stmt).normalize in ["defaulttoolprovisioning", "toolprovisioning"]:
      # The VALUE arrives in ``resolvedToolProvisioning``: stage 1 wrapped
      # this statement's argument in ``withToolProvisioningVocabulary`` and
      # the compiler evaluated it. Nothing here reads ``stmt[1]`` -- which is
      # the point, because the argument may be any Nim expression that yields
      # one of the modes, including a ``when`` chosen per host.
      #
      # The statement is still walked (stage 1 left it in the body) so the
      # arity check and the refusal below can point ``error`` at the author's
      # own line rather than at a synthesized node.
      if stmt.len != 2:
        error("defaultToolProvisioning expects exactly one argument: a mode " &
          "(path, nix, tarball, scoop, fromSource) or any expression " &
          "yielding one", stmt)
      # M9.R.8 — ``from-source`` is the CLI's canonical spelling and the one
      # the model carries; the vocabulary spells it ``fromSource`` because a
      # hyphen cannot appear in a Nim identifier. Both reach here as the same
      # string.
      if resolvedToolProvisioning.normalize notin
          ["path", "nix", "tarball", "scoop", "from-source"]:
        error("defaultToolProvisioning must be one of: path, nix, tarball, " &
          "scoop, fromSource; got \"" & resolvedToolProvisioning & "\"",
          stmt[1])
      result.defaultToolProvisioning = resolvedToolProvisioning
    elif calleeName(stmt).normalize == "vcshookadmission":
      # ``vcsHookAdmission "pre-commit", width = 1..4,
      # expectMem = "8GiB"[, lane = "name"]``. Read here, at compile time,
      # because ``repro hooks ensure`` takes the figures from the interface
      # artifact and bakes them into the stage's dispatcher, which then runs
      # the stage's chained hook under one RunQuota lease.
      result.vcsHookAdmissions.add(
        parseVcsHookAdmission(stmt, result.packageName,
          result.vcsHookAdmissions))
    elif calleeName(stmt).normalize == "lockfile":
      # §4.3's package-level rung: "A **package-level** `lockFile` remains
      # available as a default that artifacts inherit and may override."
      result.lockFile = parseLockFileDesignation(stmt,
        "package " & result.packageName)
    elif calleeName(stmt).normalize == "platforms":
      # PMC-1: package-level declared availability. Parsed here so the
      # ``platforms:`` fields land on the same ``PackageDef`` the registry
      # already carries; the arm lint runs once at the end, after every
      # provisioning arm has been collected.
      if result.platformsDeclared:
        error("platforms: may be declared only once per package", stmt)
      if isResolvedPlatformsForm(stmt):
        applyResolvedPlatforms(stmt, result, resolvedPlatforms,
                               docForStmt.strip())
      else:
        parsePlatformsSection(stmt, result)
    elif calleeName(stmt).normalize == "packagesource":
      # M5 SELF-HOST — ``packageSource "<name>", "<provenance>"``: where the
      # realized artifact of a depended-on package comes from, so the
      # committed lock can pin it with a coordinate rather than only a name
      # and a version. Recognized HERE rather than left as a loose top-level
      # call because this loop silently ignores a package-body statement it
      # does not recognize; a declaration that reads as part of the package
      # and quietly does nothing is the worst of the three options.
      if stmt.len != 3:
        error("packageSource expects two string literals: " &
          "packageSource \"<package>\", \"store\"|\"registry:<name>\"",
          stmt)
      let sourcedPackage = requireStrLit(stmt[1], "packageSource")
      let provenance = requireStrLit(stmt[2], "packageSource")
      if sourcedPackage.len == 0:
        error("packageSource: the package name is empty", stmt[1])
      if provenance != "store" and
          not (provenance.startsWith("registry:") and
               provenance.len > "registry:".len):
        error("packageSource: \"" & provenance & "\" is not a source " &
          "provenance reprobuild can pin; expected \"store\" or " &
          "\"registry:<name>\"", stmt[2])
      for existing in result.packageSources:
        if existing.packageName == sourcedPackage:
          error("packageSource: " & sourcedPackage &
            " already has a declared source provenance (\"" &
            existing.source & "\")", stmt)
      let psLoc = stmt.lineInfoObj
      result.packageSources.add(PackageSourceDecl(
        packageName: sourcedPackage, source: provenance,
        sourceFile: recipeSourceName(psLoc.filename),
        sourceLine: psLoc.line))
    elif calleeName(stmt).normalize == "uses":
      # Entries arrive in `resolvedUses`, routed below: stage 1 lowered this
      # block into an expression and the compiler evaluated its `when`s.
      discard
    elif calleeName(stmt).normalize == "builddeps":
      # DSL-port M9.R.1: ``buildDeps:`` is the canonical spelling of
      # the legacy ``uses:`` block. Both populate the SAME ``toolUses``
      # seq so existing solver / wrapper-code paths see no change, and
      # ``registeredBuildDeps(...)`` returns the union. The M9.R.5
      # recipe sweep will rename ``uses:`` -> ``buildDeps:`` across the
      # 84 from-source recipes; until then ``uses:`` keeps working
      # untouched.
      discard
    elif calleeName(stmt).normalize == "nativebuilddeps":
      # DSL-port M9.R.1: ``nativeBuildDeps:`` carries BUILD-platform
      # tools the recipe needs to run the build (compilers, code
      # generators). Parsed with the same minispec grammar as
      # ``uses:`` / ``buildDeps:``; stored in a separate slot on
      # ``PackageDef`` so it does NOT leak into ``toolUses`` (the
      # downstream solver / cross-project surface).
      discard
    elif calleeName(stmt).normalize == "runtimedeps":
      # DSL-port M9.R.1: ``runtimeDeps:`` carries HOST-platform
      # tools/libraries consumers need at runtime or link time.
      # Parsed with the same minispec grammar as ``uses:`` /
      # ``buildDeps:``; stored in a separate slot on ``PackageDef``.
      discard
    elif calleeName(stmt).normalize == "provisioning":
      if stmt.len < 2:
        error("provisioning expects a body", stmt)
      collectProvisioning(stmt[stmt.len - 1], result.nixProvisioning,
        result.tarballProvisioning, result.scoopProvisioning,
        result.environmentPrefixProvisioning)
    elif calleeName(stmt).normalize == "runtimelibrary":
      # Producer-side runtime library declaration:
      #
      #   runtimeLibrary "clingo", dir = runtimeLibDir(plConda), os = "windows"
      #
      # The package that PROVIDES the library declares where it lives, because
      # it is the only party that knows its own prefix layout. The consuming
      # half is the existing ``runtimeDeps:`` block, and the engine joins the
      # two — a consumer never has to know that clingo happens to be
      # ``Library/bin`` on conda-forge win-64 and ``lib`` on nixpkgs.
      #
      # Repeated per (cpu, os) slice, exactly like ``tarball`` entries, since
      # the directory follows the provisioning source rather than the package.
      if stmt.len < 2:
        error("runtimeLibrary expects a name, e.g. " &
          "runtimeLibrary \"clingo\", dir = runtimeLibDir(plConda)", stmt)
      var lib: RuntimeLibraryDef
      let libLoc = lineFile(stmt)
      lib.sourceFile = libLoc.file
      lib.sourceLine = libLoc.line
      # The name is a map key on the consumer side, so it must be knowable
      # here. Everything else is spliced verbatim and evaluated by the
      # compiler, which is what lets the layout vocabulary be used.
      lib.name = requireStrLit(stmt[1], "runtimeLibrary name")
      if lib.name.len == 0:
        error("runtimeLibrary name must not be empty", stmt)
      var dirNode: NimNode = nil
      var cpuNode, osNode: NimNode = nil
      for i in 2 ..< stmt.len:
        let dirValue = namedValue(stmt[i], "dir")
        if not dirValue.isNil:
          dirNode = dirValue
          lib.dir = exprCode(dirValue)
        let cpuValue = namedValue(stmt[i], "cpu")
        if not cpuValue.isNil:
          cpuNode = cpuValue
          lib.cpu = exprCode(cpuValue)
        let osValue = namedValue(stmt[i], "os")
        if not osValue.isNil:
          osNode = osValue
          lib.os = exprCode(osValue)
      if dirNode.isNil:
        error("runtimeLibrary requires dir = \"<prefix-relative-dir>\" — the " &
          "directory holding the LOADABLE artifact, which on Windows is the " &
          "bin directory, not the lib one", stmt)
      let dirText = litText(dirNode)
      if dirNode.isStrLit and dirText.len == 0:
        error("runtimeLibrary dir must not be empty", stmt)
      if dirText.len > 0 and dirText != "." and dirText.unsafeRelativePath:
        error("runtimeLibrary dir must be relative to the realized prefix",
          stmt)
      # Same whitelists as tarball provisioning, checked only where the text
      # is knowable. A mismatch here would silently make the entry match no
      # host at all, which is the failure this refuses to allow.
      let cpuText = litText(cpuNode)
      if cpuText.len > 0 and
          cpuText.toLowerAscii() notin ["any", "x86_64", "aarch64"]:
        error("runtimeLibrary cpu must be one of any|x86_64|aarch64; got '" &
          cpuText & "'", stmt)
      let osText = litText(osNode)
      if osText.len > 0 and osText.toLowerAscii() notin
          ["any", "windows", "linux", "macos", "darwin"]:
        error("runtimeLibrary os must be one of " &
          "any|windows|linux|macos|darwin; got '" & osText & "'", stmt)
      result.runtimeLibraries.add(lib)
    elif calleeName(stmt).normalize == "pinned":
      # Collected below, once ``resolvedUses`` is routed: whether an entry
      # repeats a ``uses:`` selector is decided against the evaluated list.
      discard
    elif calleeName(stmt).normalize == "usesimportpath":
      if stmt.len != 2:
        error("usesImportPath expects exactly one string literal", stmt)
      result.usesImportPaths.add(requireStrLit(stmt[1], "usesImportPath"))
    elif calleeName(stmt).normalize == "devenv":
      if stmt.len < 2:
        error("devEnv expects a body", stmt)
      result.hasDevEnv = true
      result.devEnvBodyHash = stableHashHex(result.packageName & ".dev-env\n" &
        stmt[stmt.len - 1].repr)
    elif calleeName(stmt).normalize == "config":
      # Spec-Implementation M1 — variants surface. The ``config:`` block
      # carries (a) informational scalar metadata (``sourceRepository``
      # etc.) the M1 surface accepts but does not register, and (b)
      # ``variant: T = default`` declarations that the ``package`` macro
      # lowers into ``declareVariant[T](...)`` calls plus a single
      # ``finalizeVariants()`` call once the block ends.
      if stmt.len >= 2:
        collectConfigSection(stmt[stmt.len - 1], result.variants)
    elif calleeName(stmt).normalize == "outputs":
      # Recipe-Val M8: package-level multi-output partitioning. The
      # ``outputs:`` block holds one ``output <name>:`` entry per
      # logical Nix-style output (``$out`` / ``$out-man`` /
      # ``$out-doc`` / ``$out-dev``). Empty / absent ``outputs:``
      # keeps legacy single-output behavior.
      parseOutputsBlock(result.packageName, stmt, result.outputs)
  # PMC-1 lint: every provisioning arm must fall inside the declared
  # ``platforms:``. Runs after the section loop so it sees every arm
  # regardless of the order the author wrote the blocks in. Inert for the
  # ~262 stdlib entries that declare nothing.
  # Route the compiler-evaluated dependency entries back to the list each was
  # written in. `depKind` is the tag stage 1 put on every entry, and it is the
  # only thing distinguishing the four blocks once they share one expression.
  # `uses:` and `buildDeps:` intentionally land in the same list -- they are
  # two spellings of one block, as the `buildDeps` arm above documents.
  #
  # This runs before the passes below, all of which read these lists.
  for entry in resolvedUses:
    case entry.depKind
    of DepKindNative:
      result.nativeBuildDeps.add(entry)
    of DepKindRuntime:
      result.runtimeDeps.add(entry)
    else:
      result.toolUses.add(entry)
  # ``pinned:`` — lock-pinned siblings that are cloned, not built against
  # (Unified-Locking-And-Hooks.md §14.2 item 4). Deliberately parsed apart
  # from the dependency blocks above: an entry is a repository NAME, never a
  # ``uses:`` selector, so it must not reach ``toolUses`` (which would import
  # the sibling's recipe into this compile and fold it into lock generation,
  # the cost this block exists to avoid).
  for stmt in body:
    if calleeName(stmt).normalize != "pinned":
      continue
    if stmt.kind notin {nnkCall, nnkCommand} or stmt.len < 2:
      error("pinned expects a block of sibling repository names, e.g. " &
        "`pinned:` followed by indented string literals", stmt)
    var entries: seq[NimNode] = @[]
    for i in 1 ..< stmt.len:
      if stmt[i].kind == nnkStmtList:
        for entry in stmt[i]:
          entries.add(entry)
      else:
        entries.add(stmt[i])
    if entries.len == 0:
      error("pinned: names no sibling; list at least one repository name " &
        "or remove the block", stmt)
    for entry in entries:
      if not entry.isStrLit:
        error("pinned: an entry must be a string literal naming a " &
          "repository (the lock records it by that name, so the macro " &
          "has to read it at compile time)", entry)
      let sibling = entry.strVal
      let problem = pinnedSiblingNameProblem(sibling)
      if problem.len > 0:
        error("pinned: " & problem, entry)
      if sibling in result.pinnedSiblings:
        error("pinned: '" & sibling & "' is listed twice in package '" &
          result.packageName & "'", entry)
      for used in result.toolUses & result.nativeBuildDeps &
          result.runtimeDeps:
        if used.packageSelector == sibling:
          error("pinned: '" & sibling & "' is also a `uses:` dependency of " &
            "package '" & result.packageName & "'. A `uses:` already pins " &
            "its sibling in repro.lock, so declare it once: keep the " &
            "`uses:` if the build reads it, otherwise keep only `pinned:`",
            entry)
      result.pinnedSiblings.add(sibling)
  lintArmsAgainstDeclaredPlatforms(body, result)
  # DSL-port M9.R.15p.0.1 — after all user-declared deps are
  # collected, auto-inject the Qt6Gui transitive ``find_dependency``
  # targets (``libxkbcommon`` + ``mesa``) into ``toolUses`` so every
  # Qt6Gui consumer gets the search-path channels wired transparently.
  # See ``m9r15pAutoInjectQt6Transitive`` for the architectural
  # rationale + dedup semantics. Inert for non-qt6 recipes.
  m9r15pAutoInjectQt6Transitive(result)
  # ReproOS-Add-On-Mode A15: `cross_zig`'s wrapper edge runs `sh` and
  # coreutils; a package that declares `zig` gets them declared too.
  zigCrossAutoInjectShellTools(result)
  # Windows-dev-env M1: a recipe with a non-empty ``uses:`` toolchain
  # floor but NO explicit ``devEnv:`` block still exposes dev-env
  # introspection (see ``runtime_provider.providerManifest``). Give that implicit entry a
  # deterministic, content-derived ``devEnvBodyHash`` computed from the
  # floor itself so the manifest entry has a stable, floor-derived body
  # hash that re-keys when the floor changes. Explicit ``devEnv:`` blocks
  # already set ``devEnvBodyHash`` above (and ``hasDevEnv``), so this only
  # fires for the implicit case. Runs after ``m9r15pAutoInjectQt6Transitive``
  # so any auto-injected floor entries are folded into the hash.
  if not result.hasDevEnv and result.toolUses.len > 0:
    var floorRepr = result.packageName & ".dev-env.implicit-floor.v1\n"
    for useDef in result.toolUses:
      floorRepr.add(useDef.rawConstraint & "\x1f" & useDef.packageSelector &
        "\x1f" & useDef.executableName & "\x1f" &
        useDef.policyPath.join("/") & "\x1f" & useDef.gateVariant & "\x1f" &
        useDef.gateValue & "\n")
    result.devEnvBodyHash = stableHashHex(floorRepr)

proc escForCode(text: string): string =
  text.escape()


proc escapedCodeList(items: openArray[string]): string =
  ## ``"a", "b"`` — string literals for splicing into generated code.
  var parts: seq[string] = @[]
  for item in items:
    parts.add(escForCode(item))
  parts.join(", ")

proc envPassthroughCode(actionRef, site: string;
                        names, refs: openArray[string]): string =
  ## The statements a generated typed wrapper runs after it records its
  ## edge: the tool's declared names go on the registered edge AND on the
  ## handle the wrapper returns (``appendRegisteredActionEnvPassthrough``'s
  ## ``var`` overload). Spliced into the body, never exposed as a formal, for
  ## the reason the ``nonDeterminism`` splice gives: a formal could be
  ## overridden or dropped at a call site, and the declaration is the tool's.
  ##
  ## A referenced const list is passed on by name, so it resolves in the
  ## module that declared the tool (the ``nim`` tool's module imports
  ## ``ScratchLocationEnvNames``), and its names are checked there at compile
  ## time: a list holding an empty name or ``PATH`` is a compile error naming
  ## ``site``, as a literal one is.
  if names.len > 0:
    result.add("  appendRegisteredActionEnvPassthrough(" & actionRef & ", [" &
      escapedCodeList(names) & "])\n")
  for refCode in refs:
    let problemCall = "envPassthroughNamesProblem(" & refCode & ", " &
      escForCode(site & " (envPassthrough " & refCode & ")") & ")"
    result.add("  when " & problemCall & ".len > 0:\n")
    result.add("    {.error: " & problemCall & ".}\n")
    result.add("  appendRegisteredActionEnvPassthrough(" & actionRef & ", " &
      refCode & ")\n")

proc scratchEnvCode(actionRef: string; names: openArray[string]): string =
  ## The statement a generated typed wrapper runs after it records its edge:
  ## the tool's scratch-directory variables (``scratchEnv`` in its ``cli:``
  ## block) go on the registered edge and on the handle it returns
  ## (``appendRegisteredActionScratchEnv``'s ``var`` overload). Spliced, never
  ## a formal, for the reason ``envPassthroughCode`` gives: the declaration
  ## is the tool's, and a call site may add names but not drop one.
  if names.len > 0:
    result.add("  appendRegisteredActionScratchEnv(" & actionRef & ", [" &
      escapedCodeList(names) & "])\n")

proc inputCheckPolicyCode(policy: ActionCacheFingerprintPolicy): string =
  ## The source text of a typed wrapper's ``actionCachePolicy`` default
  ## (Caching-Architecture D2): the declared policy, or the unstated default.
  case policy
  of acfpUnstated: "defaultActionCachePolicy()"
  of acfpTimestamp: "acfpTimestamp"
  of acfpChecksum: "acfpChecksum"
  of acfpHybrid: "acfpHybrid"

proc dependencyPolicyCode(policy: BuildActionDependencyPolicy): string =
  proc ignoredCode(): string =
    if policy.ignoredInputPrefixes.len == 0:
      return ""
    result = "ignoredInputPrefixes = @["
    for i, prefix in policy.ignoredInputPrefixes:
      if i > 0:
        result.add(", ")
      result.add(escForCode(prefix))
    result.add("]")

  proc depfilesCode(): string =
    result = "depfiles = @["
    for i, path in policy.depfiles:
      if i > 0:
        result.add(", ")
      result.add(escForCode(path))
    result.add("]")

  proc captureParts(): seq[string] =
    # DA-6 — only emit when the tool declared a NARROWING, so a regenerated
    # recipe for a tool that declared nothing stays byte-identical to a fresh
    # one. The default (`mcbFullCapture`) is the zero value on both sides, so
    # omitting it round-trips.
    #
    # It is spelled `captureBreadth = ...` rather than the
    # `captureNonDeterminism = false` that means the same thing: generated code
    # is read by people, and a generator that emits the legacy spelling teaches
    # it. The parser accepts both. The VALUE is the enum member rather than the
    # DSL word, because this text is Nim source handed to a constructor call,
    # not a `dependencyPolicy` declaration.
    if policy.captureBreadth == mcbOmitAmbientReads:
      result.add("captureBreadth = mcbOmitAmbientReads")

  case policy.kind
  of bdpDefault:
    var parts: seq[string] = @[]
    if policy.ignoredInputPrefixes.len > 0:
      parts.add(ignoredCode())
    parts.add(captureParts())
    "defaultDependencyPolicy(" & parts.join(", ") & ")"
  of bdpAutomaticMonitor:
    var parts: seq[string] = @[]
    if policy.ignoredInputPrefixes.len > 0:
      parts.add(ignoredCode())
    parts.add(captureParts())
    "automaticMonitorPolicy(" & parts.join(", ") & ")"
  of bdpMakeDepfile:
    var parts: seq[string] = @[]
    if policy.depfiles.len > 0:
      parts.add(depfilesCode())
    if policy.ignoredInputPrefixes.len > 0:
      parts.add(ignoredCode())
    parts.add(captureParts())
    # ``makeDepfilePolicy`` is the only constructor that accepts this, and it
    # is only emitted when set, so an edge that never opted in regenerates
    # byte-identically.
    if policy.suppressMonitorShimSeed:
      parts.add("suppressMonitorShimSeed = true")
    "makeDepfilePolicy(" & parts.join(", ") & ")"
  of bdpIomonReport:
    # First positional arg is the produced ``.iomon`` path; capture flags are
    # named. ``iomonReportPolicy`` carries the path on ``depfiles``.
    let pathLit =
      if policy.depfiles.len > 0: escForCode(policy.depfiles[0])
      else: escForCode("")
    var parts = @[pathLit]
    parts.add(captureParts())
    "iomonReportPolicy(" & parts.join(", ") & ")"

proc packageUseSeqLiteral(uses: seq[PackageUseDef]): string =
  ## DSL-port M9.R.1: shared serializer for ``seq[PackageUseDef]``
  ## (``toolUses`` / ``nativeBuildDeps`` / ``runtimeDeps`` all use the
  ## same shape). Returns the bracket-form literal starting with ``@[``
  ## and ending with ``]`` so the caller splices it directly after the
  ## field name in a ``PackageDef(...)`` literal.
  result = "@["
  for useIndex, useDef in uses:
    if useIndex > 0:
      result.add(", ")
    result.add("PackageUseDef(rawConstraint: " & escForCode(
        useDef.rawConstraint) &
      ", packageSelector: " & escForCode(useDef.packageSelector) &
      ", executableName: " & escForCode(useDef.executableName) &
      ", policyPath: @[")
    for policyIndex, policy in useDef.policyPath:
      if policyIndex > 0:
        result.add(", ")
      result.add(escForCode(policy))
    result.add("], sourceFile: " & escForCode(useDef.sourceFile) &
      ", sourceLine: " & $useDef.sourceLine &
      ", gateVariant: " & escForCode(useDef.gateVariant) &
      ", gateValue: " & escForCode(useDef.gateValue) &
      # Named-Lock-Files NLF-M7 (§4.6): the platform tag rides ALONG WITH the
      # entry, so the concatenation below no longer erases which of the three
      # lists it came from.
      ", depKind: " & escForCode(useDef.depKind) & ")")
  result.add("]")

proc codeListLiteral(codes: openArray[string]): string =
  ## ``@[<code>, <code>]`` from expression-source strings, spliced verbatim.
  result = "@["
  for i, code in codes:
    if i > 0:
      result.add(", ")
    result.add(code)
  result.add("]")

proc tarballArchiveDetailLiteral*(detail: TarballArchiveDetail): string =
  ## GM4b: the ``TarballArchiveDetail(...)`` literal for a macro-time detail
  ## whose fields hold expression SOURCE. The single emitter both the
  ## in-package and the ``provisioningFor`` routes use.
  "TarballArchiveDetail(version: " & codeOrEmpty(detail.version) &
    ", sha512: " & codeOrEmpty(detail.sha512) &
    ", sha1: " & codeOrEmpty(detail.sha1) &
    ", installMethod: " & codeOrEmpty(detail.installMethod) &
    ", extractPath: " & codeOrEmpty(detail.extractPath) &
    ", extraExecutables: " & codeListLiteral(detail.extraExecutables) &
    ", installerArgs: " & codeListLiteral(detail.installerArgs) &
    ", pacmanPackages: " & codeListLiteral(detail.pacmanPackages) &
    ", bootstrapArgv: " & codeListLiteral(detail.bootstrapArgv) &
    ", env: " & codeListLiteral(detail.env) &
    ", nested7z: " & $detail.nested7z &
    ", msiAdminInstall: " & $detail.msiAdminInstall &
    ", preInstall: " & codeListLiteral(detail.preInstall) &
    ", preInstallUnrecognized: " &
      codeListLiteral(detail.preInstallUnrecognized) &
    ", launcherEmit: " & codeListLiteral(detail.launcherEmit) &
    ", cpuLevel: " & codeOrEmpty(detail.cpuLevel) &
    ", cpuFeatures: " & codeOrEmpty(detail.cpuFeatures) &
    ", appBundle: " & codeOrEmpty(detail.appBundle) &
    ", bundleId: " & codeOrEmpty(detail.bundleId) &
    ", teamId: " & codeOrEmpty(detail.teamId) &
    ", installerApp: " & codeOrEmpty(detail.installerApp) &
    ", elfInterpreter: " & codeOrEmpty(detail.elfInterpreter) &
    ", elfRunpath: " & codeListLiteral(detail.elfRunpath) &
    ", elfPatchDirs: " & codeListLiteral(detail.elfPatchDirs) &
    ", gccLinkSpecs: " & codeOrEmpty(detail.gccLinkSpecs) &
    ", gccSpecDefaults: " & codeListLiteral(detail.gccSpecDefaults) &
    ", elfRuntimePackage: " & codeOrEmpty(detail.elfRuntimePackage) &
    ", executableExtraAliases: " &
      codeListLiteral(detail.executableExtraAliases) & ")"

proc gemBuildArgsLiteral(items: openArray[(string, seq[string])]): string =
  ## ``@[(<gem>, @[<arg>, ...]), ...]``, typed so an empty list still
  ## matches ``TarballProvisioningDef.gemBuildArgs``.
  if items.len == 0:
    return "newSeq[(string, seq[string])]()"
  result = "@["
  for i, item in items:
    if i > 0:
      result.add(", ")
    result.add("(" & item[0] & ", " & codeListLiteral(item[1]) & ")")
  result.add("]")

proc tarballProvisioningLiteral(provisioning: TarballProvisioningDef): string =
  ## The ``TarballProvisioningDef(...)`` literal for a macro-time record.
  ## ONE emitter for both routes a tarball realization takes — an in-package
  ## ``provisioning:`` block (``packageLiteral``) and a ``provisioningFor``
  ## contribution (``provisioningContributionLiteral``): they are the same
  ## declaration, and two emitters had to be kept in step by hand.
  result = "TarballProvisioningDef(url: " & codeOrEmpty(provisioning.url) &
    ", mirrors: " & codeListLiteral(provisioning.mirrors) &
    ", prunePaths: " & codeListLiteral(provisioning.prunePaths) &
    ", sha256: " & codeOrEmpty(provisioning.sha256) &
    ", detail: " & tarballArchiveDetailLiteral(provisioning.detail) &
    ", executableAlias: " & codeOrEmpty(provisioning.executableAlias) &
    ", nonRedistributable: " & $provisioning.nonRedistributable &
    ", launcher: " & codeOrEmpty(provisioning.launcher) &
    ", closureManifest: " & codeOrEmpty(provisioning.closureManifest) &
    ", gemClosure: " & codeOrEmpty(provisioning.gemClosure) &
    ", gemBuildUses: " & codeListLiteral(provisioning.gemBuildUses) &
    ", gemBuildArgs: " & gemBuildArgsLiteral(provisioning.gemBuildArgs) &
    ", gemSubstitutions: " & codeListLiteral(provisioning.gemSubstitutions) &
    ", archiveType: " & codeOrEmpty(provisioning.archiveType) &
    ", executablePath: " & codeOrEmpty(provisioning.executablePath) &
    ", stripComponents: " & $provisioning.stripComponents &
    ", packageId: " & codeOrEmpty(provisioning.packageId) &
    ", lockIdentity: " & codeOrEmpty(provisioning.lockIdentity) &
    ", cpu: " & codeOrEmpty(provisioning.cpu) &
    ", os: " & codeOrEmpty(provisioning.os) &
    ", sourceFile: " & escForCode(provisioning.sourceFile) &
    ", sourceLine: " & $provisioning.sourceLine & ")"

proc packageLiteral(pkg: PackageDef): string =
  result = "PackageDef(packageName: " & escForCode(pkg.packageName) &
    ", lockFile: " & escForCode(pkg.lockFile) &
    ", defaultToolProvisioning: " & escForCode(pkg.defaultToolProvisioning) &
    # PMC-1: declared availability. A package that wrote no ``platforms:``
    # emits ``platformsDeclared: false`` + ``@[]`` + ``""``, which is the
    # zero value of every field — so the registered record for the ~262
    # existing stdlib entries is unchanged in everything the resolver reads.
    ", platformsDeclared: " & $pkg.platformsDeclared &
    ", platformsMessage: " & escForCode(pkg.platformsMessage) &
    ", declaredPlatforms: @["
  for platformIndex, constraint in pkg.declaredPlatforms:
    if platformIndex > 0:
      result.add(", ")
    result.add("PlatformConstraintDef(cpu: " & escForCode(constraint.cpu) &
      ", os: " & escForCode(constraint.os) &
      ", sourceFile: " & escForCode(constraint.sourceFile) &
      ", sourceLine: " & $constraint.sourceLine & ")")
  result.add("], nixProvisioning: @[")
  for provisioningIndex, provisioning in pkg.nixProvisioning:
    if provisioningIndex > 0:
      result.add(", ")
    # Spliced verbatim — these fields hold emittable SOURCE (see
    # ``parseNixPackageProvisioning``), including ``expressionFile``, which is
    # a macro-resolved value the parser re-quotes before handing it over.
    result.add("NixPackageProvisioningDef(selector: " &
        codeOrEmpty(provisioning.selector) &
      ", executablePath: " & codeOrEmpty(provisioning.executablePath) &
      ", expressionFile: " & codeOrEmpty(provisioning.expressionFile) &
      ", nixpkgsRef: " & codeOrEmpty(provisioning.nixpkgsRef) &
      ", nixpkgsRev: " & codeOrEmpty(provisioning.nixpkgsRev) &
      ", nixpkgsNarHash: " & codeOrEmpty(provisioning.nixpkgsNarHash) &
      ", packageId: " & codeOrEmpty(provisioning.packageId) &
      ", lockIdentity: " & codeOrEmpty(provisioning.lockIdentity) &
      ", version: " & codeOrEmpty(provisioning.version) &
      ", sourceFile: " & escForCode(provisioning.sourceFile) &
      ", sourceLine: " & $provisioning.sourceLine & ")")
  result.add("], tarballProvisioning: @[")
  for provisioningIndex, provisioning in pkg.tarballProvisioning:
    if provisioningIndex > 0:
      result.add(", ")
    # Every string field already holds emittable SOURCE (see
    # ``parseTarballProvisioning``), so ``tarballProvisioningLiteral`` splices
    # it verbatim. Wrapping it in ``escForCode`` is what once turned
    # `sha256 = PinnedSha` into the literal string "PinnedSha".
    result.add(tarballProvisioningLiteral(provisioning))
  result.add("], scoopProvisioning: @[")
  for provisioningIndex, provisioning in pkg.scoopProvisioning:
    if provisioningIndex > 0:
      result.add(", ")
    # Spliced verbatim — see ``parseScoopProvisioning``.
    result.add("ScoopProvisioningDef(bucket: " & codeOrEmpty(provisioning.bucket) &
      ", app: " & codeOrEmpty(provisioning.app) &
      ", version: " & codeOrEmpty(provisioning.version) &
      ", preferredVersion: " & codeOrEmpty(provisioning.preferredVersion) &
      ", manifestChecksum: " & codeOrEmpty(provisioning.manifestChecksum) &
      ", manifestUrl: " & codeOrEmpty(provisioning.manifestUrl) &
      ", executablePath: " & codeOrEmpty(provisioning.executablePath) &
      ", requiresExecutionProfileChecksum: " &
        $provisioning.requiresExecutionProfileChecksum &
      ", packageId: " & codeOrEmpty(provisioning.packageId) &
      ", lockIdentity: " & codeOrEmpty(provisioning.lockIdentity) &
      ", sourceFile: " & escForCode(provisioning.sourceFile) &
      ", sourceLine: " & $provisioning.sourceLine & ")")
  result.add("], environmentPrefixProvisioning: @[")
  for provisioningIndex, provisioning in pkg.environmentPrefixProvisioning:
    if provisioningIndex > 0:
      result.add(", ")
    var libs, hdrs: seq[string]
    for lib in provisioning.libraries: libs.add(escForCode(lib))
    for hdr in provisioning.headers: hdrs.add(escForCode(hdr))
    result.add("EnvironmentPrefixProvisioningDef(variable: " &
      escForCode(provisioning.variable) &
      ", libraries: @[" & libs.join(", ") & "]" &
      ", headers: @[" & hdrs.join(", ") & "]" &
      ", sourceFile: " & escForCode(provisioning.sourceFile) &
      ", sourceLine: " & $provisioning.sourceLine & ")")
  result.add("], usesImportPaths: @[")
  for pathIndex, path in pkg.usesImportPaths:
    if pathIndex > 0:
      result.add(", ")
    result.add(escForCode(path))
  result.add("], pinnedSiblings: @[")
  for pinnedIndex, sibling in pkg.pinnedSiblings:
    if pinnedIndex > 0:
      result.add(", ")
    result.add(escForCode(sibling))
  result.add("], publicSignatureDependencies: @[], vcsHookAdmissions: @[")
  for admissionIndex, admission in pkg.vcsHookAdmissions:
    if admissionIndex > 0:
      result.add(", ")
    result.add("VcsHookAdmissionDef(stage: " & escForCode(admission.stage) &
      ", minSlots: " & $admission.minSlots &
      ", preferredSlots: " & $admission.preferredSlots &
      ", expectMemMiB: " & $admission.expectMemMiB &
      ", lane: " & escForCode(admission.lane) & ")")
  result.add("], sourceFile: " & escForCode(
      pkg.sourceFile) &
    ", sourceLine: " & $pkg.sourceLine &
    ", hasDevEnv: " & $pkg.hasDevEnv &
    ", devEnvBodyHash: " & escForCode(pkg.devEnvBodyHash) &
    # DSL-port M9.R.5a convention bridge: the ``PackageDef.toolUses``
    # slot — read by ``toProjectInterface`` to populate
    # ``ProjectInterface.toolUses`` — is the union of the legacy
    # ``uses:`` / ``buildDeps:`` entries (``pkg.toolUses``) AND the
    # new ``nativeBuildDeps:`` entries (``pkg.nativeBuildDeps``).
    # Without this fold, anything moved into ``nativeBuildDeps:`` by
    # the M9.R.5a recipe sweep would silently drop out of the
    # convention layer's tool-PATH setup (the convention reads only
    # ``projectInterface.toolUses`` for PATH prepending — see the
    # consumers at ``libs/repro_cli_support/src/repro_cli_support.nim``
    # NLF-M8 (Named-Lock-Files, third criterion folded in from NLF-M7) —
    # **the three lists are no longer concatenated here.**
    #
    # M9.R.5a and M9.R.53 widened this slot to the union of ``pkg.toolUses``,
    # ``pkg.nativeBuildDeps`` and ``pkg.runtimeDeps`` so the convention
    # layer's tool-PATH builder would see every declared tool. The need was
    # real; the place was wrong. Merging at SERIALIZATION made a runtime
    # ``PackageDef.toolUses`` hold something different from the macro-time
    # one of the same name, and §4.6 measured the cost: "the platform
    # distinction the recipe expressed is **erased before the solver ever
    # sees it**."
    #
    # The union now has a name — ``PackageDef.allToolUses`` — and every site
    # that wanted it asks for it, in the same order, so nothing downstream
    # sees a different sequence. ``ProjectInterface.toolUses`` in particular
    # is byte-identical: ``repro_interface_artifacts`` takes the union when
    # it builds the interface, which is where the ~14 tool-PATH readers get
    # theirs.
    ", toolUses: " & packageUseSeqLiteral(pkg.toolUses) &
    # DSL-port M9.R.1: emit the two new package-level dep slots.
    # Empty seqs serialize as ``@[]`` so legacy recipes that don't
    # declare either block round-trip byte-identically to their
    # pre-M9.R.1 ``packageLiteral`` output (the field tail is the
    # only change).
    ", nativeBuildDeps: " & packageUseSeqLiteral(pkg.nativeBuildDeps) &
    ", runtimeDeps: " & packageUseSeqLiteral(pkg.runtimeDeps) &
    ", executables: @[")
  for exeIndex, exe in pkg.executables:
    if exeIndex > 0:
      result.add(", ")
    result.add("ExecutableDef(exportName: " & escForCode(exe.exportName) &
      ", binaryName: " & escForCode(exe.binaryName) &
      ", lockFile: " & escForCode(exe.lockFile) &
      ", hasImplicitTargetNameHook: " & $exe.hasImplicitTargetNameHook &
      ", implicitTargetNameHookCallType: " &
        escForCode(exe.implicitTargetNameHookCallType) &
      ", sourceFile: " & escForCode(exe.sourceFile) &
      ", sourceLine: " & $exe.sourceLine & ", commands: @[")
    for cmdIndex, cmd in exe.commands:
      if cmdIndex > 0:
        result.add(", ")
      result.add("CliCommandDef(name: " & escForCode(cmd.name) &
        ", path: @[")
      for pathIndex, segment in cmd.path:
        if pathIndex > 0:
          result.add(", ")
        result.add(escForCode(segment))
      # Reprobuild's extension of the clispec command (``cli_extension``).
      result.add("], ext: ReproCliCommandExt(providerEntrypointId: " &
          escForCode(cmd.ext.providerEntrypointId) &
        ", sourceFile: " & escForCode(cmd.ext.sourceFile) &
        ", sourceLine: " & $cmd.ext.sourceLine &
        ", dependencyPolicy: " & dependencyPolicyCode(cmd.ext.dependencyPolicy) &
        ", nonDeterminism: " & $cmd.ext.nonDeterminism &
        # The tool's declared input-check policy. The typed wrapper takes it
        # at macro time, but the registered ``PackageDef`` is this literal,
        # so leaving it out made every registered command read
        # ``acfpUnstated`` whatever its ``cli:`` block declared.
        ", inputCheckPolicy: " & $cmd.ext.inputCheckPolicy &
        ", nonDeterminismJustification: " &
          escForCode(cmd.ext.nonDeterminismJustification) &
        ", subTools: @[" & escapedCodeList(cmd.ext.subTools) &
        "], envPassthrough: @[" & escapedCodeList(cmd.ext.envPassthrough) &
        "], envPassthroughRefs: @[" &
          escapedCodeList(cmd.ext.envPassthroughRefs) &
        "], removeBeforeRunFlags: @[" &
          escapedCodeList(cmd.ext.removeBeforeRunFlags) &
        "], optionalOutputFlags: @[" & escapedCodeList(cmd.ext.optionalOutputFlags) &
        "], outputFlags: @[")
      for ofIndex, flagName in cmd.ext.outputFlags:
        if ofIndex > 0:
          result.add(", ")
        result.add(escForCode(flagName))
      result.add("], typedOutputs: @[")
      for tdIndex, td in cmd.ext.typedOutputs:
        if tdIndex > 0:
          result.add(", ")
        result.add("TypedOutputDef(fieldName: " & escForCode(td.fieldName) &
          ", types: @[")
        for typeIndex, typeName in td.types:
          if typeIndex > 0:
            result.add(", ")
          result.add(escForCode(typeName))
        result.add("], pathExpr: " & escForCode(td.pathExpr) &
          ", sourceFile: " & escForCode(td.sourceFile) &
          ", sourceLine: " & $td.sourceLine & ")")
      result.add("]), params: @[")
      for paramIndex, param in cmd.params:
        if paramIndex > 0:
          result.add(", ")
        result.add("CliParamDef(name: " & escForCode(param.name) &
          ", nimType: " & escForCode(param.nimType) &
          ", kind: " & $param.kind &
          ", ext: ReproCliParamExt(role: " & $param.ext.role &
            ", sourceFile: " & escForCode(param.ext.sourceFile) &
            ", sourceLine: " & $param.ext.sourceLine & ")" &
          ", format: " & $param.format &
          ", placement: " & $param.placement &
          ", repeated: " & $param.repeated &
          ", position: " & $param.position &
          ", alias: " & escForCode(param.alias) &
          ", required: " & $param.required & ")")
      result.add("])")
    result.add("])")
  result.add("], libraries: @[")
  for libIndex, lib in pkg.libraries:
    if libIndex > 0:
      result.add(", ")
    # ``exportedPath`` was parsed by the body loop but omitted here, so a
    # ``library foo: exportedPath: "…"`` declaration silently lost its value on
    # the way to the emitted literal — the setter appeared to work and produced
    # a LibraryDef whose exportedPath was always "".
    # ``exportedPath`` is inlined VERBATIM rather than escForCode'd: the parser
    # stored the user's expression source, and the outer ``parseStmt``
    # re-parses it in the call-site scope so the compiler evaluates it. A plain
    # ``"custom/dir"`` reprs back to itself, so literals are unaffected; a
    # ``sharedLibDir(plConda)`` survives as a call. Empty means unset — emit a
    # literal empty string rather than nothing, or the constructor breaks.
    let exportedPathCode =
      if lib.exportedPath.len == 0: "\"\"" else: lib.exportedPath
    # §4.2a.2a: literals only (the parser refused anything else), so each
    # path is re-quoted rather than inlined.
    var sourceGitlinksCode = "@["
    for gitlinkIndex, req in lib.sourceGitlinks:
      if gitlinkIndex > 0:
        sourceGitlinksCode.add(", ")
      sourceGitlinksCode.add("GitlinkSourceRequirement(relativePath: " &
        escForCode(req.relativePath) & ")")
    sourceGitlinksCode.add("]")
    if lib.sourceGitlinks.len == 0:
      sourceGitlinksCode = "newSeq[GitlinkSourceRequirement]()"
    result.add("LibraryDef(name: " & escForCode(lib.name) &
      ", kind: " & $lib.kind &
      ", lockFile: " & escForCode(lib.lockFile) &
      ", exportedPath: " & exportedPathCode &
      ", sourceGitlinks: " & sourceGitlinksCode &
      ", sourceFile: " & escForCode(lib.sourceFile) &
      ", sourceLine: " & $lib.sourceLine & ")")
  # Producer-side runtime library declarations. `dir` / `cpu` / `os` hold
  # emittable SOURCE (see the parse arm), so they splice verbatim; the name is
  # a required literal and is quoted here.
  result.add("], runtimeLibraries: @[")
  for rlIndex, rl in pkg.runtimeLibraries:
    if rlIndex > 0:
      result.add(", ")
    result.add("RuntimeLibraryDef(name: " & escForCode(rl.name) &
      ", dir: " & codeOrEmpty(rl.dir) &
      ", cpu: " & codeOrEmpty(rl.cpu) &
      ", os: " & codeOrEmpty(rl.os) &
      ", sourceFile: " & escForCode(rl.sourceFile) &
      ", sourceLine: " & $rl.sourceLine & ")")
  # Recipe-Val M8: emit the package-level multi-output partition list.
  # Empty ``outputs`` serialises as ``@[]`` so legacy single-output
  # recipes round-trip byte-identically to their pre-M8 packageLiteral
  # output.
  result.add("], outputs: @[")
  for outIndex, outDef in pkg.outputs:
    if outIndex > 0:
      result.add(", ")
    result.add("OutputDef(name: " & escForCode(outDef.name) &
      ", actionIds: @[")
    for actIdx, actId in outDef.actionIds:
      if actIdx > 0:
        result.add(", ")
      result.add(escForCode(actId))
    result.add("], paths: @[")
    for pathIdx, pathExpr in outDef.paths:
      if pathIdx > 0:
        result.add(", ")
      result.add(escForCode(pathExpr))
    result.add("], inheritsDefault: " & $outDef.inheritsDefault &
      ", sourceFile: " & escForCode(outDef.sourceFile) &
      ", sourceLine: " & $outDef.sourceLine & ")")
  result.add("])")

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

proc escapeNimIdent(text: string): string =
  ## Backtick-quote a generated identifier that collides with a Nim
  ## keyword (e.g. ``out``, ``type``). Pass-through for ordinary names.
  ## Used in ``toolActionFormal`` / ``interfaceFormal`` and the matching
  ## arg-builder paths so flag declarations like ``flag out is string``
  ## survive code generation; without this they expand into
  ## ``proc c*(pkg: …; out: string = "")`` which fails Nim's keyword
  ## check on the formal parameter name.
  if validGeneratedIdent(text):
    text
  else:
    "`" & text & "`"

proc argBuilder(param: CliParamDef): string =
  let kindCode =
    if param.kind == cpkPositional:
      "cpkPositional"
    else:
      "cpkFlag"
  let helper =
    case param.ext.role
    of carInput:
      if param.nimType.normalize == "seq[string]": "inputArgSeq" else: "inputArg"
    of carOutput:
      if param.nimType.normalize == "seq[string]": "outputArgSeq" else: "outputArg"
    of carOrdinary:
      if param.nimType.normalize == "seq[string]": "cliArgSeq" else: "cliArg"
  let metaArgs = ", " & kindCode & ", " & $param.position & ", " &
    escForCode(param.alias) & ", " & $param.format & ", " &
    $param.placement & ", " & $param.repeated
  # Read-side: backtick-quote the formal so a flag named after a Nim
  # keyword (``out``) still resolves to the formal parameter at the
  # call site instead of triggering a parser error.
  let valueRef = escapeNimIdent(param.name)
  if param.nimType.normalize == "seq[string]":
    helper & "(\"" & param.name & "\", " & valueRef & metaArgs & ")"
  else:
    helper & "(\"" & param.name & "\", " & valueRef & metaArgs & ")"


proc commandProcName(cmdName: string): string =
  if validGeneratedIdent(cmdName):
    return cmdName
  result = "subcmd"
  for ch in cmdName:
    if ch.isAlphaNumeric():
      result.add("_" & $ch)
    else:
      result.add("_" & toHex(ord(ch), 2).toLowerAscii())

proc titleCase(text: string): string =
  ## Typed-Outputs M0: lowercase-with-underscores -> CamelCase. Shared
  ## by ``titleIdent`` (which appends a ``Package`` suffix) and the
  ## per-tool-call ``BuildEdge`` subtype namer in
  ## ``buildEdgeSubtypeName`` (which does not).
  let normalized = selectorModuleName(text)
  var capitalizeNext = true
  for ch in normalized:
    if ch == '_':
      capitalizeNext = true
    elif capitalizeNext:
      result.add(ch.toUpperAscii())
      capitalizeNext = false
    else:
      result.add(ch)

proc titleIdent(text: string): string =
  let normalized = selectorModuleName(text)
  if normalized.len == 0:
    return "Package"
  result = titleCase(text)
  result.add("Package")

proc buildEdgeSubtypeName(exeExportName, cmdName: string): string =
  ## Typed-Outputs M0: per-tool-call ``BuildEdge`` subtype name. The
  ## convention is ``<TitleExportName><TitleCmdName>Edge`` — for
  ## ``executable buildNimUnittest:`` whose call is anonymous (``call:``
  ## or no subcommand) this yields ``BuildNimUnittestEdge``; for
  ## ``executable nim:`` with ``subcmd "c"`` it yields ``NimCEdge``.
  ## Empty ``cmdName`` collapses to just ``<TitleExportName>Edge``.
  result = titleCase(exeExportName)
  if cmdName.len > 0:
    result.add(titleCase(cmdName))
  result.add("Edge")

proc packageValueIdent(text: string): string =
  selectorModuleName(text)

proc commandCallableName(cmdName: string): string =
  if cmdName.len == 0:
    "`()`"
  else:
    commandProcName(cmdName)

proc shouldEmitArgCondition(param: CliParamDef): string =
  let formalRef = escapeNimIdent(param.name)
  if param.required:
    return "true"
  case param.nimType.normalize
  of "bool":
    formalRef
  of "int":
    formalRef & " != 0"
  of "seq[string]":
    formalRef & ".len > 0"
  else:
    formalRef & ".len > 0"

proc toolActionFormal(param: CliParamDef): string =
  result = escapeNimIdent(param.name) & ": " & param.nimType
  if not param.required:
    result.add(" = " & nimDefault(param.nimType))

proc toolActionArgExpr(param: CliParamDef): string =
  argBuilder(param)

proc outputFlagsLiteral(outputFlags: openArray[string]): string =
  ## Named-Targets M1: render the cumulative outputFlags as a Nim
  ## ``@[...]`` literal that the wrapper passes to
  ## ``computeImplicitTargetNames`` at runtime.
  result = "@["
  for i, flagName in outputFlags:
    if i > 0:
      result.add(", ")
    result.add(escForCode(flagName))
  result.add("]")

proc hookCallRecordExpr(callTypeRepr: string;
                        params: openArray[CliParamDef]): string =
  ## Named-Targets M1: build the typed-call-record constructor source
  ## for the implicit-target-name hook. The user wrote
  ## ``implicitTargetName(call: T): string = ...`` and we know ``T``
  ## from ``ExecutableDef.implicitTargetNameHookCallType``. We project
  ## every CLI parameter into a same-named field of ``T``. Nim's type
  ## checker raises if ``T`` is missing a field — the user is on the
  ## hook (pun intended) for keeping their record type in sync with
  ## the CLI flag schema.
  result = callTypeRepr & "("
  for i, param in params:
    if i > 0:
      result.add(", ")
    # Field name in the record matches the CLI flag name; value comes
    # from the wrapper's formal parameter of the same name (backticked
    # if the name collides with a Nim keyword).
    result.add(param.name & ": " & escapeNimIdent(param.name))
  result.add(")")

proc emitTargetNameWiring(packageNameLit: string;
                          outputFlags: openArray[string];
                          params: openArray[CliParamDef];
                          hookProcName: string;
                          hookCallTypeRepr: string;
                          sourceFileLit: string;
                          sourceLineLit: string;
                          indent = "  "): string =
  ## Named-Targets M1: generate the post-``recordToolInvocation``
  ## suffix that
  ##
  ##   * computes implicit names from the call's actual flag values,
  ##   * invokes the per-tool hook when one is registered (replacing
  ##     the canonical first entry),
  ##   * writes the names back onto the engine's edge record, and
  ##   * registers per-name rows in the project-scoped target-export
  ##     table, including the call-site source location so collision
  ##     diagnostics can cite both sides.
  ##
  ## Empty ``outputFlags`` and no hook elide the whole block — the edge
  ## stays anonymous, per spec.
  if outputFlags.len == 0 and hookProcName.len == 0:
    return ""
  let flagsLit = outputFlagsLiteral(outputFlags)
  result.add(indent & "var implicitNames = computeImplicitTargetNames(call, " &
    flagsLit & ")\n")
  if hookProcName.len > 0 and hookCallTypeRepr.len > 0:
    # Hook overrides the canonical (first) name. When no implicit
    # names exist yet (because the call elided every output flag, or
    # because no ``outputs`` statement was declared) we still
    # materialise the hook's return value as the first/only name —
    # the hook's purpose is to give those edges a name.
    let recordCtor = hookCallRecordExpr(hookCallTypeRepr, params)
    result.add(indent & "let hookName = " & hookProcName & "(" & recordCtor &
      ")\n")
    result.add(indent & "if implicitNames.len > 0:\n")
    result.add(indent & "  implicitNames[0] = hookName\n")
    result.add(indent & "else:\n")
    result.add(indent & "  implicitNames.add(hookName)\n")
  result.add(indent & "if implicitNames.len > 0:\n")
  result.add(indent & "  setRegisteredActionTargetNames(result.id, " &
    "implicitNames)\n")
  result.add(indent & "  registerImplicitTargetExports(result.id, " &
    packageNameLit & ", implicitNames, " & sourceFileLit & ", " &
    sourceLineLit & ")\n")

proc typedOutputTypesLiteral(types: openArray[string]): string =
  ## Typed-Outputs M1: render a typed-output's ``types`` field as a
  ## ``@[<type>...]`` string literal for the engine-side payload entry.
  ## Each type identifier is recorded as the source ``.repr`` so
  ## downstream consumers (CLI resolver, ``repro why``, the codetracer
  ## ``repro test`` integration) see the same spelling the user wrote.
  result = "@["
  for i, typeName in types:
    if i > 0:
      result.add(", ")
    result.add(escForCode(typeName))
  result.add("]")

proc emitBuildEdgeSubtypeDecl(subtypeName: string;
                              typedOutputs: openArray[TypedOutputDef];
                              indent = "  "): string =
  ## Typed-Outputs M0/M1: emit the ``type`` declaration for the per-call
  ## ``BuildEdge`` subtype. Shared between the package-block wrapper
  ## (``toolActionWrapperCode``) and ``defineCliInterface``'s emission
  ## path so both surface typed fields with the same shape. The first
  ## ``types`` entry names the static field type; further entries flow
  ## through to the engine-side typed-output payload at call time.
  result.add(indent & subtypeName & "* = object\n")
  result.add(indent & "  action*: BuildActionDef\n")
  for td in typedOutputs:
    let fieldType =
      if td.types.len > 0: td.types[0] else: "BuildActionDef"
    result.add(indent & "  " & escapeNimIdent(td.fieldName) & "*: " &
      fieldType & "\n")

proc emitTypedOutputBindings(typedOutputs: openArray[TypedOutputDef];
                             actionRef: string;
                             indent = "  "): string =
  ## Typed-Outputs M1: emit the per-call path-binding suffix.
  ##
  ##   * Evaluates each ``pathExpr`` in the call-site flag scope. The
  ##     ``pathExpr`` is stored as the ``.repr`` of the source-site
  ##     NimNode (the M0 deviation — see ``TypedOutputDef`` doc); we
  ##     inline it directly into the generated source so the outer
  ##     ``parseStmt`` reparses it for us. This is the M1 "reparse" hook
  ##     the spec mentions.
  ##   * Constructs ``result.<fieldName> = <FieldType>(path: <pathValue>)``
  ##     so framework adapter types like ``NimUnittestBinary`` carry the
  ##     bound path through to UFCS method calls like
  ##     ``edge.testBinary.run(...)``.
  ##   * Appends one ``BuildActionTypedOutput`` row on the engine-side
  ##     ``BuildActionDef`` so the (fieldName, types, path) triple
  ##     survives the payload codec round-trip and downstream consumers
  ##     can identify the output without re-parsing the DSL.
  for td in typedOutputs:
    let fieldType =
      if td.types.len > 0: td.types[0] else: "BuildActionDef"
    let pathLocal = "typedOutputPath_" & td.fieldName
    let typesLit = typedOutputTypesLiteral(td.types)
    # Inline the user's pathExpr source verbatim; ``parseStmt`` of the
    # surrounding wrapper-code string re-parses it in the call-site
    # flag scope. Brace it in a ``block:`` so even a multi-statement
    # path expression compiles to a single rhs (M0's stored repr
    # collapses to one expression for the common cases).
    result.add(indent & "let " & pathLocal & " = " & td.pathExpr & "\n")
    result.add(indent & "result." & escapeNimIdent(td.fieldName) &
      " = " & fieldType & "(path: " & pathLocal & ")\n")
    result.add(indent & "appendRegisteredActionTypedOutput(" & actionRef &
      ".id, " & escForCode(td.fieldName) & ", " & typesLit & ", " &
      pathLocal & ")\n")

proc toolActionWrapperCode(pkg: PackageDef): string =
  let typeName = titleIdent(pkg.packageName)
  let valueName = packageValueIdent(pkg.packageName)
  result = "{.experimental: \"callOperator\".}\n"
  result.add("type\n  " & typeName & "* = object\n")
  result.add("const " & valueName & "* = " & typeName & "()\n")
  # The marker is a uniqueness sentinel that ``usesImportCode`` queries
  # via ``when compiles(<mod>.reprobuildPackageMarker())`` to confirm an
  # imported module is a reprobuild project. Guarded by ``when not
  # declared`` so a single Nim file containing multiple ``package``
  # blocks emits the proc exactly once (the second/third expansion is a
  # no-op). See ``wrapperCode`` and ``defineCliInterfaceCode`` below for
  # the matching guards on the other two emission sites.
  result.add(
    "when not declared(reprobuildPackageMarker):\n" &
    "  proc reprobuildPackageMarker*() = discard\n")
  result.add("proc " & packageMarkerName(pkg.packageName) &
    "*() = discard\n")
  if pkg.executables.len != 1:
    return
  let exe = pkg.executables[0]
  # Typed-Outputs M0: emit a per-tool-call ``BuildEdge`` subtype for
  # every command whose ``typedOutputs`` is non-empty. The subtype has
  # one typed field per ``TypedOutputDef`` (field type = ``types[0]``);
  # the embedded ``action: BuildActionDef`` preserves access to the
  # engine-side edge record so existing call paths
  # (``setRegisteredActionTargetNames(edge.action.id, ...)``,
  # ``combineActionDeps``, etc.) still compose. Commands without typed
  # outputs keep returning ``BuildActionDef`` unchanged so the M0
  # ``outputs <flag>...`` form and every untyped in-tree wrapper
  # (``nim.c``, ``gcc.compile``, ``stylus``) stay binary-compatible.
  var emittedTypeBlock = false
  for cmd in exe.commands:
    if cmd.ext.typedOutputs.len == 0:
      continue
    if not emittedTypeBlock:
      result.add("type\n")
      emittedTypeBlock = true
    let subtypeName = buildEdgeSubtypeName(exe.exportName, cmd.name)
    result.add(emitBuildEdgeSubtypeDecl(subtypeName, cmd.ext.typedOutputs))
  for cmd in exe.commands:
    var formals = @["pkg: " & typeName]
    for param in cmd.params:
      formals.add(toolActionFormal(param))
    formals.add("actionId = \"\"")
    formals.add("deps: openArray[string] = []")
    formals.add("after: openArray[BuildActionDef] = []")
    formals.add("extraInputs: openArray[string] = []")
    formals.add("extraOutputs: openArray[string] = []")
    formals.add("extraEnv: openArray[(string, string)] = []")
    formals.add("depfile = \"\"")
    formals.add("cacheable = true")
    # Caching-Architecture D2: the tool's declared input-check policy is the
    # DEFAULT of the formal, so a call site that states none takes it and
    # one that states a policy (``timestamp`` included) keeps its own.
    formals.add("actionCachePolicy = " &
      inputCheckPolicyCode(cmd.ext.inputCheckPolicy))
    formals.add("commandStatsId = \"\"")
    formals.add("dependencyPolicy = " &
      dependencyPolicyCode(cmd.ext.dependencyPolicy))
    let typedReturn = cmd.ext.typedOutputs.len > 0
    let returnType =
      if typedReturn: buildEdgeSubtypeName(exe.exportName, cmd.name)
      else: "BuildActionDef"
    # ``actionRef`` reads through to the engine-side ``BuildActionDef``
    # record regardless of which return shape we picked, so the M1
    # target-name wiring below stays branch-free.
    let actionRef =
      if typedReturn: "result.action" else: "result"
    result.add("proc " & commandCallableName(cmd.name) & "*( " &
      formals.join("; ") & "): " & returnType & " {.discardable.} =\n")
    result.add("  discard pkg\n")
    result.add("  var cliArgs: seq[PublicCliArg] = @[]\n")
    for param in cmd.params:
      result.add("  if " & shouldEmitArgCondition(param) & ":\n")
      result.add("    cliArgs.add(" & toolActionArgExpr(param) & ")\n")
    result.add("  let call = publicCliCall(" & escForCode(pkg.packageName) &
      ", " & escForCode(exe.binaryName) & ", " & escForCode(cmd.name) &
      ", " & escForCode(cmd.ext.providerEntrypointId) & ", cliArgs)\n")
    result.add("  let selectedActionId = if actionId.len > 0: actionId " &
      "else: defaultToolActionId(call)\n")
    result.add("  " & actionRef &
      " = recordToolInvocation(selectedActionId, call, " &
      "deps = combineActionDeps(deps, after), extraInputs = extraInputs, " &
      "extraOutputs = extraOutputs, depfile = depfile, cacheable = cacheable, " &
      "commandStatsId = commandStatsId, actionCachePolicy = actionCachePolicy, " &
      "extraEnv = extraEnv, " &
      # Windows-Build-Correctness M6 — the tool's entropy blessing is
      # SPLICED AS A LITERAL, not exposed as a formal parameter, and the
      # two reasons are opposite failures of the same field:
      #
      #   * A formal could be OVERRIDDEN at a call site, which would make
      #     the blessing an edge property. The whole point of the design is
      #     that a recipe cannot vouch for a tool it merely calls.
      #   * A formal could be DROPPED by a hand-written alias. That is not
      #     hypothetical: ``nim.c`` takes ``dependencyPolicy`` and hands
      #     ``compileDependencyPolicy`` a freshly constructed value, so the
      #     policy the ``cli:`` block declares never reaches a ``nim.c``
      #     edge at all. A blessing that vanished the same way would fail
      #     OPEN in the worst place — the one tool this milestone blesses.
      #
      # Spliced, it survives both: every wrapper call carries it and no
      # caller can name it.
      "nonDeterminism = " & $cmd.ext.nonDeterminism & ", " &
      "nonDeterminismJustification = " &
        escForCode(cmd.ext.nonDeterminismJustification) & ", " &
      "dependencyPolicy = dependencyPolicy)\n")
    if cmd.ext.subTools.len > 0:
      result.add("  appendRegisteredActionSubToolRefs(" & actionRef &
        ".id, [" & escapedCodeList(cmd.ext.subTools) & "])\n")
    # The tool's environment passthrough (``envPassthrough`` in its ``cli:``
    # block): every edge this wrapper records passes the names through by
    # name, and no formal lets a call site drop or replace them.
    result.add(envPassthroughCode(actionRef,
      exe.exportName & "." & (if cmd.name.len > 0: cmd.name else: "call"),
      cmd.ext.envPassthrough, cmd.ext.envPassthroughRefs))
    result.add(scratchEnvCode(actionRef, cmd.ext.scratchEnv))
    if cmd.ext.removeBeforeRunFlags.len > 0:
      result.add("  appendRegisteredActionRemoveBeforeRun(" & actionRef &
        ".id, call, [" & escapedCodeList(cmd.ext.removeBeforeRunFlags) & "])\n")
    if cmd.ext.optionalOutputFlags.len > 0:
      result.add("  markRegisteredActionOptionalOutputs(" & actionRef &
        ", call, [" & escapedCodeList(cmd.ext.optionalOutputFlags) & "])\n")
    # Typed-Outputs M1: bind each typed-output field by evaluating its
    # ``pathExpr`` in the call-site flag scope. The shared
    # ``emitTypedOutputBindings`` helper handles both the typed-handle
    # field assignment (``result.<field> = <FieldType>(path: ...)``)
    # and the engine-side ``BuildActionTypedOutput`` append so the
    # (fieldName, types, path) triple round-trips through the payload
    # codec to downstream consumers.
    if typedReturn:
      result.add(emitTypedOutputBindings(cmd.ext.typedOutputs, actionRef))
    # Named-Targets M1: append the implicit-target-name wiring suffix.
    # The wrapper proc returns either ``BuildActionDef`` directly (no
    # typed outputs) or a ``BuildEdge`` subtype with an embedded
    # ``action: BuildActionDef`` field, so ``actionRef`` resolves to
    # the same engine-side edge record both ways.
    let hookProc =
      if exe.hasImplicitTargetNameHook and
          exe.implicitTargetNameHookCallType.len > 0:
        "implicitTargetNameFor" & titleIdent(exe.exportName)
      else:
        ""
    let wiringIndent = "  "
    # The M1 wiring code template references ``result.id`` directly;
    # when the return type is the typed subtype we need ``result.action.id``.
    # Generate the wiring as a small inline block parameterised by
    # ``actionRef``.
    if cmd.ext.outputFlags.len > 0 or hookProc.len > 0:
      let flagsLit = outputFlagsLiteral(cmd.ext.outputFlags)
      result.add(wiringIndent &
        "var implicitNames = computeImplicitTargetNames(call, " &
        flagsLit & ")\n")
      if hookProc.len > 0 and exe.implicitTargetNameHookCallType.len > 0:
        let recordCtor = hookCallRecordExpr(
          exe.implicitTargetNameHookCallType, cmd.params)
        result.add(wiringIndent & "let hookName = " & hookProc & "(" &
          recordCtor & ")\n")
        result.add(wiringIndent & "if implicitNames.len > 0:\n")
        result.add(wiringIndent & "  implicitNames[0] = hookName\n")
        result.add(wiringIndent & "else:\n")
        result.add(wiringIndent & "  implicitNames.add(hookName)\n")
      result.add(wiringIndent & "if implicitNames.len > 0:\n")
      result.add(wiringIndent & "  setRegisteredActionTargetNames(" &
        actionRef & ".id, implicitNames)\n")
      result.add(wiringIndent & "  registerImplicitTargetExports(" &
        actionRef & ".id, " & escForCode(pkg.packageName) &
        ", implicitNames, " & escForCode(cmd.ext.sourceFile) & ", " &
        $cmd.ext.sourceLine & ")\n")

proc wrapperCode(pkg: PackageDef; recordActions = false): string =
  if recordActions:
    return toolActionWrapperCode(pkg)
  let typeName = titleIdent(pkg.packageName)
  let exeTypeName = typeName & "Executable"
  let valueName = packageValueIdent(pkg.packageName)
  var prefix = ""
  block:
    var hasCallCommand = false
    for exe in pkg.executables:
      for cmd in exe.commands:
        if cmd.name.len == 0:
          hasCallCommand = true
    if hasCallCommand:
      prefix = "{.experimental: \"callOperator\".}\n"
  result = prefix & "type\n  " & typeName & "* = object\n" &
    "  " & exeTypeName & "* = object\n" &
    "    value*: SelectedExecutable\n" &
    "const " & valueName & "* = " & typeName & "()\n" &
    # Marker is a uniqueness sentinel queried via ``when compiles(...)``
    # by ``usesImportCode``; guarded so multiple ``package`` blocks in
    # the same Nim file don't redeclare the proc (see
    # ``toolActionWrapperCode`` for the matching guard).
    "when not declared(reprobuildPackageMarker):\n" &
    "  proc reprobuildPackageMarker*() = discard\n" &
    "proc " & packageMarkerName(pkg.packageName) & "*() = discard\n" &
    "proc executable*(pkg: " & typeName & "; name: string): " &
      exeTypeName & " =\n" &
    "  discard pkg\n" &
    "  " & exeTypeName & "(value: selectedExecutable(" &
      escForCode(pkg.packageName) & ", name))\n"
  var selectedCommands: seq[string] = @[]
  for exe in pkg.executables:
    for cmd in exe.commands:
      var params: seq[string] = @["exe: " & exeTypeName]
      var argCalls: seq[string] = @[]
      let procName = commandProcName(cmd.name)
      var signature = procName & "|" & cmd.name
      for param in cmd.params:
        var spec = escapeNimIdent(param.name) & ": " & param.nimType
        if not param.required:
          spec.add(" = " & nimDefault(param.nimType))
        params.add(spec)
        signature.add("|" & spec)
        argCalls.add(argBuilder(param))
      if selectedCommands.find(signature) >= 0:
        continue
      selectedCommands.add(signature)
      result.add("proc " & commandCallableName(cmd.name) & "*( " &
        params.join("; ") &
        "): PublicCliCall =\n")
      result.add("  publicCliCall(exe.value.packageName, " &
        "exe.value.executableName, " & escForCode(cmd.name) &
        ", exe.value.packageName & \".\" & exe.value.executableName & \".\" & " &
        escForCode(cmd.name) & ", @[" & argCalls.join(", ") & "])\n")
  if pkg.executables.len == 1:
    let exe = pkg.executables[0]
    for cmd in exe.commands:
      var params: seq[string] = @["pkg: " & typeName]
      var argCalls: seq[string] = @[]
      for param in cmd.params:
        var spec = escapeNimIdent(param.name) & ": " & param.nimType
        if not param.required:
          spec.add(" = " & nimDefault(param.nimType))
        params.add(spec)
        argCalls.add(argBuilder(param))
      result.add("proc " & commandCallableName(cmd.name) & "*( " &
        params.join("; ") &
        "): PublicCliCall =\n")
      result.add("  discard pkg\n")
      result.add("  publicCliCall(" & escForCode(pkg.packageName) & ", " &
        escForCode(exe.binaryName) & ", " & escForCode(cmd.name) & ", " &
        escForCode(cmd.ext.providerEntrypointId) & ", @[" & argCalls.join(", ") &
        "])\n")
      let directParams =
        if params.len > 1:
          params[1 .. ^1].join("; ")
        else:
          ""
      if cmd.name.len > 0:
        result.add("proc " & commandCallableName(cmd.name) & "*(" & directParams &
          "): PublicCliCall =\n")
        result.add("  publicCliCall(" & escForCode(pkg.packageName) & ", " &
          escForCode(exe.binaryName) & ", " & escForCode(cmd.name) & ", " &
          escForCode(cmd.ext.providerEntrypointId) & ", @[" & argCalls.join(", ") &
          "])\n")

var declaredRootRecipeOfThisCompile {.compileTime.} = ""
  ## The recipe this compile is FOR, when its main module is not that recipe
  ## (the interface-extraction runner imports the recipe it extracts). Set by
  ## ``declareRootRecipeOfThisCompile``; empty means the main module itself.

proc declareRootRecipeOfThisCompile*(recipePath: string) {.compileTime.} =
  ## Name the recipe a generated main module compiles for, BEFORE it imports
  ## that recipe, so a ``uses:`` back-edge reached through a sibling resolves
  ## to it (`workspaceProducerLocation`). A runner that imports a recipe calls
  ## this in a ``static:`` block ahead of the import.
  declaredRootRecipeOfThisCompile = recipePath

proc rootRecipeOfThisCompile(): string {.compileTime.} =
  ## The recipe whose compile this is: the declared one, else the main module.
  if declaredRootRecipeOfThisCompile.len > 0:
    declaredRootRecipeOfThisCompile
  else:
    querySetting(projectFull)

proc isBundledStdlibSelector*(selector: string): bool
  ## Forward declaration; defined with ``BundledStdlibSelectors`` below.

var packageDeclarationFiles {.compileTime.}: Table[string, seq[string]]
  ## Every file a ``package`` block of this compile was declared in, by the
  ## package's identifier key (``packageIdentifierKey``): ``foo-bar`` and
  ## ``fooBar`` are one package to the compiler, so they are one key here.
  ## Filled by ``recordPackageDeclarationFile`` as each ``package`` macro
  ## expands; a module a recipe imports expands before the recipe's own
  ## ``package`` block, so its declarations are here when that block's
  ## ``uses:`` are resolved.

proc isOwnProjectFile(file, consumerSourceFile: string): bool {.compileTime.}
  ## Forward declaration; see the definition below.

var siblingResolvedSelectors {.compileTime.}:
    Table[string, seq[tuple[consumer, module: string]]]
  ## Every selector this compile has already resolved to a workspace sibling,
  ## by its identifier key: the consumer file that named it and the sibling
  ## module taken. Read by ``recordPackageDeclarationFile``.

proc recordPackageDeclarationFile(packageName, file: string) {.compileTime.} =
  ## Note that ``packageName`` is declared in ``file`` (absolute, as
  ## ``lineInfoObj`` reports it). See ``ownProjectDeclaresPackage``.
  ##
  ## A declaration that arrives AFTER this compile already resolved the same
  ## name to a workspace sibling for a recipe of the same project is refused:
  ## the earlier ``uses:`` took the sibling while the project declares the
  ## package itself, so one name would mean two things in one compile (and
  ## the lock fold, told the name is the project's own, would leave out the
  ## sibling the earlier block imported). The declaration has to come first:
  ## a module imported above the ``package`` block that names it.
  if packageName.len == 0 or file.len == 0:
    return
  let key = packageIdentifierKey(packageName)
  for (consumer, module) in siblingResolvedSelectors.getOrDefault(key):
    if isOwnProjectFile(file, consumer):
      error("package \"" & packageName & "\" is declared in " & file &
        " after `uses: \"" & packageName & "\"` in " & consumer &
        " was already resolved to the workspace sibling " & module &
        ".nim; declare the package before the block that uses it (import " &
        "its module above that `package` block)")
  var files = packageDeclarationFiles.getOrDefault(key)
  let normalized = normalizedPath(file)
  if normalized notin files:
    files.add(normalized)
    packageDeclarationFiles[key] = files

proc isOwnProjectFile(file, consumerSourceFile: string): bool {.compileTime.} =
  ## Whether ``file`` belongs to the project whose recipe is
  ## ``consumerSourceFile``: it IS that recipe, or it is a module of the same
  ## git checkout that is not another project's recipe (``repro.nim`` /
  ## ``reprobuild.nim`` elsewhere in the checkout is a project of its own,
  ## such as a fixture or a packaging sub-project). Outside a git checkout,
  ## the project is the recipe's directory and everything below it.
  let fileAbs = normalizedPath(file)
  let consumerAbs = normalizedPath(consumerSourceFile)
  if cmpPaths(fileAbs, consumerAbs) == 0:
    return true
  if extractFilename(fileAbs) in ["repro.nim", "reprobuild.nim"]:
    return false
  let consumerDir = consumerAbs.parentDir
  let consumerTop = checkoutTopOf(consumerDir)
  if consumerTop.len > 0:
    return cmpPaths(checkoutTopOf(fileAbs.parentDir), consumerTop) == 0
  fileAbs.startsWith(consumerDir & "/") or
    fileAbs.startsWith(consumerDir & "\\")

proc ownProjectDeclaresPackage(selector,
    consumerSourceFile: string): bool {.compileTime.} =
  ## Whether the project of ``consumerSourceFile`` itself declares the package
  ## a ``uses:`` selector names: a ``package <selector>:`` block in its own
  ## recipe or in a module of its own that the recipe imports
  ## (a ``foo_tools.nim`` beside the recipe declares ``package foo:`` for
  ## the recipe's ``uses: "foo"``).
  ##
  ## Such a selector is resolved: the package is the one the consumer
  ## declared, and its provisioning is already registered by the module that
  ## declared it. It is never looked up again as a workspace sibling or in the
  ## catalog, so a registered repository that happens to share the name (the
  ## upstream source repository of the tool ``foo``, registered as
  ## ``repos/foo.toml``) never
  ## shadows it. Before this order, such a repository -- registered but not
  ## checked out -- was taken for the package, and the lock writer refused
  ## the consumer for a missing develop-set sibling it never depended on.
  if selector.len == 0 or consumerSourceFile.len == 0:
    return false
  let key = packageIdentifierKey(selector)
  if key.len == 0:
    return false
  for file in packageDeclarationFiles.getOrDefault(key):
    if isOwnProjectFile(file, consumerSourceFile):
      return true
  false

var currentPackageToolProvisioning {.compileTime.} = ""
  ## The resolved ``defaultToolProvisioning`` of the ``package`` block being
  ## expanded (``packageImpl`` sets it before any ``uses:`` entry is
  ## resolved). It decides whether a namesake sibling can stand for a tool
  ## (``findWorkspaceProducerLocation``), and it is part of the key every
  ## resolution is kept under.

proc refuseAmbiguousOwnDeclaration(selector,
    consumerSourceFile: string) {.compileTime.} =
  ## A package the consumer's own project declares, while the workspace
  ## sibling of that name declares the same package in its recipe: two
  ## declarations of one package and nothing that says which is meant. The
  ## compile is refused naming both, never resolved in silence either way.
  if isBundledStdlibSelector(selector) or
      not ownProjectDeclaresPackage(selector, consumerSourceFile):
    return
  let namesake = nearestWorkspaceSibling(consumerSourceFile.parentDir,
    selector)
  if namesake.dir.len == 0:
    return
  for base in ["repro.nim", "reprobuild.nim"]:
    let candidate = namesake.dir / base
    if fileExists(candidate) and
        recipeSourceDeclaresPackage(readFile(candidate), selector):
      var own: seq[string] = @[]
      for file in packageDeclarationFiles.getOrDefault(
          packageIdentifierKey(selector)):
        if isOwnProjectFile(file, consumerSourceFile):
          own.add(file)
      error("`uses: \"" & selector & "\"` in " & consumerSourceFile &
        " is ambiguous: package \"" & selector & "\" is declared by " &
        "this project (" & own.join(", ") & ") and by the workspace " &
        "sibling " & candidate & ". Rename one of the two packages, or " &
        "drop this project's declaration to use the sibling's")

proc recipeSourceExportsSource(source: string): bool {.compileTime.} =
  ## Whether a recipe's text declares something a consumer can only take from
  ## its source tree: a ``library``, a resource (``resourceType`` /
  ## ``resourceModule``), a ``service`` or an ``activity`` -- the surfaces the
  ## engine counts for the same question (``SiblingSourceSurface``). Read
  ## textually: a line whose first word is one of them. A doubtful reading
  ## answers yes, which keeps the sibling.
  for raw in source.splitLines():
    let line = raw.strip(trailing = false)
    for word in ["library", "resourceType", "resourceModule", "service",
                 "activity"]:
      if line.startsWith(word) and (line.len == word.len or
          line[word.len] in {' ', '\t', '"', ':', '('}):
        return true
  false

proc findWorkspaceProducerLocation(selector, consumerSourceFile,
    rootRecipe: string): tuple[workspaceRoot, modulePath: string] =
  ## Cross-Repo-Source-Consumption SC-9 — compile-time discovery of a
  ## workspace/sibling PROJECT's ``repro.nim`` for a ``uses:`` selector that
  ## names a workspace producer, so ``usesImportCode`` can IMPORT that
  ## producer's exported ``executable … cli:`` schema module and the consumer
  ## can name it as a typed ``producer.tool(args)`` call (§9.2, §9.3).
  ##
  ## Resolves the selector as the workspace sibling ``nearestWorkspaceSibling``
  ## finds from the CONSUMER's source directory (the rule the runtime
  ## ``findSiblingProjectFile`` uses too) and takes its ``repro.nim`` (or
  ## ``reprobuild.nim``). Anchoring on ``consumerSourceFile`` (the consumer's
  ## own source path, available at macro expansion via ``lineInfoObj``) makes
  ## the discovery hermetic and MODE-AGNOSTIC: it runs at consumer macro
  ## expansion regardless of how the producer artifact is later materialized
  ## (develop / lock-pinned), exactly as §9.2 requires.
  ##
  ## Returns the producer ``repro.nim`` module path WITHOUT its ``.nim``
  ## extension (Nim's ``import "<path>"`` form), or the empty string when the
  ## selector names no on-disk workspace sibling. Empty for an unsafe spelling
  ## (a selector carrying a path separator / dot / colon is not a bare
  ## workspace project name — the caller keeps its existing branch).
  ##
  ## ``workspaceRoot`` is the ANCESTOR the producer was found under — the
  ## directory that holds the consumer's and the producer's projects as
  ## siblings. It is returned because it is the only defensible anchor for
  ## anything cached PER PRODUCER: the cache is shared by every consumer that
  ## resolves this selector, and those are exactly the consumers whose walk
  ## lands on this ancestor. Deriving it independently (say, two levels up
  ## from the consumer source) would agree only for a consumer whose recipe
  ## sits directly in its project root, and would silently split the cache for
  ## a consumer whose ``uses:`` lives in a submodule.
  if selector.len == 0 or consumerSourceFile.len == 0:
    return
  # A dot is refused on top of the sibling-name rule: in a ``uses:`` selector
  # it is not part of a bare workspace project name.
  if '.' in selector:
    return
  # A package the consumer's own project declares is resolved before any
  # workspace sibling is looked for (``ownProjectDeclaresPackage``): a
  # directory of that name is a namesake, not its producer -- unless its
  # recipe declares the same package, which is a true ambiguity: two
  # declarations of one package, and nothing says which is meant. It is
  # refused naming both, never resolved silently either way.
  if not isBundledStdlibSelector(selector) and
      ownProjectDeclaresPackage(selector, consumerSourceFile):
    refuseAmbiguousOwnDeclaration(selector, consumerSourceFile)
    return
  # The search is ``nearestWorkspaceSibling`` (``repro_core/
  # workspace_siblings``), the one rule a recipe's package declarations
  # (``uses: "<name>"``, whose root and ``src`` go on the compile path) and
  # the command line's ``<pkg>:<target>`` selector also use: the direct
  # sibling ``../<selector>`` -- the convention the SC-9/RP5a/TI2 reference
  # tests rely on -- else the same name beside a farther ancestor, so a DEEP
  # consumer (an ``infra/tests/rp5c2/recipe.nim`` several directories below
  # the workspace root, the RP5c2 shape) binds a producer checked out at the
  # workspace root. The nearest directory of that name is the producer; one
  # without a project file is not walked past to a farther checkout.
  let sibling = nearestWorkspaceSibling(consumerSourceFile.parentDir, selector)
  if sibling.dir.len == 0:
    return
  # A ``uses:`` back-edge to the recipe this compile is for. Found from a
  # sibling's directory, the name can land on ANOTHER checkout of the root's
  # repository (the shared main checkout beside the sibling, while the root
  # is a linked worktree): importing that recipe would compile revision Y's
  # package declarations and ranges into revision X's provider, and its solve
  # would take Y's constraints. The back-edge resolves to the root recipe itself, exactly as it does when the
  # directory beside the sibling IS the root. The engine's lock fold applies
  # the same rule (`isAnotherCheckoutOf`).
  if rootRecipe.len > 0 and rootRecipe.endsWith(".nim") and
      isAnotherCheckoutOf(sibling.dir, rootRecipe.parentDir):
    result.modulePath =
      rootRecipe[0 ..< rootRecipe.len - ".nim".len].replace('\\', '/')
    result.workspaceRoot = sibling.workspaceRoot
    return
  for base in ["repro.nim", "reprobuild.nim"]:
    let candidate = sibling.dir / base
    if fileExists(candidate):
      # A NAMESAKE yields to the catalog: a sibling whose recipe declares no
      # package of the selector's name (``packages/source/libffi`` declares
      # ``libffiSource``; a workspace-wide recipe checked out under a tool's
      # name declares some other package) is not that package, so when the catalog
      # defines it, the catalog's interface is the one taken. A sibling that
      # does declare it is the develop checkout of the very package and stays
      # ahead of the catalog.
      # The catalog is asked first: it is a few file probes, while reading
      # the sibling's recipe costs VM iterations in proportion to its size,
      # and the expansion that asks runs under a fixed loop budget
      # (``workspaceProducerLocation``). Only a name the catalog defines is
      # ever scanned.
      if reprobuildPackagesInterfaceModule(selector,
            consumerSourceFile).len > 0 and
          not recipeSourceDeclaresPackage(readFile(candidate), selector):
        return
      # A PATH-provisioned tool's namesake is not its producer either: a
      # consumer that takes its tools from PATH names the tool, and a
      # checkout merely called like it (some other project kept under the
      # tool's name, declaring a package of its own) that
      # declares no package of that name and exports nothing a consumer can
      # only take from source supplies nothing to it. The engine's lock fold
      # applies the same rule (``pathToolNamesake``); importing the recipe
      # here put its own ranges into the consumer's solve all the same.
      # Exactly "path", as the engine's fold compares it. The rule is per
      # ``package`` block while the fold's record is per recipe: a recipe
      # whose blocks differ in provisioning has the sibling left out for all
      # of them once one block leaves it out.
      if currentPackageToolProvisioning == "path":
        let source = readFile(candidate)
        if not recipeSourceDeclaresPackage(source, selector) and
            not recipeSourceExportsSource(source):
          return
      # Return the extension-stripped path so the emitted
      # ``import "<path>" as <alias>`` resolves the module by file path.
      result.modulePath =
        candidate[0 ..< candidate.len - ".nim".len].replace('\\', '/')
      result.workspaceRoot = sibling.workspaceRoot
      return

var workspaceProducerLocations {.compileTime.}:
    Table[string, tuple[workspaceRoot, modulePath: string]]
  ## Every answer `workspaceProducerLocation` has given in this compile, by
  ## the recipe the compile is for, the selector and the consumer file.

proc workspaceProducerLocation(selector, consumerSourceFile: string):
    tuple[workspaceRoot, modulePath: string] =
  ## `findWorkspaceProducerLocation` for the recipe this compile is for,
  ## answered once per compile for each selector and consumer file.
  ##
  ## Every `uses:` (and `nativeBuildDeps:`) entry of a recipe is asked about
  ## by several parts of the DSL: the import emission, the resource-producer
  ## detection, the engine-skew check and the sibling-dependency record. All
  ## of them run inside the recipe's one `package` expansion, which the Nim
  ## VM runs under a fixed loop budget (`--maxLoopIterationsVM`, 10 million
  ## by default). Each answer walks the ancestors for the sibling, and for a
  ## sibling compares the two checkouts (`isAnotherCheckoutOf`, which reads
  ## both repositories' git configs). Repeating that for every asker made
  ## codetracer's recipe (about 130 entries, 35 of them workspace siblings)
  ## exceed the budget. The answer depends only on the three key parts and on
  ## the directories and files of the workspace, which a compile does not
  ## change, so the first answer is kept.
  let rootRecipe = rootRecipeOfThisCompile()
  let key = rootRecipe & "\0" & selector & "\0" & consumerSourceFile &
    "\0" & currentPackageToolProvisioning
  if key in workspaceProducerLocations:
    return workspaceProducerLocations[key]
  result = findWorkspaceProducerLocation(selector, consumerSourceFile,
    rootRecipe)
  workspaceProducerLocations[key] = result
  if result.modulePath.len > 0 and not isBundledStdlibSelector(selector):
    let selectorKey = packageIdentifierKey(selector)
    var resolved = siblingResolvedSelectors.getOrDefault(selectorKey)
    resolved.add((consumerSourceFile, result.modulePath))
    siblingResolvedSelectors[selectorKey] = resolved

proc workspaceProducerModule(selector, consumerSourceFile: string): string =
  ## The producer module path alone. See `workspaceProducerLocation`.
  workspaceProducerLocation(selector, consumerSourceFile).modulePath


# `reprobuildPackagesInterfaceModule` and the moved-package diagnostic live in
# `repro_project_dsl/reprobuild_packages_catalog`, imported by
# `repro_project_dsl.nim` so the tool resolver can share the remedy text.

proc catalogInterfaceModuleOfThisCompile(selector,
    consumerSourceFile: string): string =
  ## The catalog interface module for ``selector``, resolved while a
  ## ``package`` block expands. One compile resolves every external catalog
  ## interface from ONE catalog: a lookup that would take one from a second
  ## catalog stops the compile with the error naming both
  ## (`reprobuildPackagesInterfaceModuleInCompile`).
  let found = reprobuildPackagesInterfaceModuleInCompile(selector,
    consumerSourceFile)
  if found.conflict.len > 0:
    error(found.conflict)
  found.module

type
  ProducerResourceModuleDecl* = object
    ## TI2 — a producer's ``resourceModule "<path>": path "<dir>" …`` surface
    ## declaration, parsed from its ``repro.nim`` TEXTUALLY (no import). Empty
    ## ``resourceModule`` means the producer declares no separate resource module
    ## (either an inline ``resourceType`` producer, or a non-resource producer).
    resourceModule*: string        ## absolute path to the declared module, or ""
    extraPaths*: seq[string]       ## absolute extra ``--path`` roots

proc parseResourceModuleDecl*(reproSource, projectRoot: string):
    ProducerResourceModuleDecl =
  ## Parse a producer ``repro.nim``'s ``resourceModule`` surface entry
  ## (macros_b's ``resourceModule`` marker macro) purely textually — the same
  ## file-inspection grain the cross-repo detection already uses, so it is legal
  ## in the Nim VM at CONSUMER macro-expansion and never imports the producer.
  ##
  ## Grammar (indentation-delimited, matching the marker macro):
  ##   resourceModule "src/gosti/repro/resources.nim":
  ##     path "src"
  ##     path "vendor/foo"
  ##
  ## The module path + each ``path`` are resolved RELATIVE to ``projectRoot``
  ## (the producer's ``repro.nim`` dir) into absolute paths. A bare
  ## ``resourceModule "<path>"`` with no body declares the module with no extra
  ## ``--path``s.
  ##
  ## A source that never spells ``resourceModule`` declares none, and is not
  ## split into lines: every line the parse accepts starts with that word, so
  ## the answer is the same, and a substring search is far cheaper in the
  ## Nim VM, where a recipe's macro expansion asks for every workspace
  ## producer it names (see `workspaceProducerLocation`).
  if "resourceModule" notin reproSource:
    return
  proc unquote(fragment: string): string =
    let f = fragment.strip()
    if f.len >= 2 and f[0] == '"' and f[^1] == '"':
      f[1 ..< f.len - 1]
    else:
      ""
  let lines = reproSource.splitLines()
  var i = 0
  while i < lines.len:
    let raw = lines[i]
    let line = raw.strip()
    if line.startsWith("resourceModule\"") or
        line.startsWith("resourceModule \"") or
        line.startsWith("resourceModule("):
      # Extract the first string literal on the ``resourceModule`` line.
      let q0 = raw.find('"')
      if q0 < 0:
        inc i
        continue
      let q1 = raw.find('"', q0 + 1)
      if q1 < 0:
        inc i
        continue
      let rel = raw[q0 + 1 ..< q1]
      if rel.len == 0:
        inc i
        continue
      # ``projectRoot`` is already absolute (the producer dir, derived from the
      # consumer's absolute ``lineInfoObj`` source path at macro-expansion), so
      # ``normalizedPath`` — NOT ``absolutePath`` (which calls ``getcwd``, illegal
      # in the Nim VM) — turns the join into a canonical absolute path.
      result.resourceModule = normalizedPath(projectRoot / rel)
      # Body: subsequent MORE-INDENTED lines carrying ``path "<dir>"`` entries.
      let baseIndent = raw.len - raw.strip(trailing = false).len
      var j = i + 1
      while j < lines.len:
        let braw = lines[j]
        let bstripped = braw.strip()
        if bstripped.len == 0:
          inc j
          continue
        let bindent = braw.len - braw.strip(trailing = false).len
        if bindent <= baseIndent:
          break
        if bstripped.startsWith("path\"") or bstripped.startsWith("path \"") or
            bstripped.startsWith("path("):
          let pq0 = braw.find('"')
          if pq0 >= 0:
            let pq1 = braw.find('"', pq0 + 1)
            if pq1 > pq0:
              let pathRel = braw[pq0 + 1 ..< pq1]
              if pathRel.len > 0:
                let abs = normalizedPath(projectRoot / pathRel)
                if abs notin result.extraPaths:
                  result.extraPaths.add(abs)
        inc j
      return
    inc i

proc declaresResourceTypeBlock(source: string): bool =
  ## Whether a module's source has a line whose first token is
  ## ``resourceType`` (see `workspaceProducerDeclaresResourceType`). A source
  ## that never spells the word has none and is not split into lines; the
  ## substring search is far cheaper in the Nim VM than the line scan.
  if "resourceType" notin source:
    return false
  for rawLine in source.splitLines():
    let line = rawLine.strip()
    if line.startsWith("resourceType\"") or line == "resourceType" or
        line.startsWith("resourceType ") or line.startsWith("resourceType("):
      return true
  false

type ProducerRecipeFacts = object
  ## What a workspace producer's ``repro.nim`` says about its resources.
  resourceModuleDecl: ProducerResourceModuleDecl
    ## Its ``resourceModule`` surface entry (`parseResourceModuleDecl`).
  declaresResourceType: bool
    ## Whether it, or the module that entry names, declares a
    ## ``resourceType`` (`workspaceProducerDeclaresResourceType`).

var producerRecipeFacts {.compileTime.}: Table[string, ProducerRecipeFacts]
  ## `producerRecipeFactsOf`'s answers in this compile, by recipe file.

proc producerRecipeFactsOf(sourcePath: string): ProducerRecipeFacts =
  ## The facts of the producer recipe at ``sourcePath`` (an existing file),
  ## read once per compile. Like `workspaceProducerLocation`, they are asked
  ## for again for each of a recipe's ``uses:`` entries within one VM-budgeted
  ## ``package`` expansion; a large sibling recipe (reprobuild's is 220 KB)
  ## made each re-read and line scan costly. The files do not change during
  ## a compile, so the first answer is kept.
  if sourcePath in producerRecipeFacts:
    return producerRecipeFacts[sourcePath]
  let source = readFile(sourcePath)
  result.resourceModuleDecl =
    parseResourceModuleDecl(source, sourcePath.parentDir)
  let resourceModule = result.resourceModuleDecl.resourceModule
  # Inline ``resourceType`` blocks, or a separate-module producer: a
  # ``resourceModule`` surface entry naming a module that carries them.
  result.declaresResourceType = declaresResourceTypeBlock(source) or
    (resourceModule.len > 0 and fileExists(resourceModule) and
      declaresResourceTypeBlock(readFile(resourceModule)))
  producerRecipeFacts[sourcePath] = result

proc producerResourceModuleFor*(selector, consumerSourceFile: string):
    ProducerResourceModuleDecl =
  ## Resolve a workspace producer selector to its declared resource module +
  ## extra paths (empty when the selector names no on-disk producer or the
  ## producer declares no ``resourceModule`` surface entry).
  let modulePath = workspaceProducerModule(selector, consumerSourceFile)
  if modulePath.len == 0:
    return
  let sourcePath = modulePath & ".nim"
  if not fileExists(sourcePath):
    return
  producerRecipeFactsOf(sourcePath).resourceModuleDecl

proc workspaceProducerDeclaresResourceType(selector,
                                           consumerSourceFile: string): bool =
  ## RP5a — compile-time detection of whether a ``uses:`` selector names a
  ## workspace sibling that declares a ``resourceType`` (RP4) block. A resource
  ## producer cannot cross the boundary via SC-9's wholesale ``import`` of the
  ## producer ``repro.nim``: the ``resourceType`` macro emits a module-init
  ## ``registerResourceProvider(... driver: <driver>)`` referencing the
  ## producer's DRIVER, and module-init side effects are NOT dead-code
  ## eliminated — importing it whole would drag the driver / implementation
  ## closure into the consumer, exactly what the RP5a gate forbids. So the
  ## caller routes a resource-declaring sibling through the ACCESSOR-EMISSION
  ## branch (``emitResourceContractAccessors`` off the extracted contract, which
  ## carries no driver) instead of the module-import branch.
  ##
  ## The detection is a hermetic macro-time scan of the sibling's ``repro.nim``
  ## for a top-level ``resourceType`` declaration — the same file-inspection
  ## grain ``workspaceProducerModule`` above already uses. It is deliberately
  ## conservative: any line whose first token is ``resourceType`` counts.
  ##
  ## TI2 (separate-module producer — the RP5c2 gosti shape): a producer that
  ## keeps its ``resourceType`` blocks in a SEPARATE module (e.g.
  ## ``src/gosti/repro/resources.nim``) and NAMES it via a
  ## ``resourceModule "<path>"`` surface entry in ``repro.nim`` is ALSO detected
  ## here — its ``repro.nim`` has no inline ``resourceType`` line, so without
  ## this branch it would fall to SC-9's wholesale module import (dragging the
  ## driver closure). We additionally scan the DECLARED resource module for a
  ## ``resourceType`` block so a producer that names an empty / non-resource
  ## module is not mis-routed.
  let modulePath = workspaceProducerModule(selector, consumerSourceFile)
  if modulePath.len == 0:
    return false
  let sourcePath = modulePath & ".nim"
  if not fileExists(sourcePath):
    return false
  producerRecipeFactsOf(sourcePath).declaresResourceType

proc stampImportSpecs(line: string): seq[string] =
  ## VM-safe extraction of module names from a single ``import``/``include``
  ## line — a small mirror of ``repro_interface_artifacts``'s ``nimImportSpecs``
  ## (which lives in a lib ``repro_project_dsl`` cannot import back). Handles the
  ## common ``import a, b/c``, ``import "abs/path"``, and ``import x as y`` forms;
  ## std/pkg specs are filtered by the caller's on-disk resolution (a spec that
  ## resolves to no local file simply does not enter the closure).
  let s = line.strip()
  var head = ""
  if s.startsWith("import "): head = s[7 .. ^1]
  elif s.startsWith("from "):
    let rest = s[5 .. ^1]
    let idx = rest.find(" import ")
    head = if idx >= 0: rest[0 ..< idx] else: rest
  elif s.startsWith("include "): head = s[8 .. ^1]
  else: return
  # Drop a trailing comment.
  let hashIdx = head.find('#')
  if hashIdx >= 0: head = head[0 ..< hashIdx]
  for part in head.split(','):
    var name = part.strip()
    # ``x as y`` — keep the module spelling.
    let asIdx = name.find(" as ")
    if asIdx >= 0: name = name[0 ..< asIdx].strip()
    # ``import a/[b, c]`` bracket groups: expand each leaf against the prefix.
    let br = name.find('[')
    if br >= 0 and name.endsWith("]"):
      let prefix = name[0 ..< br].strip().strip(chars = {'/'})
      let inner = name[br + 1 ..< name.len - 1]
      for leaf in inner.split(','):
        let l = leaf.strip()
        if l.len > 0:
          result.add(if prefix.len > 0: prefix & "/" & l else: l)
      continue
    name = name.strip(chars = {'"'})
    if name.len > 0:
      result.add(name)

proc producerSourceStamp(producerReproPath: string;
                         decl: ProducerResourceModuleDecl): string =
  ## TI2 — a VM-safe freshness stamp over a resource producer's FULL source
  ## closure, computed AT CONSUMER MACRO-EXPANSION (legal in the Nim VM: pure
  ## file reads, no subprocess, no ``unsafeAddr``). It hashes, with FNV-1a, every
  ## ``.nim``/``.nims`` file the lift would compile:
  ##
  ##   * every source directly in the producer's project root (mirrors
  ##     ``discoverNimSources``' sibling enumeration — adding a root sibling a
  ##     later ``repro.nim`` might import must re-key), PLUS
  ##   * the producer's declared RESOURCE MODULE (``decl.resourceModule``) and
  ##     its transitive import closure — followed here recursively, resolving
  ##     bare/relative imports against the current file's dir AND every declared
  ##     extra ``--path`` root (``decl.extraPaths``), exactly the roots the lift
  ##     compiles with. So editing a SUBDIRECTORY resource module's public schema
  ##     (``cpus`` → ``vcpus``) — which a non-recursive root-only stamp missed —
  ##     changes the stamp and invalidates the cached accessor.
  ##
  ## COHERENCE WITH TI1's ``InterfaceLiftActionKey`` (why recursion, not
  ## key-off-the-action-key): the action key is computed in
  ## ``repro_interface_artifacts``, which imports ``repro_project_dsl`` — so this
  ## module (part of ``repro_project_dsl``) CANNOT call it without a hard import
  ## cycle. Instead the stamp's coverage is a SUPERSET of the lift's declared
  ## input closure (same root-sibling grain + same resource-module + extra-path
  ## recursion the lift's ``interfaceLiftSources``/``discoverNimSources`` uses),
  ## so the two cannot disagree in the load-bearing direction: any file whose
  ## change re-keys the lift also changes this stamp → the cache-HIT decision
  ## never serves an accessor staler than the lift's own identity. On a stamp
  ## MISS the generator re-runs and consults the authoritative action key.
  var h = 1469598103934665603'u64          # FNV-1a 64-bit offset basis
  proc mix(s: string) =
    for c in s:
      h = h xor uint64(ord(c))
      h = h * 1099511628211'u64
  var seen: seq[string] = @[]
  proc hashFile(path: string) =
    let norm = path
    if norm in seen:
      return
    seen.add(norm)
    mix(norm.extractFilename)
    if fileExists(norm):
      mix(readFile(norm))

  # Root-sibling grain: every ``.nim``/``.nims`` directly in the project root.
  let projectRoot = producerReproPath.parentDir
  var rootFiles: seq[string] = @[]
  if dirExists(projectRoot):
    for kind, child in walkDir(projectRoot):
      if kind notin {pcFile, pcLinkToFile}:
        continue
      if child.endsWith(".nim") or child.endsWith(".nims"):
        rootFiles.add(child)
  rootFiles.sort(system.cmp[string])
  for f in rootFiles:
    hashFile(f)

  # Resource-module closure: follow imports transitively, resolving bare/relative
  # specs against the CURRENT file's dir and every declared extra ``--path`` root.
  if decl.resourceModule.len > 0:
    let searchRoots = decl.extraPaths
    var pending: seq[string] = @[decl.resourceModule]
    var visited: seq[string] = @[]
    while pending.len > 0:
      let path = pending.pop()
      if path in visited:
        continue
      visited.add(path)
      hashFile(path)
      if not fileExists(path):
        continue
      let currentDir = path.parentDir
      for line in readFile(path).splitLines:
        for spec in stampImportSpecs(line):
          # Candidate resolutions, in the order Nim's own search would try:
          # absolute-path import; relative to the importing file's dir; then
          # each declared extra ``--path`` root. First on-disk hit wins.
          var candidates: seq[string] = @[]
          if isAbsolute(spec):
            candidates.add(spec & ".nim")
          else:
            # ``currentDir`` / ``searchRoots`` are already absolute (the resource
            # module path is absolute; each extra ``--path`` is absolutized in
            # ``parseResourceModuleDecl``), so ``normalizedPath`` — never
            # ``absolutePath`` (``getcwd``, VM-illegal) — canonicalizes the join.
            candidates.add(normalizedPath(currentDir / (spec & ".nim")))
            for root in searchRoots:
              candidates.add(normalizedPath(root / (spec & ".nim")))
          for cand in candidates:
            if fileExists(cand) and cand notin visited:
              pending.add(cand)
              break

  var hex = ""
  const Hex = "0123456789abcdef"
  for shift in countdown(60, 0, 4):
    hex.add(Hex[int((h shr shift) and 0xF'u64)])
  hex

const ResourceAccessorCacheVersion = "2"

const SiblingShimDirEnv* = "REPRO_SIBLING_SHIM_DIR"
  ## A directory the engine owns exclusively for one recipe compile, where
  ## ``usesImportCode`` writes its per-sibling shims
  ## (``repro_sib_<selector>.nim``) with no consumer-keyed subdirectory. Set
  ## by the recipe-relative interface extraction to a directory under its
  ## per-computation scratch; unset, the shims go to a consumer-keyed
  ## directory under the temporary directory.

const DslScratchRootEnv* = "REPRO_DSL_SCRATCH_ROOT"
  ## Operator override for `dslScratchRootFor`. Names a directory the DSL's
  ## macro-expansion machinery may create subdirectories under. It exists so
  ## that a project whose own tree must stay pristine (or is itself read-only)
  ## still has somewhere to put the resource-accessor cache, and so that the
  ## unwritable-root diagnostic can name a remedy that always works.

proc dslScratchRootFor*(workspaceRoot, consumerSourceFile: string): string =
  ## The writable scratch root the DSL may create directories under, derived
  ## from **the project being built** — never from the engine's own source
  ## checkout.
  ##
  ## ## Why this proc exists
  ##
  ## The resource-accessor cache used to be anchored at
  ## ``<reprobuild checkout>/build/nimcache``, where "the reprobuild checkout"
  ## was found by walking up from *this module's own* ``currentSourcePath()``
  ## to the nearest ``config.nims`` + ``reprobuild.nimble`` pair. That anchor
  ## is correct for READING (it names the checkout whose config wires the
  ## generator compile) and wrong for WRITING: an engine installed from a
  ## binary cache has its source in ``/nix/store/<hash>-source``, which is
  ## read-only, so every ``repro`` verb run in a project that does not shadow
  ## the installed engine died with
  ##
  ##     Error: unhandled exception: Read-only file system
  ##     Additional info: /nix/store/…-source/build/ [OSError]
  ##
  ## ## Why the WORKSPACE root and not the consumer project root
  ##
  ## The accessor cache is keyed by the PRODUCER, and every consumer of that
  ## producer is meant to share one lift and one cached splice — that sharing
  ## is the whole TI2 win over RP5a's ~2m-per-consumer generator. Anchoring on
  ## the consumer project would give each consumer a private cache and
  ## silently reinstate the per-consumer generator.
  ##
  ## ``workspaceRoot`` therefore comes from `workspaceProducerLocation` — the
  ## ancestor whose child the producer actually is — and NOT from counting
  ## directories up from the consumer's source file. Those two agree only when
  ## the consumer's ``uses:`` sits in its project's root module. ReproOS's does
  ## not: its ``uses: "gosti"`` is in ``reproos/repro/workflows.nim`` and
  ## the producer resolves two levels up, at the workspace root.
  ##
  ## The fallback is the consumer's own project directory, used only when no
  ## producer resolved — in which case nothing is cached per producer anyway.
  let overrideRoot = getEnv(DslScratchRootEnv)
  if overrideRoot.len > 0:
    return overrideRoot
  let anchor =
    if workspaceRoot.len > 0: workspaceRoot
    else: consumerSourceFile.parentDir
  if anchor.len == 0:
    # Nothing to anchor on. Do NOT fall back to a relative path, which would
    # create `.repro` wherever the compiler happens to be standing.
    return getTempDir() / "repro-dsl-scratch"
  anchor / ".repro" / "build" / "dsl"

proc deepestExistingDir(path: string): string =
  ## The nearest ancestor of ``path`` (inclusive) that exists as a directory.
  var dir = path
  while dir.len > 0 and not dirExists(dir):
    let parent = dir.parentDir
    if parent == dir:
      return ""
    dir = parent
  dir

proc dirLooksWritable(dir: string): bool =
  ## Whether a new entry can be created in ``dir``.
  ##
  ## This has to be a PROBE and cannot be "try it and catch the failure". The
  ## Nim VM runs ``os.createDir`` as a compiler-side callback, and an
  ## ``OSError`` raised inside that callback unwinds past the VM's own
  ## ``try``/``except`` and out of the compiler as an unhandled exception — the
  ## bare ``Traceback from system`` this module used to produce. So the check
  ## must happen BEFORE anything is created.
  ##
  ## The probe names no executable that must be found on ``PATH``, because a
  ## macro shelling out at compile time runs inside a Nim compile action
  ## whose ``PATH`` is only ``<nim>/bin:<gcc-wrapper>/bin`` (see
  ## ``compile_time_shell.nim``). On POSIX it is the running compiler itself,
  ## by absolute path, evaluating three NimScript statements
  ## (`compilerWritabilityProbe`): no shell runs, so the host's ``/bin/sh``
  ## and its libraries are not inputs of the recipe compile that makes it.
  ## A ``test -w <dir> && echo`` through ``/bin/sh`` was, and a bundle
  ## restored on a machine whose ``/bin/sh`` is another program recompiled
  ## every recipe that declares a resource contract. On Windows ``echo``,
  ## ``mkdir`` and ``rd`` are internal to ``cmd.exe``, which has no other
  ## shell to bring in.
  ##
  ## ``false`` does NOT by itself mean "not writable". The probe's answer is
  ## read from ``staticExec`` output, and a compile that does not execute
  ## ``staticExec`` (``nim check``) returns "" here for every directory. A
  ## caller that turns ``false`` into a refusal must first ask
  ## `staticExecRuns` whether the probe ran at all, as `requireDslScratchDir`
  ## does; this proc does not, so the happy path pays for one subprocess, not
  ## two.
  if dir.len == 0:
    return false
  when defined(windows):
    # ``cmd.exe`` has no ``test``; ``mkdir`` is internal to cmd, so create and
    # remove a probe directory instead. ``rd`` is internal too.
    let probe = "reprobuild-write-probe"
    let out0 = staticExec("cmd.exe /d /c " & quoteShell(
      "cd /d " & quoteShell(dir) & " && mkdir " & probe &
      " && rd " & probe & " && echo REPRO_RW"))
    result = out0.contains("REPRO_RW")
  else:
    let out0 = staticExec(compilerWritabilityProbe(getCurrentCompilerExe(),
      dir))
    result = out0.contains("REPRO_RW")

proc requireDslScratchDir(dir, scratchRoot, consumerSourceFile: string) =
  ## Create ``dir`` (and its parents), or fail with a diagnostic that names the
  ## path, why that path was chosen, and what to do about it.
  if dirExists(dir):
    return
  let existing = deepestExistingDir(dir)
  if existing.len == 0 or not dirLooksWritable(existing):
    if existing.len > 0 and not staticExecRuns():
      # The probe did not run, so it established nothing about permissions.
      # Under `nim check` that is every directory on every host, and calling
      # it "not writable" sent the reader to a directory they can write, with
      # a remedy (another scratch root) that fails the same way.
      #
      # Nor can the macro go on without the probe: the directory is missing,
      # so no accessor is cached in it, and producing one means running the
      # generator, which goes through `staticExec` as well.
      error(
        "reprobuild: the build scratch directory does not exist, and this " &
        "compile cannot\n" &
        "  produce what it would hold.\n" &
        "  path:      " & dir & "\n" &
        "  cause:     " & staticExecSuppressedCause() & ".\n" &
        "             The writability probe on " & existing & "\n" &
        "             did not run, so nothing was concluded about " &
        "permissions. The resource\n" &
        "             accessors this directory caches are generated through " &
        "`staticExec` too,\n" &
        "             so the compile cannot proceed without them.\n" &
        "  remedy:    compile the recipe once with `nim c` (or build it with " &
        "`repro build`);\n" &
        "             that creates this directory and caches the accessors, " &
        "and `nim check`\n" &
        "             reuses them afterwards. " & DslScratchRootEnv &
        " does not help: no scratch\n" &
        "             root passes a probe that cannot run.")
    error(
      "reprobuild: the build scratch directory cannot be created.\n" &
      "  path:      " & dir & "\n" &
      "  blocked at: " & (if existing.len > 0: existing else: "<no existing ancestor>") &
      "\n" &
      "  reason:    that directory is not writable by this user (read-only " &
      "filesystem, or permissions).\n" &
      "  chosen:    it is the scratch root of the PROJECT BEING BUILT, " &
      "derived from the\n" &
      "             consumer recipe " & consumerSourceFile & "\n" &
      "             whose workspace scratch root is " & scratchRoot & ".\n" &
      "  remedy:    make that directory writable, or point the scratch root " &
      "somewhere\n" &
      "             writable with " & DslScratchRootEnv & "=<dir>.")
  createDir(dir)

proc unresolvedMovedPackageDiagnostic(pkg: PackageDef;
    consumerSourceFile: string): string =
  ## The compile error for a ``uses:``, ``nativeBuildDeps:`` or
  ## ``runtimeDeps:`` entry naming a package that moved out of the bundled
  ## stdlib into `reprobuild-packages` and that nothing resolves, or "" when
  ## every such entry resolves. It follows `usesImportCode`'s order: an
  ## explicit ``usesImportPath`` or a workspace project of that name takes the
  ## selector first, and only then is a missing catalog an error. See
  ## `MovedToReprobuildPackages` for why this is not left unresolved.
  for base in pkg.usesImportPaths:
    if normalizedImportBase(base).len > 0:
      return ""
  var reported: seq[string] = @[]
  # All three lists: `usesImportCode` consults the catalog for each of them,
  # so a moved package unresolved in any of them loses its provisioning the
  # same way.
  for (listName, uses) in [("uses", pkg.toolUses),
      ("nativeBuildDeps", pkg.nativeBuildDeps),
      ("runtimeDeps", pkg.runtimeDeps)]:
    for useDef in uses:
      let selector = useDef.packageSelector
      if selector notin MovedToReprobuildPackages or selector in reported:
        continue
      if workspaceProducerModule(selector, consumerSourceFile).len > 0:
        continue
      let diagnostic = movedPackageUnresolvedDiagnostic(selector,
        useDef.rawConstraint,
        if useDef.sourceFile.len > 0: useDef.sourceFile
        else: consumerSourceFile,
        useDef.sourceLine, listName, lookupSourceFile = consumerSourceFile)
      if diagnostic.len > 0:
        reported.add(selector)
        if result.len > 0:
          result.add("\n\n")
        result.add(diagnostic)

const BundledStdlibSelectors* = [
  "attic-client",
  "autoconf",
  "automake",
  "bash",
  "bpftool",
  "bpftrace",
  "bun",
  "cachix",
  "capnp",
  "cargo",
  "cargo-nextest",
  "circom",
  "clang",
  "clippy",
  "create-dmg",
  "ctags",
  "curl",
  "dpkg",
  "dsymutil",
  "electron",
  "elixir",
  "emcc",
  "erl",
  "erlang",
  "erlc",
  "esbuild",
  "escript",
  "flake8",
  "forc",
  "foundry",
  "gcc",
  "gh",
  "git",
  "go",
  "iex",
  "installer",
  "just",
  "libblake3",
  "libclang",
  "llvm-config",
  "make",
  "maturin",
  "mdbook",
  "meson",
  "mix",
  "nim",
  "nimble",
  "ninja",
  "nix",
  "node",
  "npm",
  "npx",
  "nsis",
  "openssl",
  "pcre-config",
  "pkg-config",
  "pkgconf",
  "playwright",
  "pnpm",
  "pyproject-hooks",
  "pytest",
  "python-dev",
  "python3",
  "python3-opentelemetry",
  "rebar3",
  "rg",
  "ruby",
  "runquotad",
  "rust-analyzer",
  "rust-std",
  "rustc",
  "rustfmt",
  "rustup",
  "sh",
  "solc",
  "sqlite",
  "stylus",
  "swc",
  "tmux",
  "tree-sitter",
  "tsx",
  "tup",
  "typescript",
  "uv",
  "vim",
  "wasm-opt",
  "wasm-pack",
  "webpack-cli",
  "wget",
  "wrangler",
  "xdotool",
  "xvfb-run",
  "xxhash",
  "yarn",
  "zlib-dev",
  "zsh",
  "zstd",
  "zstd-dev",
]
  ## The stdlib package selectors a recipe's ``uses:`` reaches by name alone:
  ## ``usesImportCode`` auto-imports ``repro_dsl_stdlib/packages/<module>``
  ## for each. GM4b lifted the list out of ``usesImportCode`` so the engine's
  ## package registry (``repro_dsl_stdlib/package_registry``) links the SAME
  ## set for home-profile resolution: every package a recipe resolves by name
  ## is a package a profile resolves by name
  ## (Provisioning-Contributions.md §"Profile Package References").
  ##
  ## M29 (Provisioning catalog cleanup): autoconf, automake, bun, maturin,
  ## npm, pnpm, pyproject-hooks added so every catalog entry under
  ## repro_dsl_stdlib/packages/ is discoverable via a plain ``uses:`` line in
  ## reprobuild.nim.
  ##
  ## The BEAM toolchain (``erlang``, ``erl``, ``erlc``, ``escript``,
  ## ``elixir``, ``mix``, ``iex``, ``rebar3``) is listed so a recipe can
  ## declare each executable its actions run
  ## (reprobuild-pm/issues/2026-11-07-the-stdlib-beam-packages-cannot-provision-erl-mix-or-rebar3.md).
  ##
  ## ``zsh`` is listed beside ``bash`` and ``sh`` so a recipe whose actions
  ## run zsh can declare it instead of taking it from the caller's PATH
  ## (reprobuild-pm/issues/2026-11-08-the-stdlib-has-no-zsh-package-so-a-recipe-cannot-provision-zsh.md).

proc isBundledStdlibSelector*(selector: string): bool =
  selector in BundledStdlibSelectors

proc bundledStdlibModuleName*(selector: string): string =
  ## The ``repro_dsl_stdlib/packages/<module>`` basename ``usesImportCode``
  ## imports for a bundled selector. Exported so the engine's package registry
  ## generates its imports from the same mapping.
  selectorModuleName(selector)

const NativeImportExcluded = "shell"
  ## Exports of a typed-tool module that a `nativeBuildDeps:` import leaves
  ## out because the DSL itself exports the same name (`shell`). Measured
  ## 2026-11-01: across the 311 catalog recipes at reprobuild-packages
  ## adb067c, `shell` was the only such name, and 10 recipes that list `sh`
  ## in `nativeBuildDeps:` and call the DSL's `shell(...)` failed with
  ## "ambiguous call" without this.

const
  reproBin* {.strdefine.} = ""
    ## Absolute path to the engine binary, handed in by the recipe compile.
    ## Empty outside that compile (a plain `nim c` of a recipe), which is
    ## exactly when the `dslDeps:` import emission must stay silent. Defined
    ## here rather than beside its other user in ``macros_b`` because the
    ## resource-accessor generator below hands it on as well.

proc explicitModuleFile(base, selector, consumerSourceFile: string): string =
  ## The file ``import <base>/<module of selector>`` resolves to, or "".
  ## Nim looks a relative module up against the importing file's directory
  ## and then every search path, so those roots are probed, and so are the
  ## recipe's ancestors (a fixture's path is typically relative to the
  ## checkout root). Not the process directory: the VM cannot ask for it.
  let rel = base & "/" & selectorModuleName(selector) & ".nim"
  if base.isAbsolute: return (if fileExists(rel): rel else: "")
  let consumerDir =
    if consumerSourceFile.len > 0: consumerSourceFile.parentDir else: ""
  var roots: seq[string]
  var dir = consumerDir
  while dir.len > 0:
    roots.add(dir)
    let up = dir.parentDir
    if up == dir: break
    dir = up
  for root in querySettingSeq(searchPaths): roots.add(root)
  for root in roots:
    if fileExists(root / rel): return root / rel
  ""

proc explicitImportSplit(pkg: PackageDef; consumerSourceFile: string):
    tuple[hasExplicitImports: bool; siblingsBesidePath: seq[string]] =
  ## Whether ``pkg`` opts into an explicit ``usesImportPath``, and the
  ## selectors such a path does NOT take: workspace siblings the path holds no
  ## module for. Such a selector is a dependency on another repository, named
  ## the one way a dependency is named (Unified-Locking-And-Hooks.md §14.9),
  ## and that repository's recipe may be a minimal one with no typed surface to
  ## put under the path. Before this an explicit path took EVERY selector, so a
  ## recipe that opted into one could not name a sibling at all: the import of
  ## ``<path>/<sibling>`` failed. Every other ``uses:`` selector of such a
  ## recipe is taken by the path, and is no build reference to a workspace
  ## project (``explicitlyContractedSelectors``).
  for base in pkg.usesImportPaths:
    if normalizedImportBase(base).len > 0:
      result.hasExplicitImports = true
  if not result.hasExplicitImports: return
  for useDef in pkg.toolUses:
    let selector = useDef.packageSelector
    if isBundledStdlibSelector(selector) or
        workspaceProducerModule(selector, consumerSourceFile).len == 0:
      continue
    var heldByPath = false
    for base in pkg.usesImportPaths:
      let normalizedBase = normalizedImportBase(base)
      if normalizedBase.len > 0 and explicitModuleFile(normalizedBase,
          selector, consumerSourceFile).len > 0:
        heldByPath = true
    if not heldByPath and selector notin result.siblingsBesidePath:
      result.siblingsBesidePath.add(selector)

proc explicitlyContractedSelectors*(pkg: PackageDef;
    consumerSourceFile: string): seq[string] =
  ## The ``uses:`` selectors an explicit ``usesImportPath`` takes: they import
  ## the module under the path (a contract), never a workspace project's
  ## recipe, so they are not cross-project build references. A recipe names
  ## the other side of a dependency cycle this way (§14.9), and the
  ## build-reference cycle check must not count it.
  let split = explicitImportSplit(pkg, consumerSourceFile)
  if not split.hasExplicitImports: return
  for useDef in pkg.toolUses:
    let selector = useDef.packageSelector
    if selector.len > 0 and not isBundledStdlibSelector(selector) and
        selector notin split.siblingsBesidePath and selector notin result:
      result.add(selector)

proc gemBuildToolUses(pkg: PackageDef): seq[PackageUseDef] =
  ## The packages a tarball arm's gem-closure step builds with
  ## (``gemBuildUses``), as dependency-only uses: their modules must be
  ## imported so that their provisioning is registered when the interface is
  ## lifted, which resolves each of them into a tool use. Like a
  ## ``runtimeDeps:`` entry, only the selector-specific marker is imported:
  ## a build tool of a step is not a tool of the recipe's own actions.
  ## Only literal selectors are seen here; the macro-time record holds each
  ## as expression source.
  for provisioning in pkg.tarballProvisioning:
    for code in provisioning.gemBuildUses:
      let text = code.strip()
      if text.len >= 2 and text[0] == '"' and text[^1] == '"' and
          '\\' notin text:
        let selector = text[1 .. ^2]
        result.add(PackageUseDef(rawConstraint: selector,
          packageSelector: selector, executableName: selector))

const
  reproEngineImage* {.strdefine.} = ""
    ## The engine image running this recipe compile, handed in by the engine
    ## (`engineIdentityDefines` in `repro_interface_artifacts`); empty for a
    ## plain `nim c` of a recipe. Only diagnostics read it.
  reproEngineRevision* {.strdefine.} = ""
    ## That image's source revision (`ReprobuildSourceRevision`); empty when
    ## the engine does not know it or did not say.

proc refuseProducerNewerThanThisDsl(selector, consumerSourceFile: string) =
  ## Cross-Repo-Source-Consumption.md §9.2a: a workspace producer that is a
  ## reprobuild source tree newer than the DSL compiling this recipe is
  ## refused HERE, before its include is emitted, so the sibling's recipe is
  ## never compiled against a DSL that lacks what it calls. Checked against
  ## this compile's own DSL tree (`DslSourceRoot` / `DslVersion`), so a
  ## compile whose DSL is that sibling is not refused. The message ends with
  ## the record line the engine reads back (`parseEngineRecipeSkew`).
  let location = workspaceProducerLocation(selector, consumerSourceFile)
  if location.modulePath.len == 0:
    return
  let found = detectEngineRecipeSkew(DslSourceRoot, DslVersion,
    location.modulePath.parentDir)
  if not found.skewed:
    return
  var skew = found.skew
  skew.engineRevision = reproEngineRevision
  skew.enginePath = (if reproEngineImage.len > 0: reproEngineImage
                     else: reproBin)
  skew.selector = selector
  skew.consumerRecipe = consumerSourceFile
  skew.workspaceRoot = location.workspaceRoot
  error(engineOlderThanSiblingRecipeMessage(skew))

proc usesResolvedWithoutSibling(selector,
    consumerSourceFile: string): bool {.compileTime.} =
  ## Whether the expansion resolves ``selector`` to something other than the
  ## workspace sibling discovery reaches for it, while that sibling HAS a
  ## recipe the engine's lock fold would otherwise read: a package the
  ## consumer's own project declares (``ownProjectDeclaresPackage``), or the
  ## catalog ahead of a namesake (``findWorkspaceProducerLocation``). The
  ## ``package`` macro hands these to the fold
  ## (``variants.registerUseResolvedWithoutSibling``) so the two agree.
  if isBundledStdlibSelector(selector) or '.' in selector:
    return false
  if ownProjectDeclaresPackage(selector, consumerSourceFile):
    return true
  if workspaceProducerModule(selector, consumerSourceFile).len > 0:
    return false
  let sibling = nearestWorkspaceSibling(consumerSourceFile.parentDir, selector)
  if sibling.dir.len == 0:
    return false
  for base in ["repro.nim", "reprobuild.nim"]:
    if fileExists(sibling.dir / base):
      return true
  false

proc usesImportCode(pkg: PackageDef; consumerSourceFile = ""): string =
  # `uses:` AND `nativeBuildDeps:` import a package's typed command surface;
  # `runtimeDeps:` imports its marker alone (Provisioning-Contributions.md
  # §Lookup; operator decision 2026-11-01). A typed command is a build-host
  # tool, and `nativeBuildDeps:` is where a build-host tool is declared:
  # under `--target` a `uses:` entry is a TARGET dependency, so a recipe
  # whose typed calls could only come from `uses:` could not be cross-built.
  # The `as <name>_module` alias below keeps the module name out of scope,
  # and `modules` holds each path once, so a tool in both lists is imported
  # once.
  var modules: seq[string] = @[]
  var nativeOnlyModules: seq[string] = @[]
  for useDef in pkg.toolUses & pkg.nativeBuildDeps:
    if isBundledStdlibSelector(useDef.packageSelector):
      let modulePath = "repro_dsl_stdlib/packages/" &
        selectorModuleName(useDef.packageSelector)
      if modules.find(modulePath) < 0:
        modules.add(modulePath)
        if useDef notin pkg.toolUses:
          nativeOnlyModules.add(modulePath)
  var dependencyModules: seq[string] = @[]
  let gemBuildUses = gemBuildToolUses(pkg)
  for useDef in pkg.runtimeDeps & gemBuildUses:
    if isBundledStdlibSelector(useDef.packageSelector):
      let modulePath = "repro_dsl_stdlib/packages/" &
        selectorModuleName(useDef.packageSelector)
      if modules.find(modulePath) < 0 and
          dependencyModules.find(modulePath) < 0:
        dependencyModules.add(modulePath)
  let explicitSplit = explicitImportSplit(pkg, consumerSourceFile)
  let hasExplicitImports = explicitSplit.hasExplicitImports
  let siblingsBesidePath = explicitSplit.siblingsBesidePath
  for base in pkg.usesImportPaths:
    let normalizedBase = normalizedImportBase(base)
    if normalizedBase.len == 0:
      continue
    for useDef in pkg.toolUses:
      if useDef.packageSelector in siblingsBesidePath:
        continue
      # Imported by the file it resolves to when one is found for the
      # recipe: the recipe may be compiled as ANOTHER recipe's producer,
      # through a shim elsewhere (see the producer imports below), and a path
      # relative to this recipe would not resolve from there.
      let found = explicitModuleFile(normalizedBase, useDef.packageSelector,
        consumerSourceFile)
      let modulePath =
        if found.len > 0: found.changeFileExt("").replace('\\', '/')
        else: normalizedBase & "/" & selectorModuleName(useDef.packageSelector)
      if modules.find(modulePath) < 0:
        modules.add(modulePath)
  for modulePath in modules:
    let moduleName = modulePath.split('/')[^1]
    let moduleAlias = moduleName & "_module"
    # A tool only `nativeBuildDeps:` names also leaves out the module's
    # convenience procs that share a name with the DSL's own -- `sh`'s
    # `shell`, beside `repro_project_dsl.shell` -- so a recipe that already
    # declared the tool there, and calls the DSL's `shell(...)`, keeps
    # compiling (Provisioning-Contributions.md §Lookup). A `uses:` import
    # is unchanged.
    let excluded =
      if modulePath in nativeOnlyModules: "package, " & NativeImportExcluded
      else: "package"
    result.add("import \"" & modulePath & "\" as " & moduleAlias &
      " except " & excluded & "\n")
    result.add("when compiles(" & moduleAlias &
      ".reprobuildPackageMarker()):\n")
    result.add("  " & moduleAlias & ".reprobuildPackageMarker()\n")
  # Dependency-only imports need module initialization (to register package
  # provisioning) but not the typed command surface. Every package exports a
  # selector-specific marker, so selective imports avoid both command-symbol
  # leakage and ambiguity between the generic marker names.
  #
  # The ``as <name>_dep_module`` alias is LOAD-BEARING, not cosmetic. A bare
  # ``from a/b/make import marker`` still binds the MODULE symbol ``make``
  # into the importing scope (Nim keeps the module name available as a
  # qualifier even for selective ``from`` imports). A recipe that declares an
  # artifact with the same name as one of its own tool deps — the
  # self-hosting-tool shape: ``package makeSource:`` with ``executable make:``
  # and ``nativeBuildDeps: "make >=4"``, and likewise cmake-builds-cmake — then
  # hits ``Error: redefinition of 'make'`` between that implicit module symbol
  # and the M9.R.2c artifact slot ``var make {.inject, used.}: Executable``
  # emitted by ``emitM9R2cArtifactSlots`` (``macros_b.nim``). Renaming the
  # module binding moves it out of the artifact namespace entirely, so the two
  # can never collide. The full-import loop above already does the equivalent
  # via ``as <name>_module``; this keeps the two paths symmetric.
  for modulePath in dependencyModules:
    let moduleName = modulePath.split('/')[^1]
    let markerName = packageMarkerName(moduleName)
    let dependencyAlias = moduleName & "_dep_module"
    result.add("from " & modulePath & " as " & dependencyAlias &
      " import " & markerName & "\n")
    result.add(markerName & "()\n")
  # Cross-Repo-Source-Consumption SC-9 — import a WORKSPACE PROJECT's exported
  # CLI schema. For a ``uses:`` selector that is NEITHER a bundled-stdlib
  # selector NOR covered by an explicit ``usesImportPath`` (both handled
  # above), probe for an on-disk workspace sibling (``../<selector>/repro.nim``
  # anchored on the CONSUMER's own source file) and, when found, import the
  # producer's ``repro.nim`` module. Importing it emits the producer's typed
  # surface (``type <Producer>* = object`` + ``const <producer>* = ...`` + the
  # per-command wrapper procs ``toolActionWrapperCode`` generated,
  # ``macros_a.nim:1973-2099``) into the CONSUMER's scope, so a typed
  # ``producer.tool(args)`` call type-checks against the producer's exported
  # schema at consumer macro expansion (§9.2, §9.3). This mirrors the
  # bundled-stdlib import path above (import + ``reprobuildPackageMarker()``
  # compiles-check) but sourced from the resolved sibling project root rather
  # than the bundled catalog. MODE-AGNOSTIC — it fixes non-develop typed
  # consumption too.
  var producerModules: seq[(string, string, string)] = @[]
    # (alias, selector, absolute sibling repro module path WITH .nim)
  # RP5a — the RESOURCE-CONSUMER-IMPORT branch. A ``uses:`` selector naming a
  # sibling that declares a ``resourceType`` (RP4) is routed HERE instead of
  # the wholesale-module-import branch below: importing a resource producer's
  # ``repro.nim`` would drag its ``registerResourceProvider(... driver: …)``
  # module-init closure into the consumer (the driver / implementation), which
  # the RP5a gate forbids. Instead we splice the driver-free typed surface
  # emitted FROM THE EXTRACTED ``InterfaceResource`` schema
  # (``emitResourceContractAccessors(resolveProducerTypedContract(...))`` in
  # ``repro_cli_support``) — the contract-only projection, no driver by
  # construction. Collected here (selector) and emitted after the module loop.
  var resourceProducerSelectors: seq[string] = @[]
  for useDef in pkg.toolUses:
    let selector = useDef.packageSelector
    if isBundledStdlibSelector(selector) or
        (hasExplicitImports and selector notin siblingsBesidePath):
      continue
    # A package the consumer's own project declares needs no import: the
    # module that declares it is already imported by the recipe, and neither a
    # workspace sibling nor the catalog may stand in for it.
    if ownProjectDeclaresPackage(selector, consumerSourceFile):
      refuseAmbiguousOwnDeclaration(selector, consumerSourceFile)
      continue
    let producerModule = workspaceProducerModule(selector, consumerSourceFile)
    if producerModule.len == 0:
      # Not a workspace project: the package may be defined in the
      # `reprobuild-packages` catalog instead. It goes through the same
      # per-selector shim below, because every catalog interface module is
      # also named ``repro.nim``.
      let catalogModule =
        catalogInterfaceModuleOfThisCompile(selector, consumerSourceFile)
      if catalogModule.len > 0:
        let catalogAlias = selectorModuleName(selector) & "_packages_module"
        var catalogSeen = false
        for (existingAlias, _, _) in producerModules:
          if existingAlias == catalogAlias:
            catalogSeen = true
            break
        if not catalogSeen:
          producerModules.add((catalogAlias, selector, catalogModule & ".nim"))
      continue
    # Before either branch below reaches the producer's recipe.
    refuseProducerNewerThanThisDsl(selector, consumerSourceFile)
    if workspaceProducerDeclaresResourceType(selector, consumerSourceFile):
      # RP5a: resource producer — DO NOT import its module (driver closure).
      # Route to the accessor-emission branch; skip the module-import path.
      if resourceProducerSelectors.find(selector) < 0:
        resourceProducerSelectors.add(selector)
      continue
    let moduleAlias = selectorModuleName(selector) & "_workspace_module"
    var seen = false
    for (existingAlias, _, _) in producerModules:
      if existingAlias == moduleAlias:
        seen = true
        break
    if not seen:
      # ``workspaceProducerModule`` returns the module path WITHOUT its
      # ``.nim`` extension (Nim's ``import "<path>"`` form). Re-attach it
      # so the per-sibling shim below can ``include`` the real file.
      producerModules.add((moduleAlias, selector, producerModule & ".nim"))
  # A package named in ``nativeBuildDeps:`` / ``runtimeDeps:`` resolves from
  # the `reprobuild-packages` catalog too (Provisioning-Contributions.md,
  # "Catalog Lookup And Provisioning": wherever a recipe names it). As with
  # the stdlib modules above, a `nativeBuildDeps:` tool is imported with its
  # typed command surface and a `runtimeDeps:` entry for its selector-specific
  # marker alone (module initialization registers its provisioning); a
  # selector already imported in full is not imported again. The order follows the
  # `uses:` branch: an explicit ``usesImportPath`` or a workspace project of
  # that name keeps the selector, and only then is the catalog consulted.
  var dependencyOnlyAliases: seq[string] = @[]
  var nativeOnlyAliases: seq[string] = @[]
  if not hasExplicitImports:
    for useDef in pkg.nativeBuildDeps & pkg.runtimeDeps & gemBuildUses:
      let selector = useDef.packageSelector
      if isBundledStdlibSelector(selector):
        continue
      if ownProjectDeclaresPackage(selector, consumerSourceFile):
        refuseAmbiguousOwnDeclaration(selector, consumerSourceFile)
        continue
      if workspaceProducerModule(selector, consumerSourceFile).len > 0:
        continue
      let catalogModule =
        catalogInterfaceModuleOfThisCompile(selector, consumerSourceFile)
      if catalogModule.len == 0:
        continue
      let catalogAlias = selectorModuleName(selector) & "_packages_module"
      var catalogSeen = false
      for (existingAlias, _, _) in producerModules:
        if existingAlias == catalogAlias:
          catalogSeen = true
          break
      if not catalogSeen:
        producerModules.add((catalogAlias, selector, catalogModule & ".nim"))
        # A `nativeBuildDeps:` tool brings its typed commands, as a stdlib
        # one does above; a `runtimeDeps:` entry its marker alone.
        if useDef notin pkg.nativeBuildDeps:
          dependencyOnlyAliases.add(catalogAlias)
        else:
          nativeOnlyAliases.add(catalogAlias)
  # Multi-Sibling interface-extraction object-collision fix.
  #
  # ``usesImportCode`` used to emit a direct ``import "<sibling>/repro"`` per
  # consumed workspace producer. When a consumer ``uses:`` TWO OR MORE
  # siblings that require interface extraction, the extract-runner ``nim c``
  # compiles every ``../<sib>/repro.nim`` into ONE shared nimcache. The Nim
  # backend derives each module's C-object basename from ``mangleModuleName``,
  # which picks the SHORTEST path relative to the project / any ``--path`` /
  # nimble search root but DROPS which root it chose. The consumer's own
  # ``config.nims`` puts each sibling's ``src`` dir on the search path
  # (``switch("path", "../<sib>/src")``), so every sibling's ``repro.nim``
  # collapses to the identical ``../repro.nim`` -> ``@p..@srepro.nim.c.o``.
  # The second sibling's object overwrites the first on disk, the extract
  # link then lists the same object twice (multiple-definition on the shared
  # ``composeBinding*`` / ``atpdotdotatsreprodotnim_Init000`` symbols) AND
  # the clobbered sibling's ``composeBindingStorage_<name>_test*Actions``
  # symbols go undefined.
  #
  # Give each consumed sibling a DISTINCT compiled-object identity: instead
  # of importing ``../<sib>/repro`` directly, materialise a per-sibling shim
  # module ``repro_sib_<selector>.nim`` in a scratch dir (see below) whose
  # ONLY statement ``include``s the sibling's real ``repro.nim`` by absolute
  # path. The shim's uniquely-named basename mangles to a distinct object
  # (``@…@srepro_sib_<selector>.nim.c.o``) that cannot collapse against any
  # search root, so N siblings never collide. ``include`` (not ``import``)
  # keeps the sibling's own per-line file info pointing at the REAL file, so
  # the sibling's OWN ``usesImportCode`` / ``paths`` anchoring (which reads
  # ``lineInfoObj().filename``) still resolves against the sibling's own
  # directory — the shim is transparent to the sibling's expansion.
  if producerModules.len > 0:
    # ``usesImportCode`` runs only at macro-expansion time (compile time), so
    # the shim materialisation below uses the Nim VM's ``std/os`` file ops.
    #
    # WHERE THE SHIMS LIVE. A compile the engine runs on its own behalf names
    # a directory it owns exclusively through ``SiblingShimDirEnv``: the
    # interface extraction's per-computation scratch
    # (Hermetic-Builds-And-Path-Independence.md §"Per-computation output
    # directories"). The shims are then named by selector alone, so the same
    # recipe at another absolute location, or after the temporary directory
    # was wiped, writes the same files, and the directory is derived scratch
    # the edge does not record. Every other compile (a direct ``nim c`` of a
    # recipe, the provider compile under its private ``TMPDIR``) shares the
    # temporary directory with unrelated consumers and keeps a consumer-keyed
    # subdirectory there, so concurrent compiles of different consumers never
    # share shim files. The key is a filesystem-safe rendering of the
    # consumer's absolute source path plus its FNV hash as a collision guard.
    #
    # An interface extraction that does not own a directory (every Windows
    # extraction, and a POSIX one that is not recipe-relative) puts that
    # consumer-keyed subdirectory beside its RUNNER instead, the compile's
    # main module (`getProjectPath`): a slot of the extraction's shared
    # nimcache pool, or its private temporary tree. Nim names a module's C
    # file after the module's shortest path relative to the project or a
    # `--path` root (`mangleModuleName`), so a shim beside the runner is
    # named `@mrepro-sibling-shims@s<key>@srepro_sib_<selector>.nim.c`,
    # whose length depends on neither the consumer's location nor the
    # temporary directory. The extraction declares its temporary directory
    # inside the consumer's `.repro/build/...` scratch, under a `--path`
    # root, and a shim there was named after that whole path: on Windows
    # the generated C file passed MAX_PATH (264 characters in the v0.2.27
    # release build of `reprobuild/repro.nim`) and the compile failed with
    # `cannot open`. The runner's directory lies under the extraction's
    # ignored input prefix, as the temporary directory did, so the shims are
    # still not recorded; what a shim says is recorded through the sibling
    # file it includes.
    var shimDir = getEnv(SiblingShimDirEnv)
    let ownedShimDir = shimDir.len > 0
    if not ownedShimDir:
      var h = 2166136261u32
      for c in consumerSourceFile:
        h = h xor ord(c).uint32
        h = h * 16777619u32
      var baseName = ""
      for i in countdown(consumerSourceFile.len - 1, 0):
        let ch = consumerSourceFile[i]
        if ch.isAlphaNumeric():
          baseName.add(ch)
        elif baseName.len > 0 and baseName[^1] != '_':
          baseName.add('_')
        if baseName.len >= 30:
          break
      var revBase = ""
      for i in countdown(baseName.len - 1, 0):
        revBase.add(baseName[i])
      let consumerKey = "c_" & $h & "_" & revBase
      let shimRoot =
        when defined(reproInterfaceMode): getProjectPath()
        else: getTempDir()
      shimDir = shimRoot / "repro-sibling-shims" / consumerKey
    if not dirExists(shimDir):
      createDir(shimDir)
    for (moduleAlias, selector, siblingReproPath) in producerModules:
      let shimContent = "include \"" & siblingReproPath.replace('\\', '/') & "\"\n"
      var shimStem = "repro_sib_" & selectorModuleName(selector)
      if ownedShimDir:
        # The owned directory is emptied before every compile, so a shim
        # already there was written by this compile -- by a sibling's own
        # ``uses:`` expansion, which shares the directory. One that names a
        # DIFFERENT file (the sibling resolved the selector from its own
        # location) keeps its name, and this one takes the next free suffix,
        # in the order macro expansion reached them.
        let baseStem = shimStem
        var n = 1
        while fileExists(shimDir / (shimStem & ".nim")) and
            readFile(shimDir / (shimStem & ".nim")) != shimContent:
          inc n
          shimStem = baseStem & "_" & $n
      let shimPath = shimDir / (shimStem & ".nim")
      # Rewrite only when content differs so an unchanged sibling set does
      # not needlessly invalidate the shim's incremental-compile stamp.
      if (not fileExists(shimPath)) or readFile(shimPath) != shimContent:
        writeFile(shimPath, shimContent)
      when defined(reproDebugProducerImports):
        echo "[producer-import] alias=", moduleAlias, " selector=", selector,
          " shim=", shimPath, " -> ", siblingReproPath
      # `nim check` runs compile-time code with file writes disabled: the
      # `createDir` / `writeFile` above silently do nothing, so a consumer
      # never compiled before has no shim, and a stale one would name the
      # wrong file. The shim only exists to keep C object names apart, which a
      # check never generates, so import the module itself when the shim on
      # disk is not the one just asked for.
      let shimCurrent =
        fileExists(shimPath) and readFile(shimPath) == shimContent
      let importedModule =
        if shimCurrent: shimDir / shimStem
        else: siblingReproPath.changeFileExt("")
      if moduleAlias in dependencyOnlyAliases:
        # A catalog package named only in a dependency list: see the
        # dependency-only branch above, and the stdlib's dependency imports
        # for why the ``as <alias>`` binding is load-bearing.
        let markerName = packageMarkerName(selector)
        result.add("from \"" & importedModule.replace('\\', '/') & "\" as " &
          moduleAlias & "_dep import " & markerName & "\n")
        result.add(markerName & "()\n")
        continue
      # A catalog tool only `nativeBuildDeps:` names leaves out the names
      # the DSL itself exports (`shell`), as a stdlib one does
      # (``NativeImportExcluded``): a recipe that lists `sh` there and calls
      # the DSL's `shell(...)` must not see an ambiguous call.
      let excluded =
        if moduleAlias in nativeOnlyAliases: "package, " & NativeImportExcluded
        else: "package"
      result.add("import \"" & importedModule.replace('\\', '/') & "\" as " &
        moduleAlias & " except " & excluded & "\n")
      result.add("when compiles(" & moduleAlias &
        ".reprobuildPackageMarker()):\n")
      result.add("  " & moduleAlias & ".reprobuildPackageMarker()\n")

  # TI2 (Thin Interface Mode consumer) — emit the RESOURCE-CONTRACT accessors
  # for every resource-declaring sibling collected above, compiling the consumer
  # against the producer's CACHED interface artifact instead of re-extracting per
  # consumer. The producer's driver never crosses: the emitted source is the
  # driver-free typed wrapper + contract synthesised from the producer's lifted
  # ``InterfaceResource`` schema.
  #
  # THE FAST PATH (the TI2 production win). ``emitResourceContractAccessors`` /
  # ``resolveProducerTypedContract`` live in ``repro_cli_support`` (which imports
  # ``repro_project_dsl``, so this module cannot import them back), and lifting a
  # producer's interface ultimately SPAWNS ``nim c`` — illegal in the Nim VM. In
  # RP5a EVERY consumer ran a ``nim c -r`` generator at macro-expansion
  # (~2m/consumer). Under TI2 the emitted accessor source is CACHED next to a
  # content stamp keyed by the producer's source closure. At consumer
  # macro-expansion we recompute that stamp (pure VM file reads —
  # ``producerSourceStamp``) and:
  #
  #   * CACHE HIT (stamp matches the cached ``.stamp``): read the cached accessor
  #     ``.nim`` directly in the VM and splice it — NO subprocess, NO ``nim c``.
  #     This is the fast path a 2nd (and every subsequent) consumer of the same
  #     producer takes; the lift ran ONCE and is shared. The witness log is NOT
  #     touched, so a test can prove no generator ran.
  #
  #   * CACHE MISS (cold / producer changed): run the generator ONCE via
  #     ``staticExec``. It calls ``resolveProducerTypedContract`` — now backed by
  #     TI1's cached ``interfaceLiftPlan`` + ``liftInterfaceArtifact`` edge, so
  #     even the cold materialization is the shared, content-addressed lift, not a
  #     throwaway per-consumer extract — writes the emitted accessor source to the
  #     cache + the stamp, and appends one line to the witness log. Subsequent
  #     consumers hit the cache above.
  #
  # Nothing here imports the producer module, so its ``registerResourceProvider(
  # ... driver: …)`` module-init closure never crosses (RP5a/TI2: no closure).
  #
  # FOLLOW-UP (exec/lib unification — deferred). A sibling that declares BOTH a
  # ``resourceType`` AND an ``executable``/``library`` is routed here and the
  # ``continue`` above SKIPS the SC-9 wholesale-module import, so its exec/lib
  # typed wrappers do NOT cross alongside its resource contract. Acceptable for
  # the resource-only gate (and gosti, whose providers are resource-shaped);
  # unifying the exec/lib SC-9 path onto the same cached-artifact read is a TI2
  # follow-up (emit BOTH the accessor splice AND the module import for such a
  # sibling).
  if resourceProducerSelectors.len > 0:
    # Locate the reprobuild repo root by walking up from the consumer's source
    # file until a ``config.nims`` (next to ``reprobuild.nimble``) is found —
    # the dir whose ``config.nims`` wires the lib ``--path`` set the generator
    # compile needs. ``consumerSourceFile`` is absolute (``lineInfoObj``), so no
    # ``getCurrentDir`` is required.
    var repoRoot = ""
    block findRepoRoot:
      var dir = consumerSourceFile.parentDir
      for _ in 0 ..< 12:
        if dir.len == 0:
          break
        if fileExists(dir / "config.nims") and
            fileExists(dir / "reprobuild.nimble"):
          repoRoot = dir
          break findRepoRoot
        let parent = dir.parentDir
        if parent == dir:
          break
        dir = parent
      # OUT-OF-TREE consumer fallback (the RP5c2 shape): a consumer whose source
      # tree is NOT under the reprobuild checkout (e.g. an infra recipe) cannot
      # reach reprobuild's ``config.nims`` by walking up. Honour the standard
      # ``$REPROBUILD_REPO_ROOT`` override the interface-artifact / profile-compile
      # edges already use for out-of-tree lib-path resolution. External recipes
      # conventionally expose that same checkout as ``$REPROBUILD_SRC`` from
      # their ``config.nims``, so accept it as the compatibility fallback. The
      # generator ``nim c -r`` below then runs with ``cd <repoRoot>`` and resolves
      # ``import repro_cli_support`` via reprobuild's own ``config.nims``.
      for envName in ["REPROBUILD_REPO_ROOT", "REPROBUILD_SRC"]:
        if repoRoot.len > 0:
          break
        let envRoot = getEnv(envName)
        if envRoot.len > 0 and fileExists(envRoot / "config.nims") and
            fileExists(envRoot / "reprobuild.nimble"):
          repoRoot = envRoot
      # Daemon-hosted provider compiles intentionally carry a narrowed
      # environment, so an out-of-tree consumer cannot rely on either override
      # reaching macro expansion. The DSL module's own source location is the
      # authoritative final anchor: walk from this included file to the checkout
      # whose config declares every library path needed by the cold generator.
      if repoRoot.len == 0:
        var dir = currentSourcePath().parentDir
        for _ in 0 ..< 8:
          if dir.len == 0:
            break
          if fileExists(dir / "config.nims") and
              fileExists(dir / "reprobuild.nimble"):
            repoRoot = dir
            break
          let parent = dir.parentDir
          if parent == dir:
            break
          dir = parent
    # ``repoRoot`` above is the ENGINE's own source checkout. It has exactly one
    # legitimate job from here on: it is the working directory of the generator
    # compile and the checkout whose ``config.nims`` supplies that compile's
    # switches. It is READ from, never written to. Everything WRITTEN below is
    # anchored per selector on the project being built (see the loop).

    # A test may redirect the witness log to observe whether the generator ran.
    let witnessOverride =
      if existsEnv("REPRO_TI2_ACCESSOR_WITNESS"):
        getEnv("REPRO_TI2_ACCESSOR_WITNESS")
      else:
        ""
    # Anchor the consumer's workspace root at its own source dir so the sibling
    # ``../<selector>`` discovery in ``resolveProducerTypedContract`` finds the
    # producer (mirrors ``findSiblingProjectFile``).
    let workspaceRoot = consumerSourceFile.parentDir
    # The emitted accessors use bare ``resource(...)`` / ``ResourceRef`` from
    # ``repro_resources`` (which ``repro_project_dsl`` does NOT re-export), so
    # bring it into the consumer's scope. This is the resource RUNTIME surface,
    # NOT the producer's driver — importing it does not pull any producer
    # implementation.
    result.add("import repro_resources\n")
    for selector in resourceProducerSelectors:
      let producerLocation =
        workspaceProducerLocation(selector, consumerSourceFile)
      let producerModule = producerLocation.modulePath
      let producerRepro =
        if producerModule.len > 0: producerModule & ".nim" else: ""
      # The emitted-accessor cache is keyed by the PRODUCER, not the consumer,
      # so every consumer of the same producer shares ONE lift + ONE cached
      # splice. It is anchored on the PROJECT BEING BUILT — specifically on the
      # workspace the producer resolved under, so that every consumer sharing
      # this cache computes the same anchor. See ``dslScratchRootFor``, which
      # also records why this used to be ``<repoRoot>/build/nimcache`` and why
      # that made an engine installed from a binary cache unusable.
      let dslScratchRoot =
        dslScratchRootFor(producerLocation.workspaceRoot, consumerSourceFile)
      let cacheBase = dslScratchRoot / "resource-accessors"
      # TI2 (separate-module producer): fold the producer's DECLARED resource
      # module + its extra ``--path`` closure into the freshness stamp, so a
      # subdirectory resource-module schema edit invalidates the cached accessor
      # (a root-only stamp would miss it → serve a stale splice).
      let producerDecl = producerResourceModuleFor(selector, consumerSourceFile)
      let sourceStamp =
        if producerRepro.len > 0:
          producerSourceStamp(producerRepro, producerDecl)
        else: ""
      let stamp =
        if sourceStamp.len > 0:
          ResourceAccessorCacheVersion & ":" & sourceStamp
        else:
          ""
      let selectorKey = selectorModuleName(selector)
      let accDir = cacheBase / selectorKey
      requireDslScratchDir(accDir, dslScratchRoot, consumerSourceFile)
      let accessorCachePath = accDir / (selectorKey & ".accessors.nim")
      let stampPath = accDir / (selectorKey & ".stamp")
      # TI3: the InterfaceFingerprint (impl-EXCLUDING — TI1) the cached accessor
      # was generated against, recorded next to the accessor + stamp. It is the
      # Level-2 discriminant between a private-impl edit (fingerprint unchanged →
      # reuse the cached accessor IN PLACE) and a public-signature edit
      # (fingerprint changed → regenerate).
      let ifpPath = accDir / (selectorKey & ".ifp")
      let witnessPath =
        if witnessOverride.len > 0: witnessOverride
        else: accDir / (selectorKey & ".genlog")

      # ==== TI3 two-level accessor-cache freshness keying =====================
      # Level 1 (cheap, VM-safe, NO subprocess) — the TI2 warm fast path,
      #   unchanged: if the producer's cheap source stamp is UNCHANGED vs the
      #   sidecar AND the accessor exists → HIT, read the cached accessor. The
      #   common no-change case stays subprocess-free.
      # Level 2 (only when the source stamp CHANGED) — the producer's source
      #   genuinely changed, but it may be IMPL-ONLY. Run the generator (which
      #   drives TI1's CACHED interface-lift edge — the cheap cached lift, not a
      #   provider/impl compile) and read back its InterfaceFingerprint:
      #     * fingerprint UNCHANGED vs the ``.ifp`` sidecar → private-impl edit:
      #       the accessor content is provably identical → REUSE the existing
      #       cached accessor file WITHOUT rewriting its bytes/mtime (downstream
      #       sees NO input change → no recompile) and refresh ONLY the stamp
      #       sidecar so the next check is a Level-1 fast HIT. This is the TI3 win.
      #     * fingerprint CHANGED → public-signature edit: rewrite the accessor
      #       (new content) + record the new fingerprint + refresh the stamp →
      #       downstream recompiles.
      # ========================================================================

      # ---- Level 1: FAST PATH — cache HIT, read the cached accessor in-VM. ----
      var accessorSrc = ""
      var cacheHit = false
      if stamp.len > 0 and fileExists(accessorCachePath) and
          fileExists(stampPath) and readFile(stampPath).strip() == stamp:
        accessorSrc = readFile(accessorCachePath)
        cacheHit = true

      # ---- Level 2 / COLD: run the generator (drives the cached lift). ----
      if not cacheHit:
        let genPath = accDir / ("ti2_gen_" & selectorKey & ".nim")
        let compilerExe = getCurrentCompilerExe()
        # The generator emits a framed output: a leading ``IFP:<hex>`` line
        # carrying the producer's InterfaceFingerprint (from TI1's cached lift),
        # then the driver-free accessor source. The VM reads the fingerprint to
        # decide reuse-in-place vs regenerate WITHOUT a second lift.
        #
        # The generator crosses a process boundary, and the producer extraction
        # it runs must compile against the same reprobuild sources, and name
        # the same engine, as the compile expanding this macro. In the
        # extraction both answers come from the running image
        # (``resolveReprobuildSourceRoot``, ``publicCliImagePath``), and the
        # generator's image is a scratch binary: the arms that look beside the
        # image or at the checkout it was built in find nothing, and it would
        # name ITSELF as the engine. So hand it, as a launcher would:
        #   * the engine (``$REPRO_PUBLIC_CLI_PATH``), when this compile was
        #     given one and the variable does not already carry it;
        #   * the sources this macro was compiled from
        #     (``$REPROBUILD_SOURCE_ROOT``), which are by construction the
        #     libraries the consuming compile used -- but only when no
        #     operator override names a tree, so a stated choice still wins.
        var engineHandoff = ""
        if reproBin.len > 0:
          engineHandoff.add(
            "if getEnv(\"REPRO_PUBLIC_CLI_PATH\").len == 0:\n" &
            "  putEnv(\"REPRO_PUBLIC_CLI_PATH\", " & escape(reproBin) & ")\n")
        let dslSourceRoot = currentSourcePath().parentDir.parentDir.parentDir.
          parentDir.parentDir
        if dirExists(dslSourceRoot / "libs" / "repro_project_dsl" / "src"):
          engineHandoff.add(
            "if getEnv(\"REPROBUILD_LIBS_DIR\").len == 0 and\n" &
            "    getEnv(\"REPROBUILD_REPO_ROOT\").len == 0 and\n" &
            "    getEnv(\"REPROBUILD_SOURCE_ROOT\").len == 0:\n" &
            "  putEnv(\"REPROBUILD_SOURCE_ROOT\", " & escape(dslSourceRoot) &
            ")\n")
        let genSrc =
          "import std/os\n" &
          "import repro_cli_support\n" &
          "putEnv(\"REPRO_NIM_COMPILER\", " & escape(compilerExe) & ")\n" &
          engineHandoff &
          "let c = resolveProducerTypedContract(" & escape(selector) & ", " &
          escape(workspaceRoot) & ")\n" &
          "stdout.write(\"IFP:\" & c.interfaceFingerprint & \"\\n\")\n" &
          "stdout.write(emitResourceContractAccessors(c))\n"
        writeFile(genPath, genSrc)
        # The CWD is significant because ``config.nims`` contains sibling paths
        # relative to the repository root, so the generator compile has to be
        # composed rather than handed to ``staticExec`` bare.
        #
        # ``compileTimeShellCommand`` owns HOW that composition is spelled, and
        # it matters: this ``staticExec`` runs inside a Nim compile ACTION whose
        # ``PATH`` is exactly ``<nim>/bin:<gcc-wrapper>/bin``, and neither
        # directory holds a shell. The composition names no executable that has
        # to be searched for. See that module's header.
        #
        # HOW THE GENERATOR RESOLVES ``import repro_cli_support``. Nim discovers
        # ``config.nims`` by walking the PROJECT FILE's directory chain — not the
        # process cwd — so while the generator lived under the reprobuild
        # checkout the walk found that checkout's config and wired every lib
        # ``--path`` for free. Now that the generator lives in the scratch root
        # of the project being built, that only still holds when the project
        # happens to sit inside the engine checkout (which is the shape of this
        # repository's own fixtures). When it does not, the same wiring is handed
        # over explicitly:
        #
        #   * a wrapper ``config.nims`` staged next to the generator that
        #     ``include``s the engine checkout's own config — the mechanism
        #     ``repro_profile_compile`` already uses to compile an out-of-tree
        #     profile, and the reason that config anchors everything it must
        #     denote on ``currentSourcePath()`` rather than ``thisDir()``. It
        #     carries the ``passC``/``passL``/``define``/``undef`` switches.
        #   * every search path of THIS compile, passed as ``--path``. The
        #     wrapper cannot supply those: a relative ``switch("path", …)`` in an
        #     ``include``d config resolves against the INCLUDING config's
        #     directory, so the engine's in-tree ``libs/*/src`` entries would
        #     resolve under the scratch dir and silently not be added. The
        #     consuming compile already carries the fully-resolved set.
        let genUnderRepoRoot =
          repoRoot.len > 0 and accDir.isRelativeTo(repoRoot)
        var extraPathFlags = ""
        if not genUnderRepoRoot:
          if repoRoot.len > 0:
            let stagedConfig = accDir / "config.nims"
            let stagedContent =
              "include " & escape(
                (repoRoot / "config.nims").replace('\\', '/')) & "\n"
            if (not fileExists(stagedConfig)) or
                readFile(stagedConfig) != stagedContent:
              writeFile(stagedConfig, stagedContent)
          for searchPath in querySettingSeq(searchPaths):
            extraPathFlags.add(" --path:" & quoteShell(searchPath))
        # The generator imports `repro_cli_support`, whose `repro_core/
        # c_compiler` asks `/bin/sh -c 'command -v cc …'` at compile time for
        # the C compiler an image is built with, unless the compile names it
        # (`-d:reproBuiltCCompiler`). Every recipe compile the engine runs
        # names it (`nimCCompilerFlags`), this one included; hand the same
        # answer on, so the generator compile starts no shell either and
        # names the compiler the recipe compile was given.
        var builtCCompilerFlag = ""
        when defined(reproBuiltCCompiler):
          const handedBuiltCCompiler {.strdefine: "reproBuiltCCompiler".} = ""
          builtCCompilerFlag = " " & quoteShell("--define:reproBuiltCCompiler=" &
            handedBuiltCCompiler)
        let nimCmd =
          quoteShell(compilerExe) &
          # The generator imports `repro_cli_support`, which needs the full
          # project DSL (`repro_project_dsl/mode`). The engine's `config.nims`
          # defines that mode when it reaches this compile (by the directory
          # walk or the staged `include` above), but not when no checkout was
          # found, so the command names it itself.
          " c -r --hints:off --warnings:off --define:reproEvalMode" &
          builtCCompilerFlag &
          extraPathFlags & " " &
          "--nimcache:" & quoteShell(accDir / ("nc_" & selectorKey)) &
          " " & quoteShell(genPath)
        # The working directory has to be WRITABLE as well as config-bearing:
        # ``nim c`` drops a ``<project>_linkerArgs.txt`` beside itself in the
        # cwd. When the generator can inherit the engine checkout's config walk
        # the cwd stays there, as before; otherwise it is the generator's own
        # scratch dir, whose writability was checked above.
        let genWorkDir = if genUnderRepoRoot: repoRoot else: accDir
        let genCmd = compileTimeShellCommand(genWorkDir, nimCmd)
        let genOut = staticExec(genCmd)
        # Split the framed output: first ``IFP:<hex>`` line, then the accessor
        # source. A generator that failed / was killed returns empty/partial
        # output (``staticExec`` swallows the failure) — then ``newFingerprint``
        # stays empty and the guards below refuse to cache, so the next consumer
        # retries instead of caching a poisoned/empty result.
        #
        # The frame is looked for at the start of a LINE, not only at byte 0.
        # ``staticExec`` merges the compile's output with the program's, and
        # the compile is not always silent: ``config.nims`` reports every
        # package it could add no ``--path`` for (``reportUnresolvedPackagePath``)
        # on stdout, before the generator has run, and ``--hints:off
        # --warnings:off`` does not reach a configuration file's own ``echo``.
        # An engine installed away from its sibling checkouts always has such
        # packages, so requiring the frame at byte 0 refused every generator
        # run there although the generator itself had succeeded. Anything
        # before the first frame line is the compile's; the frame and
        # everything after it is the program's. A generator that never ran
        # still has no frame, and is still refused below.
        var newFingerprint = ""
        if genOut.len > 0:
          let frameStart =
            if genOut.startsWith("IFP:"): 0
            else:
              let at = genOut.find("\nIFP:")
              if at >= 0: at + 1 else: -1
          let nl =
            if frameStart >= 0: genOut.find('\n', frameStart) else: -1
          if nl >= 0:
            newFingerprint = genOut[frameStart + 4 ..< nl].strip()
            accessorSrc = genOut[nl + 1 .. ^1]
          else:
            error("resource accessor generation failed for '" & selector &
              "': expected an IFP frame, got:\n" & genOut.strip())
        if genOut.len == 0:
          # Empty output has two causes and they need different remedies: the
          # generator never ran (a compile that does not execute `staticExec`,
          # i.e. `nim check`), or it ran and printed nothing. Only the second
          # is a generator failure.
          if not staticExecRuns():
            error("resource accessor generation for '" & selector &
              "' did not run.\n" &
              "  cause:     " & staticExecSuppressedCause() & ".\n" &
              "             The generator is compiled and run through " &
              "`staticExec`, and no current accessor\n" &
              "             for this producer is cached in " & accDir & "\n" &
              "             (none was generated yet, or the producer changed " &
              "since).\n" &
              "  remedy:    compile the recipe once with `nim c` (or build " &
              "it with `repro build`);\n" &
              "             that caches the accessors, and `nim check` " &
              "reuses them afterwards.")
          error("resource accessor generation failed for '" & selector &
            "': the generator ran and produced no output")

        # TI3 Level-2 reuse-in-place: the producer's source changed (stamp miss)
        # but if the InterfaceFingerprint matches the ``.ifp`` sidecar the edit
        # was private-impl-only — the freshly emitted accessor is byte-identical
        # to the cached one. Do NOT rewrite the accessor file (that would bump its
        # mtime and force downstream recompiles); reuse it in place and refresh
        # ONLY the stamp so the next check is a Level-1 HIT.
        var reusedInPlace = false
        if newFingerprint.len > 0 and fileExists(accessorCachePath) and
            fileExists(ifpPath) and
            readFile(ifpPath).strip() == newFingerprint:
          accessorSrc = readFile(accessorCachePath)
          if stamp.len > 0:
            writeFile(stampPath, stamp)
          reusedInPlace = true

        # Persist the emitted source + the freshness stamp + the fingerprint so
        # the NEXT consumer of this producer takes the fast path above — but ONLY
        # when the generator actually produced accessors AND we did not reuse in
        # place. Guard on a non-empty result so a transient generation failure
        # (e.g. an OOM/timeout kill under heavy load) is retried on the next
        # consumer instead of being cached as an empty (poisoning) result.
        if not reusedInPlace and accessorSrc.strip.len > 0:
          writeFile(accessorCachePath, accessorSrc)
          if stamp.len > 0:
            writeFile(stampPath, stamp)
          if newFingerprint.len > 0:
            writeFile(ifpPath, newFingerprint)
          # Record one witness line so a test can assert how many cold
          # generations (accessor REWRITES) ran. A Level-2 reuse-in-place does
          # NOT witness — the accessor was not regenerated — which is exactly
          # what the TI3 private-impl test asserts.
          var log = ""
          if fileExists(witnessPath):
            log = readFile(witnessPath)
          writeFile(witnessPath, log & "gen " & selector & "\n")

      when defined(reproDebugProducerImports):
        result.add("# [resource-import] selector=" & selector &
          (if cacheHit: " (cache-hit)" else: " (cold)") & "\n")
      # Splice the driver-free typed surface inline.
      result.add(accessorSrc)
      result.add("\n")

proc parseInterfaceParam(node: NimNode; locations: var CliParamLocations;
                         defaultPlacement = capAfterSubcommand): CliParamDef =
  ## One ``defineCliInterface`` parameter. ``locations`` is set to where the
  ## statement and each value expression in it were written, as the
  ## compiler read them, for clispec's type checks of those expressions
  ## (``cliCommandsTypeChecks``): clispec's model records no location, so
  ## they are kept beside it, as ``parseCliModel`` keeps them for a ``cli:``
  ## block.
  let kindName = calleeName(node).normalize
  locations = CliParamLocations(at: cliLocationOf(node))
  if node.len < 2:
    error("CLI parameter requires a name", node)
  let head = parseCliTypedHead(node[1], "CLI parameter")
  result.name = if head.matched: head.name else: identText(node[1])
  result.placement = defaultPlacement
  var optionStart = 2
  case kindName
  of "pos":
    result.kind = cpkPositional
    if head.matched:
      result.nimType = head.nimType
    else:
      if node.len < 3:
        error("pos requires a type", node)
      result.nimType = node[2].repr
      optionStart = 3
    result.required = true
  of "flag":
    result.kind = cpkFlag
    if head.matched:
      result.nimType = head.nimType
    else:
      if node.len < 3:
        error("flag requires a type", node)
      result.nimType = node[2].repr
      optionStart = 3
    result.required = false
  of "boolflag":
    result.kind = cpkFlag
    result.nimType = if head.matched: head.nimType else: "bool"
    if result.nimType.normalize != "bool":
      error("boolFlag requires bool type", node[1])
    result.required = false
  else:
    error("CLI command bodies accept pos/flag/boolFlag statements", node)

  let loc = lineFile(node)
  result.ext.sourceFile = loc.file
  result.ext.sourceLine = loc.line
  for i in optionStart ..< node.len:
    let aliasValue = namedValue(node[i], "alias")
    if not aliasValue.isNil:
      result.alias = requireStrLit(aliasValue, "interface param alias")
    let requiredValue = namedValue(node[i], "required")
    if not requiredValue.isNil:
      result.required = boolLiteral(requiredValue, result.required)
    let positionValue = namedValue(node[i], "position")
    if not positionValue.isNil:
      result.position = intLiteral(positionValue, result.position)
    let roleValue = namedValue(node[i], "role")
    if not roleValue.isNil:
      result.ext.role = roleLiteral(roleValue, result.ext.role)
    let formatValue = namedValue(node[i], "format")
    if not formatValue.isNil:
      result.format = cliFormatLit(formatValue, result.format)
    let placementValue = namedValue(node[i], "placement")
    if not placementValue.isNil:
      result.placement = cliPlacementLit(placementValue, result.placement)
    let repeatedValue = namedValue(node[i], "repeated")
    if not repeatedValue.isNil:
      result.repeated = boolLiteral(repeatedValue, result.repeated)
    # The value expressions clispec keeps in the model. Recorded (not
    # ignored) so `cliCommandsTypeChecks` checks them against the
    # parameter's type: a wrong-typed one is a compile error here, as it is
    # in a package's `cli:` block.
    let defaultValue = namedValue(node[i], "default")
    if not defaultValue.isNil:
      result.default = cliExprOf(defaultValue)
      locations.default = cliExprLocationOf(defaultValue)
    let optionalValueNode = namedValue(node[i], "optionalValue")
    if not optionalValueNode.isNil:
      if result.kind != cpkFlag:
        error("optionalValue belongs on a flag", optionalValueNode)
      result.optionalValue = cliExprOf(optionalValueNode)
      locations.optionalValue = cliExprLocationOf(optionalValueNode)
    let valuesNode = namedValue(node[i], "values")
    if not valuesNode.isNil:
      if valuesNode.kind != nnkBracket or valuesNode.len == 0:
        error("values must be a non-empty list such as [a, b, c], got: " &
          valuesNode.repr, valuesNode)
      for item in valuesNode:
        result.values.add(cliExprOf(item))
        locations.values.add(cliExprLocationOf(item))
    # `implies = [<param> = <value>, ...]`, written as in a `cli:` block.
    # Whether each target is a parameter of the command is checked once the
    # command's parameters are all known (`checkInterfaceImplications`).
    let impliesNode = namedValue(node[i], "implies")
    if not impliesNode.isNil:
      if impliesNode.kind != nnkBracket or impliesNode.len == 0:
        error("implies must be a non-empty list such as [other = value], " &
          "got: " & impliesNode.repr, impliesNode)
      for item in impliesNode:
        if item.kind != nnkExprEqExpr or
            item[0].kind notin {nnkIdent, nnkSym, nnkAccQuoted}:
          error("implies entries are written <parameter> = <value>, got: " &
            item.repr, item)
        result.implies.add(CliImplication(param: identText(item[0]),
          value: cliExprOf(item[1])))
        locations.implies.add(cliExprLocationOf(item[1]))

proc checkInterfaceImplications(declared: openArray[(CliParamDef, NimNode)];
                                visible: openArray[CliParamDef];
                                scopeLabel: string) =
  ## Refuses an `implies` of a `defineCliInterface` parameter that names the
  ## parameter itself or no parameter of `visible` (the parameters its
  ## command sees), as clispec refuses one in a `cli:` block. `declared`
  ## pairs each parameter declared in the scope with its statement, where
  ## the error is reported. `cliModelTypeChecks` skips a target it cannot
  ## find, so without this a misspelt target would be silently dropped.
  for (param, stmt) in declared:
    for implication in param.implies:
      if eqIdent(implication.param, param.name):
        error("parameter '" & param.name & "': implies itself", stmt)
      var found = false
      for other in visible:
        if eqIdent(other.name, implication.param):
          found = true
          break
      if not found:
        error("parameter '" & param.name & "': implies '" &
          implication.param & "', which is not a parameter of " &
          scopeLabel, stmt)

proc dependencyPolicyLiteral(node: NimNode;
                             fallback: BuildActionDependencyPolicy):
    BuildActionDependencyPolicy =
  let text = identText(node).normalize
  case text
  of "default":
    defaultDependencyPolicy()
  of "automaticmonitor", "monitor":
    when defined(macosx) or defined(linux) or defined(windows):
      automaticMonitorPolicy()
    else:
      automaticMonitorPolicy()
  of "makedepfile":
    makeDepfilePolicy()
  of "iomonreport", "iomon":
    iomonReportPolicy("")
  else:
    fallback

proc parseInterfaceDependencyPolicy(node: NimNode;
                                    fallback = defaultDependencyPolicy()):
    BuildActionDependencyPolicy =
  if calleeName(node).normalize != "dependencypolicy" or node.len < 2:
    error("dependencyPolicy expects a policy name", node)
  result = dependencyPolicyLiteral(node[1], fallback)
  for i in 2 ..< node.len:
    let depfileValue = namedValue(node[i], "depfile")
    if not depfileValue.isNil:
      let single = requireStrLit(depfileValue, "dependencyPolicy depfile")
      if single.len > 0 and single notin result.depfiles:
        result.depfiles.add(single)
    let depfilesValue = namedValue(node[i], "depfiles")
    if not depfilesValue.isNil:
      for path in stringSeqLiteral(depfilesValue):
        if path.len > 0 and path notin result.depfiles:
          result.depfiles.add(path)
    # DA-6 — the same three clauses as `parseCommandDependencyPolicy`, and they
    # have to be here too: this is the SECOND door onto a `dependencyPolicy`
    # declaration (the artifact-level form), and a declaration honoured on one
    # door and dropped on the other is how the interest request came to differ
    # between the engine's two hosting paths in the first place.
    let captureBreadthValue = namedValue(node[i], "captureBreadth")
    if not captureBreadthValue.isNil:
      result.captureBreadth =
        parseCaptureBreadth(captureBreadthValue, result.captureBreadth)
    let captureNonDeterminismValue =
      namedValue(node[i], "captureNonDeterminism")
    if not captureNonDeterminismValue.isNil:
      result.captureBreadth =
        if boolLiteral(captureNonDeterminismValue, true): mcbFullCapture
        else: mcbOmitAmbientReads
    refuseRetiredCaptureIpc(namedValue(node[i], "captureIpc"))
    let suppressSeedValue = namedValue(node[i], "suppressMonitorShimSeed")
    if not suppressSeedValue.isNil:
      result.suppressMonitorShimSeed =
        boolLiteral(suppressSeedValue, result.suppressMonitorShimSeed)

proc parseInterfaceCommand(toolId: string; node: NimNode;
                           paramGroups: CliParamGroups;
                           commonParams: openArray[CliParamDef];
                           commonLocations: openArray[CliParamLocations];
                           defaultPolicy: BuildActionDependencyPolicy;
                           defaultNonDeterminism: NonDeterminismDecl;
                           defaultEnvPassthrough,
                             defaultEnvPassthroughRefs: seq[string];
                           defaultScratchEnv: seq[string];
                           locations: var CliCommandLocations):
    CliCommandDef =
  ## One ``call:`` or ``subcmd`` of a ``defineCliInterface``, starting with
  ## the interface's top-level flags (``commonParams``, written where
  ## ``commonLocations`` says). ``locations`` is set to where the command
  ## and each of its parameters were written, entry for entry.
  let loc = lineFile(node)
  locations = CliCommandLocations(at: cliLocationOf(node),
    params: @commonLocations)
  let head = calleeName(node).normalize
  case head
  of "call":
    result.name = ""
  of "subcmd":
    if node.len < 3:
      error("subcmd requires a string name and a body", node)
    result.name = stringLiteral(node[1])
  else:
    error("CLI interface accepts call: or subcmd \"name\": sections", node)
  result.ext.providerEntrypointId =
    if result.name.len == 0: toolId & ".call" else: toolId & "." & result.name
  result.ext.dependencyPolicy = defaultPolicy
  result.ext.nonDeterminism = defaultNonDeterminism.policy
  result.ext.nonDeterminismJustification = defaultNonDeterminism.justification
  result.ext.envPassthrough = defaultEnvPassthrough
  result.ext.envPassthroughRefs = defaultEnvPassthroughRefs
  result.ext.scratchEnv = defaultScratchEnv
  result.params = @commonParams
  result.ext.sourceFile = loc.file
  result.ext.sourceLine = loc.line
  let body = node[node.len - 1]
  # This command's own parameters with their statements, for
  # `checkInterfaceImplications` once every parameter is known.
  var declared: seq[(CliParamDef, NimNode)] = @[]
  for stmt in body:
    if calleeName(stmt).normalize == "dependencypolicy":
      result.ext.dependencyPolicy = parseInterfaceDependencyPolicy(stmt,
        result.ext.dependencyPolicy)
      continue
    refuseBareEnvPassthrough(stmt)
    if calleeName(stmt).normalize == "envpassthrough":
      # Same statement, same meaning, as in the ``package`` door
      # (``parseCliCommandExtension``): a subcommand adds to what the
      # interface's top level declared.
      parseEnvPassthroughDecl(stmt, result.ext.envPassthrough,
        result.ext.envPassthroughRefs)
      continue
    if calleeName(stmt).normalize == "scratchenv":
      # As in the ``package`` door: a subcommand adds to the top level's.
      parseScratchEnvDecl(stmt, result.ext.scratchEnv)
      continue
    if calleeName(stmt).normalize == "nondeterminism":
      # M6: same statement, same meaning, in the second parser. The two CLI
      # front ends are parallel implementations (see
      # ``parseInterfaceDependencyPolicy`` vs
      # ``parseCommandDependencyPolicy``); a declaration wired into only one
      # of them would be silently ignored in the other, which for a blessing
      # means the tool stays uncacheable with no diagnostic.
      let decl = parseNonDeterminismDecl(stmt,
        (result.ext.nonDeterminism, result.ext.nonDeterminismJustification))
      result.ext.nonDeterminism = decl.policy
      result.ext.nonDeterminismJustification = decl.justification
      continue
    # Named-Targets M0/M1: ``outputs <flag> [<flag>...]`` declares the
    # cumulative output set for this subcommand. ``defineCliInterface``
    # has no parent scope so the lexical-scope rule degenerates to
    # "every named flag must be declared at the root of the
    # interface body OR on this subcommand"; both are visible via
    # ``commonParams + result.params`` at this point.
    if calleeName(stmt).normalize == "outputs":
      if stmt.len < 2:
        error("outputs requires at least one flag name", stmt)
      # Typed-Outputs M0: ``defineCliInterface`` accepts the typed form
      # too — it lowers to the same ``TypedOutputDef`` records that the
      # ``package`` macro builds. The ``BuildEdge`` subtype emission
      # path is in ``toolActionWrapperCode`` (the package-scoped
      # wrapper); the ``defineCliInterface`` wrapper currently returns
      # a plain ``BuildActionDef`` and only records the typed entries
      # for inspection. M1 unifies the two emission paths.
      if isTypedOutputsHead(stmt):
        let td = parseTypedOutputsStatement(stmt)
        var duplicate = false
        for existing in result.ext.typedOutputs:
          if existing.fieldName == td.fieldName:
            duplicate = true
            break
        if not duplicate:
          result.ext.typedOutputs.add(td)
        continue
      var operands: seq[NimNode] = @[]
      for i in 1 ..< stmt.len:
        collectOutputsOperands(stmt[i], operands)
      if operands.len == 0:
        error("outputs requires at least one flag name", stmt)
      for operand in operands:
        if operand.kind notin {nnkIdent, nnkSym, nnkAccQuoted}:
          error("outputs expects a flag name identifier, got: " &
            operand.repr, operand)
        let flagName = identText(operand)
        var visible = false
        for param in result.params:
          if param.name == flagName:
            visible = true
            break
        if not visible:
          error("outputs: '" & flagName &
            "' is not declared at the root of this defineCliInterface " &
            "body or on this subcmd", stmt)
        if result.ext.outputFlags.find(flagName) < 0:
          result.ext.outputFlags.add(flagName)
      continue
    var stack: seq[string] = @[]
    for expandedStmt in expandCliParamGroups(stmt, paramGroups, stack):
      let name = calleeName(expandedStmt).normalize
      if name in ["pos", "flag", "boolflag"]:
        var paramLocations: CliParamLocations
        let param = parseInterfaceParam(expandedStmt, paramLocations)
        result.params.add(param)
        locations.params.add(paramLocations)
        declared.add((param, expandedStmt))
      else:
        error("CLI command bodies accept pos/flag/boolFlag statements",
          expandedStmt)
  # A subcommand's parameter may imply any parameter the subcommand sees: its
  # own and the interface's top-level flags.
  checkInterfaceImplications(declared, result.params,
    if result.name.len == 0: "call:" else: "subcmd \"" & result.name & "\"")

proc cliArgHelperName(param: CliParamDef): string =
  case param.ext.role
  of carInput:
    if param.nimType.normalize == "seq[string]": "inputArgSeq" else: "inputArg"
  of carOutput:
    if param.nimType.normalize == "seq[string]": "outputArgSeq" else: "outputArg"
  of carOrdinary:
    if param.nimType.normalize == "seq[string]": "cliArgSeq" else: "cliArg"

proc interfaceParamDefault(param: CliParamDef): string =
  if param.required:
    return ""
  nimDefault(param.nimType)

proc interfaceFormal(param: CliParamDef): string =
  result = escapeNimIdent(param.name) & ": " & param.nimType
  let defaultValue = interfaceParamDefault(param)
  if defaultValue.len > 0:
    result.add(" = " & defaultValue)

proc interfaceArgExpr(param: CliParamDef): string =
  let kindCode =
    if param.kind == cpkPositional: "cpkPositional" else: "cpkFlag"
  let valueRef = escapeNimIdent(param.name)
  cliArgHelperName(param) & "(" & escForCode(param.name) & ", " &
    valueRef & ", " & kindCode & ", " & $param.position & ", " &
    escForCode(param.alias) & ", " & $param.format & ", " &
    $param.placement & ", " & $param.repeated & ")"

proc shouldRecordCondition(param: CliParamDef): string =
  let formalRef = escapeNimIdent(param.name)
  if param.required:
    return "true"
  case param.nimType.normalize
  of "bool":
    formalRef
  of "int":
    formalRef & " != 0"
  of "seq[string]":
    formalRef & ".len > 0"
  else:
    formalRef & ".len > 0"

proc interfaceProcName(command: CliCommandDef): string =
  if command.name.len == 0:
    "`()`"
  else:
    commandProcName(command.name)

proc defineCliInterfaceCode(toolSymbol, toolId: string;
                            commands: openArray[CliCommandDef]): string =
  result = "{.experimental: \"callOperator\".}\n"
  result.add("const " & toolSymbol & "* = Tool[" & escForCode(toolId) &
    "]()\n")
  # Marker is a uniqueness sentinel queried via ``when compiles(...)`` by
  # ``usesImportCode``. Guarded so a file declaring multiple
  # ``cliInterface`` blocks (or mixing them with ``package`` blocks)
  # emits the proc exactly once.
  result.add(
    "when not declared(reprobuildPackageMarker):\n" &
    "  proc reprobuildPackageMarker*() = discard\n")
  result.add("proc " & packageMarkerName(toolId) & "*() = discard\n")
  # Typed-Outputs M1 (unification): if any command declares typed
  # outputs, emit the same ``BuildEdge`` subtype shape the package-
  # block wrapper uses so ``defineCliInterface``-driven typed-tool
  # surfaces (the in-tree ``gccCompile`` / ``nimC`` fixtures, codetracer
  # adapter packages once they migrate) carry the same per-call typed
  # field set as their ``package``-block counterparts.
  var emittedTypeBlock = false
  for command in commands:
    if command.ext.typedOutputs.len == 0:
      continue
    if not emittedTypeBlock:
      result.add("type\n")
      emittedTypeBlock = true
    let subtypeName = buildEdgeSubtypeName(toolSymbol, command.name)
    result.add(emitBuildEdgeSubtypeDecl(subtypeName, command.ext.typedOutputs))
  for command in commands:
    var formals = @["tool: Tool[" & escForCode(toolId) & "]"]
    for param in command.params:
      formals.add(interfaceFormal(param))
    formals.add("actionId = \"\"")
    formals.add("deps: openArray[string] = []")
    formals.add("after: openArray[BuildActionDef] = []")
    formals.add("extraInputs: openArray[string] = []")
    formals.add("extraOutputs: openArray[string] = []")
    formals.add("extraEnv: openArray[(string, string)] = []")
    formals.add("depfile = \"\"")
    formals.add("cacheable = true")
    # Caching-Architecture D2: see the package-block wrapper above.
    formals.add("actionCachePolicy = " &
      inputCheckPolicyCode(command.ext.inputCheckPolicy))
    formals.add("commandStatsId = \"\"")
    formals.add("dependencyPolicy = " &
      dependencyPolicyCode(command.ext.dependencyPolicy))
    let typedReturn = command.ext.typedOutputs.len > 0
    let returnType =
      if typedReturn: buildEdgeSubtypeName(toolSymbol, command.name)
      else: "BuildActionDef"
    let actionRef =
      if typedReturn: "result.action" else: "result"
    result.add("proc " & interfaceProcName(command) & "*( " &
      formals.join("; ") & "): " & returnType & " {.discardable.} =\n")
    result.add("  discard tool\n")
    result.add("  var cliArgs: seq[PublicCliArg] = @[]\n")
    for param in command.params:
      result.add("  if " & shouldRecordCondition(param) & ":\n")
      result.add("    cliArgs.add(" & interfaceArgExpr(param) & ")\n")
    result.add("  let call = publicCliCall(" & escForCode(toolId) & ", " &
      escForCode(toolId) & ", " & escForCode(command.name) & ", " &
      escForCode(command.ext.providerEntrypointId) & ", cliArgs)\n")
    result.add("  let selectedActionId = if actionId.len > 0: actionId " &
      "else: defaultToolActionId(call)\n")
    result.add("  " & actionRef &
      " = recordToolInvocation(selectedActionId, call, " &
      "deps = combineActionDeps(deps, after), extraInputs = extraInputs, " &
      "extraOutputs = extraOutputs, depfile = depfile, cacheable = cacheable, " &
      "commandStatsId = commandStatsId, actionCachePolicy = actionCachePolicy, " &
      "extraEnv = extraEnv, " &
      # M6: spliced literal, not a formal — see the identical splice in
      # ``toolActionWrapperCode`` for why the blessing must not be nameable
      # at a call site.
      "nonDeterminism = " & $command.ext.nonDeterminism & ", " &
      "nonDeterminismJustification = " &
        escForCode(command.ext.nonDeterminismJustification) & ", " &
      "dependencyPolicy = dependencyPolicy)\n")
    # The interface's environment passthrough, spliced as in
    # ``toolActionWrapperCode``.
    result.add(envPassthroughCode(actionRef,
      toolId & "." & (if command.name.len > 0: command.name else: "call"),
      command.ext.envPassthrough, command.ext.envPassthroughRefs))
    result.add(scratchEnvCode(actionRef, command.ext.scratchEnv))
    # Typed-Outputs M1: bind typed fields against the call-site flag
    # values via the shared helper (the ``package``-block wrapper uses
    # the same one).
    if typedReturn:
      result.add(emitTypedOutputBindings(command.ext.typedOutputs, actionRef))
    # Named-Targets M1: ``defineCliInterface`` has no per-tool naming
    # hook (those live on ``executable`` inside a ``package`` block),
    # and the wrapper is not bound to a package — the call site's
    # package isn't propagated through the typed-tool call protocol.
    # We still compute implicit names from the outputs flags and stamp
    # them on the edge record so the engine sees them, but we register
    # under ``toolId`` as the owning package. Callers that want a
    # proper per-package home for the export rows should declare the
    # tool inside a ``package`` block instead of using
    # ``defineCliInterface`` directly.
    #
    # Bridge the typed-return case onto the same
    # ``emitTargetNameWiring`` template by switching from a literal
    # ``result.id`` to ``<actionRef>.id``. We emit the wiring inline
    # rather than through the helper when typed outputs are present
    # because the helper hard-codes ``result.id``.
    if typedReturn:
      if command.ext.outputFlags.len > 0:
        let flagsLit = outputFlagsLiteral(command.ext.outputFlags)
        result.add("  var implicitNames = computeImplicitTargetNames(call, " &
          flagsLit & ")\n")
        result.add("  if implicitNames.len > 0:\n")
        result.add("    setRegisteredActionTargetNames(" & actionRef &
          ".id, implicitNames)\n")
        result.add("    registerImplicitTargetExports(" & actionRef &
          ".id, " & escForCode(toolId) & ", implicitNames, " &
          escForCode(command.ext.sourceFile) & ", " &
          $command.ext.sourceLine & ")\n")
    else:
      result.add(emitTargetNameWiring(
        packageNameLit = escForCode(toolId),
        outputFlags = command.ext.outputFlags,
        params = command.params,
        hookProcName = "",
        hookCallTypeRepr = "",
        sourceFileLit = escForCode(command.ext.sourceFile),
        sourceLineLit = $command.ext.sourceLine))

macro defineCliInterface*(toolSymbol: untyped;
                          toolId: static string;
                          body: untyped): untyped =
  if toolSymbol.kind notin {nnkIdent, nnkSym}:
    error("defineCliInterface expects a Nim identifier for the tool symbol",
      toolSymbol)
  var paramGroups: CliParamGroups
  for stmt in body:
    if stmt.kind == nnkTemplateDef:
      let group = collectCliParamGroup(stmt)
      paramGroups[group.name] = group.statements
  var commonParams: seq[CliParamDef] = @[]
  var commonLocations: seq[CliParamLocations] = @[]
  var defaultPolicy = defaultDependencyPolicy()
  # M6: unblessed until the interface says otherwise, with a reason.
  var defaultNonDeterminism: NonDeterminismDecl = (ndpUnblessed, "")
  var defaultEnvPassthrough, defaultEnvPassthroughRefs: seq[string]
  var defaultScratchEnv: seq[string]
  # The top-level flags with their statements, for
  # `checkInterfaceImplications`.
  var commonDeclared: seq[(CliParamDef, NimNode)] = @[]
  proc addCommonParams(stmt: NimNode) =
    var stack: seq[string] = @[]
    for expandedStmt in expandCliParamGroups(stmt, paramGroups, stack):
      let head = calleeName(expandedStmt).normalize
      if head in ["flag", "boolflag"]:
        var paramLocations: CliParamLocations
        let param = parseInterfaceParam(expandedStmt, paramLocations,
          capBeforeSubcommand)
        commonParams.add(param)
        commonLocations.add(paramLocations)
        commonDeclared.add((param, expandedStmt))
      elif head == "pos":
        error("top-level CLI parameters before subcommands must be flags",
          expandedStmt)
      else:
        error("top-level CLI interface statements accept flags, templates, " &
          "dependencyPolicy, nonDeterminism, envPassthrough, call:, or " &
          "subcmd sections",
          expandedStmt)
  for stmt in body:
    let head = calleeName(stmt).normalize
    if head in ["flag", "boolflag", "pos"]:
      addCommonParams(stmt)
    elif head.len > 0 and paramGroups.hasKey(head) and stmt.len == 1:
      addCommonParams(stmt)
    elif head == "dependencypolicy":
      defaultPolicy = parseInterfaceDependencyPolicy(stmt, defaultPolicy)
    elif head == "nondeterminism":
      defaultNonDeterminism = parseNonDeterminismDecl(stmt,
        defaultNonDeterminism)
    elif head == "envpassthrough":
      parseEnvPassthroughDecl(stmt, defaultEnvPassthrough,
        defaultEnvPassthroughRefs)
    elif head == "scratchenv":
      parseScratchEnvDecl(stmt, defaultScratchEnv)
    else:
      refuseBareEnvPassthrough(stmt)
  # A top-level flag may imply only another top-level flag, as a root
  # parameter of a `cli:` block may imply only a root parameter: every
  # subcommand inherits it, and not every subcommand sees a subcommand's own
  # parameters.
  checkInterfaceImplications(commonDeclared, commonParams,
    "the interface's top level")
  var commands: seq[CliCommandDef] = @[]
  # Where each command and its parameters were written, mirroring
  # `commands`, for clispec's type checks (`cliCommandsTypeChecks`).
  var commandLocations: seq[CliCommandLocations] = @[]
  for stmt in body:
    let head = calleeName(stmt).normalize
    case head
    of "call", "subcmd":
      var locations: CliCommandLocations
      commands.add(parseInterfaceCommand(toolId, stmt, paramGroups,
        commonParams, commonLocations, defaultPolicy, defaultNonDeterminism,
        defaultEnvPassthrough, defaultEnvPassthroughRefs, defaultScratchEnv,
        locations))
      commandLocations.add(locations)
    of "flag", "boolflag", "pos", "dependencypolicy", "nondeterminism",
        "envpassthrough", "scratchenv":
      discard
    of "":
      if stmt.kind == nnkTemplateDef:
        discard
      else:
        error("CLI interface accepts call: or subcmd \"name\": sections", stmt)
    of "policy":
      discard
    else:
      if paramGroups.hasKey(head) and stmt.len == 1:
        discard
      else:
        error("CLI interface accepts call: or subcmd \"name\": sections", stmt)
  result = newStmtList(parseStmt(defineCliInterfaceCode(
    identText(toolSymbol), toolId, commands)))
  # clispec's type checks (`cliModelTypeChecks`): a wrong-typed `default`,
  # `optionalValue`, `values` entry or `implies` value is a compile error
  # naming the parameter, as it is in a package's `cli:` block.
  result.add(cliCommandsTypeChecks(commands, commandLocations))
