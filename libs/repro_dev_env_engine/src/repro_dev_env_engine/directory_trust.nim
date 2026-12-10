## Directory trust for dev-env activation.
##
## An allow record binds a project root to a digest of its *recipe closure*:
## the project file, the local files it imports or includes, wherever the
## statement sits (found textually, transitively, below the project root),
## the dev-env lock slice and the develop-overrides file. Pulling or checking
## out a change to any of them makes the root untrusted again until
## `repro allow` is re-run, the way direnv blocks a changed `.envrc`.
##
## Both the full `repro dev-env export` and the prompt-time fast path call
## `directoryTrustState`, and so must every other implicit activation (LSP,
## MCP): see Shell-Direnv-Hook.md §"Directory Trust Gate".
##
## Record file `$XDG_CONFIG_HOME/repro/allow/<blake3(root)>`:
##   line 1: normalized absolute project root
##   line 2: `recipe=<blake3 hex of the closure>`
## A record without line 2 (written by an older `repro allow`) is stale and
## does not trust anything.
import std/[os, strutils, algorithm, sets]
from std/unicode import Rune, toUTF8
import blake3
import ./cache_key

type DirectoryTrust* = enum
  dtTrusted        ## record exists and its closure digest matches
  dtUntrusted      ## no usable record for this root
  dtRecipeChanged  ## recorded, but the recipe closure differs now

const RecipeKey = "recipe="

proc hexDigest(data: string): string =
  blake3.digest(data).toHex()

proc allowRecordPath*(projectRoot: string): string =
  getConfigDir() / "repro" / "allow" / hexDigest(projectRoot)

# The import statements of a source file
# ======================================
#
# The scan reads a file as Nim tokens, closely enough to find every
# `import`, `include` and `from` statement the compiler would see, and to
# spell each module path the way the compiler does (`getModuleName`). It
# over-approximates on purpose: every name is later kept only if it resolves
# to a file below the project root, so an extra name costs one lookup, while
# a missed one would leave a loaded file out of the closure.

type
  TokKind = enum
    tkWord   ## an identifier, a keyword or a number
    tkStr    ## a string literal; `text` is its value
    tkOp     ## a run of operator characters (`/`, `.`, `../`)
    tkPunct  ## one other character: `,` `;` brackets, a backtick
    tkLine   ## a line end
  Tok = object
    kind: TokKind
    text: string

const
  SymChars = {'a'..'z', 'A'..'Z', '0'..'9', '\x80'..'\xFF'}
  WordChars = SymChars + {'_'}
  OpChars = {'+', '-', '*', '/', '\\', '<', '>', '!', '?', '^', '.', '|',
             '=', '%', '&', '$', '@', '~', ':'}
  ImportKeywords = ["import", "include", "from"]
  MaxCodePoint = 0x10FFFF
  MaxPathLen = 4096

proc keywordOf(word: string): string =
  ## The Nim keyword `word` spells, or "". Keywords compare like
  ## identifiers: the first character exactly, the rest ignoring case and
  ## underscores, so `imPort` and `im_port` are `import` and `Import` is not.
  if word.len == 0 or word[0] notin {'a'..'z'}: return ""
  var norm = newStringOfCap(word.len)
  norm.add word[0]
  for i in 1 ..< word.len:
    if word[i] != '_': norm.add toLowerAscii(word[i])
  case norm
  of "addr", "and", "as", "asm", "bind", "block", "break", "case", "cast",
     "concept", "const", "continue", "converter", "defer", "discard",
     "distinct", "div", "do", "elif", "else", "end", "enum", "except",
     "export", "finally", "for", "from", "func", "if", "import", "in",
     "include", "interface", "is", "isnot", "iterator", "let", "macro",
     "method", "mixin", "mod", "nil", "not", "notin", "object", "of", "or",
     "out", "proc", "ptr", "raise", "ref", "return", "shl", "shr", "static",
     "template", "try", "tuple", "type", "using", "var", "when", "while",
     "xor", "yield": norm
  else: ""

proc hexValue(c: char): int =
  case c
  of '0'..'9': ord(c) - ord('0')
  of 'a'..'f': ord(c) - ord('a') + 10
  of 'A'..'F': ord(c) - ord('A') + 10
  else: -1

proc addBackslashSequence(src: string; i: var int; value: var string) =
  ## Decodes the backslash sequence (`\n`, `\x6d`, `\u{6d}`) at `src[i]`.
  inc i
  if i >= src.len: return
  let c = src[i]
  inc i
  case c
  of 'n', 'N', 'l', 'L', 'p', 'P': value.add '\n'
  of 'r', 'R', 'c', 'C': value.add '\r'
  of 't', 'T': value.add '\t'
  of 'f', 'F': value.add '\f'
  of 'v', 'V': value.add '\v'
  of 'a', 'A': value.add '\a'
  of 'b', 'B': value.add '\b'
  of 'e', 'E': value.add '\e'
  of 'x', 'X':
    var code = 0
    for _ in 1 .. 2:
      if i < src.len and hexValue(src[i]) >= 0:
        code = code * 16 + hexValue(src[i])
        inc i
    value.add chr(code)
  of 'u', 'U':
    var code = 0
    let braced = i < src.len and src[i] == '{'
    if braced: inc i
    var digits = 0
    while i < src.len and hexValue(src[i]) >= 0 and (braced or digits < 4):
      if code <= MaxCodePoint: code = code * 16 + hexValue(src[i])
      inc i
      inc digits
    if braced and i < src.len and src[i] == '}': inc i
    if code <= MaxCodePoint: value.add toUTF8(Rune(code))
  of '0'..'9':
    var code = ord(c) - ord('0')
    while i < src.len and src[i] in Digits:
      if code <= 255: code = code * 10 + ord(src[i]) - ord('0')
      inc i
    if code <= 255: value.add chr(code)
  else: value.add c

proc lexString(src: string; i: var int; raw: bool): string =
  ## The value of the string literal whose opening quote is at `src[i]`;
  ## leaves `i` after it. As in the Nim lexer, a triple-quoted literal is raw
  ## and ends at the first `"""` not followed by another quote, a raw literal
  ## writes a quote as two, and a one-line literal also ends with its line.
  if i + 2 < src.len and src[i + 1] == '"' and src[i + 2] == '"':
    i += 3
    var j = i
    while j < src.len and src[j] in {' ', '\t'}: inc j
    if j < src.len and src[j] in {'\n', '\r'}:
      i = j + (if src[j] == '\r' and j + 1 < src.len and
        src[j + 1] == '\n': 2 else: 1)
    while i < src.len:
      if src[i] == '"' and i + 2 < src.len and src[i + 1] == '"' and
          src[i + 2] == '"' and (i + 3 >= src.len or src[i + 3] != '"'):
        i += 3
        return
      result.add src[i]
      inc i
    return
  inc i
  while i < src.len:
    case src[i]
    of '"':
      if raw and i + 1 < src.len and src[i + 1] == '"':
        result.add '"'
        i += 2
      else:
        inc i
        return
    of '\n', '\r':
      return
    of '\\':
      if raw:
        result.add '\\'
        inc i
      else:
        addBackslashSequence(src, i, result)
    else:
      result.add src[i]
      inc i

proc skipBlockComment(src: string; i: var int; doc: bool) =
  ## Skips the rest of a `#[ ... ]#` comment, or of a `##[ ... ]##` one when
  ## `doc`, starting after its opening; nested openings count as in the Nim
  ## lexer.
  var nesting = 0
  while i < src.len:
    if src[i] == '#':
      if doc:
        if i + 2 < src.len and src[i + 1] == '#' and src[i + 2] == '[':
          inc nesting
      elif i + 1 < src.len and src[i + 1] == '[':
        inc nesting
    elif src[i] == ']':
      if doc:
        if i + 2 < src.len and src[i + 1] == '#' and src[i + 2] == '#':
          if nesting == 0:
            i += 3
            return
          dec nesting
      elif i + 1 < src.len and src[i + 1] == '#':
        if nesting == 0:
          i += 2
          return
        dec nesting
    inc i

proc nimTokens(src: string; asCode: bool): seq[Tok] =
  ## `src` as tokens: comments dropped, string literals decoded, character
  ## literals skipped, line ends kept. With `asCode` the text of comments
  ## and literals is read as code instead, the way a source filter such as
  ## `stdtmpl` reads `#import m`.
  # The Nim lexer skips a byte order mark at the start of a file.
  var i = if src.startsWith("\xEF\xBB\xBF"): 3 else: 0
  while i < src.len:
    let c = src[i]
    case c
    of '\n', '\r':
      result.add Tok(kind: tkLine)
      inc i
    of ' ', '\t', '\f', '\v':
      inc i
    of '#':
      if asCode:
        inc i
      elif i + 2 < src.len and src[i + 1] == '#' and src[i + 2] == '[':
        i += 3
        skipBlockComment(src, i, doc = true)
      elif i + 1 < src.len and src[i + 1] == '[':
        i += 2
        skipBlockComment(src, i, doc = false)
      else:
        while i < src.len and src[i] notin {'\n', '\r'}: inc i
    of '"':
      if asCode:
        inc i
      else:
        # Right after a symbol character the literal is raw: `r"..."`, whose
        # `r` is no part of the value, or a call such as `fmt"..."`.
        let raw = i > 0 and src[i - 1] in SymChars
        if raw and result.len > 0 and result[^1].kind == tkWord and
            result[^1].text in ["r", "R"]:
          result.setLen(result.len - 1)
        result.add Tok(kind: tkStr, text: lexString(src, i, raw))
    of '\'':
      inc i
      if not asCode:
        # A character literal, `'"'` or `'\''`: skipped, so the quote in it
        # opens no string.
        if i + 1 < src.len and src[i] != '\\' and src[i + 1] == '\'':
          i += 2
        elif i < src.len and src[i] == '\\':
          var j = i + 2
          while j < src.len and j < i + 12 and src[j] notin {'\'', '\n', '\r'}:
            inc j
          if j < src.len and src[j] == '\'': i = j + 1
    of WordChars:
      let start = i
      if c in Digits:
        # A number, with its type suffix (`1'u8`).
        while i < src.len and (src[i] in WordChars or (src[i] == '.' and
            i + 1 < src.len and src[i + 1] in Digits)):
          inc i
        if i + 1 < src.len and src[i] == '\'' and src[i + 1] in WordChars:
          inc i
          while i < src.len and src[i] in WordChars: inc i
      else:
        while i < src.len and src[i] in WordChars: inc i
      result.add Tok(kind: tkWord, text: src[start ..< i])
    of OpChars:
      let start = i
      while i < src.len and src[i] in OpChars: inc i
      result.add Tok(kind: tkOp, text: src[start ..< i])
    else:
      result.add Tok(kind: tkPunct, text: $c)
      inc i

proc isPunct(t: Tok; chars: set[char]): bool =
  t.kind == tkPunct and t.text[0] in chars

proc continuesStatement(t: Tok): bool =
  ## A token that, ending a line, carries the statement on to the next:
  ## an operator (`d /`), a comma or a keyword (`as`, `except`).
  t.kind == tkOp or t.isPunct({','}) or
    (t.kind == tkWord and keywordOf(t.text).len > 0)

proc moduleList(toks: seq[Tok]; k: int): seq[Tok] =
  ## The tokens after the keyword at `toks[k]` up to the end of its
  ## statement: a `;`, the bracket that closes an enclosing group (`(discard
  ## 0; import m)`), a line end that does not continue it, or the next
  ## import keyword (the `import` of `from m import x`). Stopping there keeps
  ## the whole scan linear.
  var depth = 0
  var j = k + 1
  while j < toks.len:
    let t = toks[j]
    case t.kind
    of tkLine:
      if depth == 0 and result.len > 0 and not continuesStatement(result[^1]):
        var n = j + 1
        while n < toks.len and toks[n].kind == tkLine: inc n
        # A following line may still carry it on (`, b` or `.b`).
        if n >= toks.len or not (toks[n].kind == tkOp or
            toks[n].isPunct({','})):
          break
    of tkWord:
      if keywordOf(t.text) in ImportKeywords: break
      result.add t
    of tkPunct:
      if t.isPunct({';'}) and depth == 0: break
      if t.isPunct({'(', '[', '{'}):
        inc depth
      elif t.isPunct({')', ']', '}'}):
        if depth == 0: break
        dec depth
      result.add t
    else:
      result.add t
    inc j

proc splitAtCommas(toks: seq[Tok]): seq[seq[Tok]] =
  ## `toks` split at the commas outside brackets.
  var depth = 0
  var cur: seq[Tok]
  for t in toks:
    if t.isPunct({'(', '[', '{'}):
      inc depth
    elif t.isPunct({')', ']', '}'}):
      dec depth
    elif t.isPunct({','}) and depth <= 0:
      result.add cur
      cur.setLen(0)
      continue
    cur.add t
  result.add cur

proc spell(path: seq[Tok]; dotsAsSlashes: bool): string =
  ## A module path as the compiler spells it: its parts written together
  ## (`d / m` is `d/m`), a string literal by its value, and `d.m` as `d/m`
  ## when `dotsAsSlashes`.
  for t in path:
    if dotsAsSlashes and t.kind == tkOp and t.text == ".": result.add '/'
    else: result.add t.text

proc addModuleNames(item: seq[Tok]; names: var seq[string]; nesting = 0) =
  ## Adds the module names one item of an import list names. A pragma
  ## (`{.all.}`) and everything from a keyword on (`as n`, `except x`) are
  ## no part of the path; a bracket group (`d/[a, m as n]`) names one
  ## module per element.
  var path: seq[Tok]
  var braces = 0
  var brackets = 0
  for t in item:
    if t.isPunct({'{'}):
      inc braces
    elif t.isPunct({'}'}):
      if braces > 0: dec braces
    elif braces == 0:
      if t.isPunct({'['}): inc brackets
      elif t.isPunct({']'}): dec brackets
      elif brackets == 0 and t.kind == tkWord and
          keywordOf(t.text).len > 0:
        break
      path.add t
  var open = -1
  for idx, t in path:
    if t.isPunct({'['}):
      open = idx
      break
  if open < 0 or nesting >= 4:
    if path.len > 0:
      names.add spell(path, dotsAsSlashes = false)
      names.add spell(path, dotsAsSlashes = true)
    return
  var close = open + 1
  var depth = 1
  while close < path.len:
    if path[close].isPunct({'['}): inc depth
    elif path[close].isPunct({']'}):
      dec depth
      if depth == 0: break
    inc close
  let prefix = path[0 ..< open]
  let suffix =
    if close + 1 < path.len: path[close + 1 .. ^1] else: newSeq[Tok]()
  if spell(prefix, false).len + spell(suffix, false).len > MaxPathLen:
    # No file has a longer path; expanding the group would only cost time.
    names.add spell(path, dotsAsSlashes = false)
    return
  for element in splitAtCommas(path[open + 1 ..< min(close, path.len)]):
    addModuleNames(prefix & element & suffix, names, nesting + 1)

proc addImportedNames(src: string; asCode: bool; names: var seq[string];
                      literalDepth = 0) =
  let toks = nimTokens(src, asCode)
  for k, t in toks:
    if t.kind == tkWord and keywordOf(t.text) in ImportKeywords:
      for item in splitAtCommas(moduleList(toks, k)):
        addModuleNames(item, names)
    elif t.kind == tkStr and literalDepth < 2:
      # Text that a macro turns into code (`parseStmt("import m")`).
      addImportedNames(t.text, false, names, literalDepth + 1)

proc importedNames(src: string): seq[string] =
  ## Module names the `import`, `include` and `from` statements of `src`
  ## name, wherever a statement sits: after `when ...:` or `else:`, after
  ## `;`, in a parenthesized statement list, in a template, with comments or
  ## pragmas inside it. The file is read a second time with comments and
  ## literals as code, which also finds statements that a source filter or
  ## a macro turns into code.
  addImportedNames(src, false, result)
  addImportedNames(src, true, result)

proc quotedOrPathTokens(source: string): seq[string] =
  ## Every path-shaped token in the file, of any length: a backstop for the
  ## module names the statement scan cannot see, such as one a template
  ## imports by parameter (`load(m)`). The caller keeps only tokens that
  ## name a local `.nim` file; a file read with `staticRead` or `slurp` is
  ## part of the closure only when it is such a file.
  var tok = ""
  for ch in source & "\n":
    if ch in {'a'..'z', 'A'..'Z', '0'..'9', '_', '.', '/', '-'}:
      tok.add ch
    else:
      if tok.len > 0: result.add tok
      tok = ""

proc localFile(projectRoot, path: string): string =
  ## `path`, normalized, when it is a file below the project root; else "".
  if not fileExists(path): return ""
  let norm = os.normalizedPath(absolutePath(path))
  # Files outside the root are not part of what a checkout can change.
  if norm.startsWith(projectRoot & DirSep): norm else: ""

proc resolveLocalModule(baseDir, projectRoot, name: string): string =
  ## A path token as a local `.nim` file next to the scanned file or at the
  ## root.
  for dir in [baseDir, projectRoot]:
    for cand in [dir / name, dir / (name & ".nim")]:
      if cand.endsWith(".nim"):
        let found = localFile(projectRoot, cand)
        if found.len > 0: return found
  ""

proc substitutePathVars(name, baseDir, projectRoot: string): string =
  ## `name` with `$config` (the importing file's directory) and
  ## `$projectdir` / `$projectpath` (taken as the project root) replaced, as
  ## the compiler substitutes them in a quoted module path, comparing the
  ## variable name without case or underscores.
  var i = 0
  while i < name.len:
    if name[i] == '$' and i + 1 < name.len:
      var j = i + 1
      let braced = name[j] == '{'
      if braced: inc j
      let start = j
      while j < name.len and name[j] in IdentChars: inc j
      let key = name[start ..< j].toLowerAscii.replace("_", "")
      if braced:
        if j < name.len and name[j] == '}': inc j
        else: j = -1
      if j > 0 and key == "config":
        result.add baseDir
        i = j
        continue
      if j > 0 and key in ["projectdir", "projectpath"]:
        result.add projectRoot
        i = j
        continue
    result.add name[i]
    inc i

proc importedFiles(baseDir, projectRoot, name: string): seq[string] =
  ## The local files the compiler can load for the module name `name`
  ## (`findModule`): next to the importing file, then on the search path,
  ## which holds the project root and is searched again in lower case. A
  ## name gets `.nim` unless it has an extension, which names the file
  ## itself (`include "rules.inc"`); such a name is tried with `.nim` too.
  if name.len == 0: return
  var tried = initHashSet[string]()
  for spelled in [name, substitutePathVars(name, baseDir, projectRoot)]:
    for dir in [baseDir, projectRoot]:
      for rel in [spelled, spelled.toLowerAscii]:
        let path = if isAbsolute(rel): rel else: dir / rel
        let files =
          if splitFile(path).ext.len > 0: @[path, path & ".nim"]
          else: @[path & ".nim"]
        for file in files:
          if tried.containsOrIncl(file): continue
          let found = localFile(projectRoot, file)
          if found.len > 0: result.add found

proc recipeClosureFiles*(projectRoot: string): seq[string] =
  ## Sorted absolute paths of the recipe's local source files.
  var seen = initHashSet[string]()
  var work: seq[string]
  let pf = canonicalProjectFilePath(projectRoot)
  if pf.len > 0: work.add(pf)
  while work.len > 0:
    let f = work.pop()
    if f in seen: continue
    seen.incl f
    var src = ""
    try: src = readFile(f)
    except CatchableError: continue
    let dir = parentDir(f)
    var found: seq[string]
    for name in toHashSet(importedNames(src)):
      found.add importedFiles(dir, projectRoot, name)
    for tok in toHashSet(quotedOrPathTokens(src)):
      found.add resolveLocalModule(dir, projectRoot, tok)
    for m in found:
      if m.len > 0 and m notin seen: work.add(m)
  # Compiler configuration next to the recipe runs code at compile time too.
  for cfg in ["config.nims", "nim.cfg", "repro.nims", "reprobuild.nims"]:
    if fileExists(projectRoot / cfg): seen.incl(projectRoot / cfg)
  for f in seen: result.add(f)
  result.sort()

proc recipeClosureDigest*(projectRoot: string): string =
  ## Hex BLAKE3 over the closure's relative paths and contents. Contents are
  ## length-prefixed so file boundaries cannot be shifted.
  var buf = ""
  for f in recipeClosureFiles(projectRoot):
    let rel = relativePath(f, projectRoot)
    let body = try: readFile(f) except CatchableError: "<unreadable>"
    buf.add("file\n" & rel & "\n" & $body.len & "\n" & body & "\n")
  buf.add("lock\n" & lockSliceFilePart(projectRoot) & "\n")
  buf.add("overrides\n" &
    fileFingerprintPart(developOverridesMetadataPath(projectRoot)) & "\n")
  hexDigest(buf)

proc writeAllowRecord*(projectRoot: string) =
  let path = allowRecordPath(projectRoot)
  createDir(parentDir(path))
  writeFile(path, projectRoot & "\n" & RecipeKey &
    recipeClosureDigest(projectRoot) & "\n")

proc directoryTrustState*(projectRoot: string): DirectoryTrust =
  let path = allowRecordPath(projectRoot)
  if not fileExists(path): return dtUntrusted
  var lines: seq[string]
  try: lines = readFile(path).splitLines()
  except CatchableError: return dtUntrusted
  if lines.len < 2 or lines[0].strip() != projectRoot or
      not lines[1].startsWith(RecipeKey):
    return dtUntrusted
  if lines[1][RecipeKey.len .. ^1].strip() == recipeClosureDigest(projectRoot):
    dtTrusted
  else:
    dtRecipeChanged
