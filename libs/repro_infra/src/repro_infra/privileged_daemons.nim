## Grants a privileged daemon makes to a service's account: polkit rules
## and D-Bus system bus policy (ReproOS Add-On Mode spec §13 decision 58,
## decided 2026-11-07 by the owner).
##
## A service whose account, or any of its groups, is named by a host
## polkit rule (``.rules`` or ``.pkla``, and polkit's administrator
## identities) or a D-Bus system policy can ask a root daemon to act for
## it, outside its own sandbox; it reaches everything. Uncertainty counts
## as naming: a file that cannot be read, a JavaScript rule this module
## cannot judge, or an include it does not follow.
##
## A polkit JavaScript rule (polkit(8), "AUTHORIZATION RULES") is judged
## not to name the account only when every result it can return is shown
## either not to grant anything or not to match the account:
##
## - ``polkit.Result.NO``/``NOT_HANDLED``/``AUTH_ADMIN``/``AUTH_ADMIN_KEEP``,
##   or their string values, and a bare ``return``, grant nothing;
## - ``polkit.Result.YES``/``AUTH_SELF``/``AUTH_SELF_KEEP`` (or ``"yes"``,
##   ``"auth_self"``, ``"auth_self_keep"``) grant, and are judged by the
##   ``if`` conditions they sit under: a top-level ``&&`` term
##   ``subject.user == "<name>"`` or ``subject.isInGroup("<name>")`` naming
##   another account excludes this one; one naming this account names it;
##   a top-level ``&&`` term that is a disjunction (``||``) all of whose
##   operands are such terms naming other accounts excludes it too, while a
##   disjunction with any other operand keeps nothing out (§13 decision 58,
##   a privileged daemon's polkit grant, amended 2026-12-02, F2). A
##   condition with ``||``, ``?:`` or ``,`` at its top level is not a
##   conjunction, and there only a whole-condition disjunction excludes;
## - an ``addAdminRule`` result, an array of ``"unix-user:<n>"`` and
##   ``"unix-group:<n>"`` identities, names an account it lists;
## - any other result expression, a ``polkit.Result`` used any other way,
##   a template string, and anything this reader cannot parse, names it;
## - so does a file this lexer cannot read: a template literal (its
##   ``${...}`` holds code), and a ``/`` whose role -- division or the
##   start of a regular expression literal -- it cannot tell from the token
##   before it (after ``}``, ``++``, ``--``, a ``do``'s ``while (...)``,
##   ``break``/``continue`` or a contextual word such as ``of``); a word
##   after ``.`` is a property name, never a keyword (F7); and so does
##   ES2015+ syntax no polkit rule needs (``class``, ``extends``,
##   ``super``, ``import``, ``export``, ``await``, ``yield``, ``async``,
##   F9; spread ``...``, ``**``, ``?.``, ``??``, ``#``, ``@``, an
##   identifier escape, Annex B's ``<!--``/``-->`` and non-ASCII outside
##   strings, F10; arrow functions are read, as their bodies are judged
##   and their ``subject`` parameter checked). A literal is
##   read whole, classes and escapes included, so a quote or ``/*`` inside
##   one starts no string or comment (A13 review round 17, F6); and so
##   does a stray ``)`` or ``]`` in a block, or statements nested deeper
##   than ``MaxStatementDepth`` (F8);
## - so does a statement this reader would not judge: a statement keyword
##   (``return``, ``if``, ``else``, ``var``, ...) past the first token of
##   an expression or of a ``return``'s value, and a label. JavaScript
##   inserts a ``;`` at a line break, so ``var x = 1`` and ``return "yes"``
##   on the next line are two statements, the second granting every caller;
##   read to its ``;`` it would be one expression (A13 review round 17,
##   finding 1).
##
## Any string literal in a rules file equal to the account's name, one of
## its groups' names, or ``unix-user:``/``unix-group:`` of them, names it.
##
## A guard reading ``subject`` excludes anything only while ``subject`` is
## the rule's own subject: the second parameter of the function passed to
## ``polkit.addRule``/``addAdminRule``, which polkit calls with the caller
## (A13 review round 7, finding 3). JavaScript lets a rule rebind that
## name, after which the guard compares the rule's own object and is true
## for every caller. So a rules file names the account, as one this reader
## cannot judge, when ``subject`` is used other than as that parameter or as
## ``subject.<member>`` read: declared (``var``/``let``/``const``, a
## ``catch`` or destructuring binding), assigned (``subject = ...``,
## ``subject.user = ...``, compound and ``++``/``--`` forms), deleted,
## passed or aliased whole, bound as another function's parameter, or
## named by a guard in a function whose parameter it is not; and when the
## file uses ``with``, ``eval``, ``Function`` or ``arguments``, any of which
## can rebind it out of sight.
##
## Sources: polkit(8) (https://www.freedesktop.org/software/polkit/docs/latest/polkit.8.html);
## pklocalauthority(8) for ``.pkla`` and ``localauthority.conf.d``
## (``Identity=``, ``AdminIdentities=``); dbus-daemon(1), "CONFIGURATION
## FILE" (``<policy user= group=>``, ``<allow user= group=>``, ``<include>``,
## ``<includedir>``).

import std/[os, strutils, sets]

import ./service_account

const DaemonMutation {.strdefine: "reproAddonMutation".} = ""
  ## ``privileged-daemons-unread`` (falsifying build): no policy is read.

const
  PolkitRuleDirs* = ["/etc/polkit-1/rules.d", "/run/polkit-1/rules.d",
    "/usr/local/share/polkit-1/rules.d", "/usr/share/polkit-1/rules.d"]
  PolkitPklaRoots* = ["/etc/polkit-1/localauthority",
    "/var/lib/polkit-1/localauthority"]
  PolkitAuthorityConfDirs* = ["/etc/polkit-1/localauthority.conf.d"]
  DbusSystemFiles* = ["/usr/share/dbus-1/system.conf",
    "/etc/dbus-1/system.conf", "/etc/dbus-1/system-local.conf"]
  DbusSystemDirs* = ["/usr/share/dbus-1/system.d", "/etc/dbus-1/system.d"]

type
  AccountNames* = object
    ## What names the account: its user (name and uid) and its gids.
    user*: string
    uid*: int
    gids*: seq[int]
    lookup*: AccountLookup

proc rootedPath(root, path: string): string =
  if root.len == 0 or root == "/": path else: root & path

proc namesUser(a: AccountNames; n: string): bool =
  if n.len == 0: return false
  if n == a.user: return true
  if n.allCharsInSet(Digits):
    try: return parseInt(n) == a.uid
    except ValueError: return true
  let u = a.lookup.uidOf(n)
  u >= 0 and u == a.uid

proc namesGroup(a: AccountNames; n: string): bool =
  if n.len == 0: return false
  if n.allCharsInSet(Digits):
    try: return parseInt(n) in a.gids
    except ValueError: return true
  let g = a.lookup.gidOf(n)
  g != UnknownId and g in a.gids

proc globMatch(pat, s: string): bool =
  ## fnmatch(3) for ``*``, ``?`` and literal characters; a bracket
  ## expression matches anything (fails closed).
  if '[' in pat: return true
  var pi, si = 0
  var star = -1
  var mark = 0
  while si < s.len:
    if pi < pat.len and (pat[pi] == '?' or pat[pi] == s[si]):
      inc pi; inc si
    elif pi < pat.len and pat[pi] == '*':
      star = pi; mark = si; inc pi
    elif star >= 0:
      pi = star + 1; inc mark; si = mark
    else: return false
  while pi < pat.len and pat[pi] == '*': inc pi
  pi == pat.len

proc identityNames(a: AccountNames; id: string): bool =
  ## ``unix-user:<n>``, ``unix-group:<n>`` or ``unix-netgroup:<n>`` (a
  ## netgroup is not resolved: it names the account).
  let s = id.strip()
  if s.startsWith("unix-user:"):
    let n = s[10 .. ^1]
    if n.contains({'*', '?', '['}): return globMatch(n, a.user)
    return namesUser(a, n)
  if s.startsWith("unix-group:"):
    let n = s[11 .. ^1]
    if n.contains({'*', '?', '['}): return true
    return namesGroup(a, n)
  if s.startsWith("unix-netgroup:"): return true
  false

proc literalNames(a: AccountNames; lit: string): bool =
  namesUser(a, lit) or namesGroup(a, lit) or identityNames(a, lit)

# --- polkit JavaScript rules ------------------------------------------------

type
  TokKind = enum tkIdent, tkString, tkTemplate, tkNumber, tkPunct, tkRegex
  Tok = object
    kind: TokKind
    text: string

const
  RegexAfterWords = ["return", "typeof", "instanceof", "in", "new",
    "delete", "void", "throw", "case", "do", "else"]
    ## Words after which a ``/`` begins a regular expression literal
    ## (ECMA-262 §12.9.5 and the "InputElementRegExp" goal symbol, §12).
  ModernSyntaxWords = ["class", "extends", "super", "import", "export",
    "await", "yield", "async"]
    ## ES2015+ declarations and operators no polkit rule needs (polkit(8)'s
    ## examples are ES5), whose operands this reader does not follow:
    ## ``class A extends /"/.constructor {}`` puts a literal where a ``/``
    ## would otherwise divide (A13 review round 17, F9). A rules file that
    ## uses one, other than as a property name (``o.class``), names the
    ## account, and a ``/`` after one is not classified.
  AmbiguousSlashWords = ["of", "yield", "await", "let", "async", "get",
    "set", "static"]
    ## Contextual words: whether a ``/`` after one divides or begins a
    ## literal depends on how the word is parsed, which this lexer does not
    ## do, so such a ``/`` makes the file unreadable (fail closed).
  ControlHeaderWords = ["if", "for", "with"]
    ## A ``)`` that closes the parenthesised header of one of these ends an
    ## expression and begins a statement: a ``/`` after it is a literal.
    ## After ``while (...)`` it is one only when the ``while`` begins a loop,
    ## not when it ends a ``do``, which this lexer does not tell apart.

proc isPropertyName(t: seq[Tok]; j: int): bool =
  ## ``t[j]`` follows a single ``.`` (a member access): a property name,
  ## never a keyword. A ``.`` that follows another ``.`` is part of a
  ## spread (``...typeof``), after which the word is an operator, not a
  ## property (A13 review round 17, F10; ``lexJs`` also refuses ``...``).
  j > 0 and t[j - 1].kind == tkPunct and t[j - 1].text == "." and
    (DaemonMutation == "polkit-es5-gate-unread" or
     not (j > 1 and t[j - 2].kind == tkPunct and t[j - 2].text == "."))

type
  SlashRole = enum srDivide, srRegex, srUnknown
  ParenKind = enum pkGroup, pkHeader, pkWhile
    ## What an open ``(`` is: a group or call, a control header, or
    ## ``while``'s header (a loop's, or a ``do``'s end).

proc slashRole(prev: seq[Tok]; closes: ParenKind): SlashRole =
  ## What a ``/`` (not ``//`` or ``/*``) after the tokens ``prev`` is
  ## (A13 review round 17, F6). Read as division where JavaScript reads a
  ## literal, a quote or a comment opener inside the literal starts a
  ## string or a comment this lexer then reads, and a ``return`` behind it
  ## is never seen; read as a literal where JavaScript divides, the code up
  ## to the next ``/`` is swallowed. So a ``/`` whose role this lexer cannot
  ## tell is neither: ``srUnknown`` makes the file unreadable.
  if prev.len == 0: return srRegex
  let t = prev[^1]
  case t.kind
  of tkString, tkTemplate, tkNumber, tkRegex: srDivide
  of tkIdent:
    when DaemonMutation != "polkit-property-name-as-keyword":
      # A word after ``.`` (``o.do``, ``o?.return``) is a property name,
      # never a keyword, and a value: a ``/`` after it divides (A13 review
      # round 17, F7). Comments never reach the token stream, so one
      # between the ``.`` and the word changes nothing here.
      if isPropertyName(prev, prev.high): return srDivide
      # ``break``/``continue``, and a label after one, end the statement
      # at a line break (automatic semicolon insertion), after which a
      # ``/`` begins a literal; without one it would divide a label. This
      # lexer keeps no line breaks, so it cannot tell.
      if t.text in ["break", "continue"] or (prev.len >= 2 and
          prev[^2].kind == tkIdent and
          prev[^2].text in ["break", "continue"] and
          not isPropertyName(prev, prev.high - 1)):
        return srUnknown
    if t.text in RegexAfterWords: srRegex
    elif t.text in AmbiguousSlashWords: srUnknown
    elif DaemonMutation != "polkit-modern-syntax-read" and
        t.text in ModernSyntaxWords: srUnknown
    else: srDivide
  of tkPunct:
    case t.text
    of ")":
      case closes
      of pkGroup: srDivide
      of pkHeader: srRegex
      of pkWhile: srUnknown
    of "]": srDivide
    of "}": srUnknown       # a block (literal follows) or an object (divides)
    of "+", "-":
      # ``a++ / b`` divides, ``a + /x/`` does not: a doubled sign is a
      # postfix (or prefix) increment this lexer does not tell apart.
      if prev.len >= 2 and prev[^2].kind == tkPunct and
          prev[^2].text == t.text: srUnknown
      else: srRegex
    else: srRegex

proc lexJs(src: string; ok: var bool): seq[Tok] =
  ok = true
  var i = 0
  var parens: seq[ParenKind]  ## what each open ``(`` is
  var closed = pkGroup        ## what the last token closed, when a ``)``
  while i < src.len:
    let c = src[i]
    if c in Whitespace: inc i; continue
    if c == '/' and i + 1 < src.len and src[i + 1] == '/':
      while i < src.len and src[i] != '\n': inc i
      continue
    if c == '/' and i + 1 < src.len and src[i + 1] == '*':
      let e = src.find("*/", i + 2)
      if e < 0: ok = false; return
      i = e + 2
      continue
    when DaemonMutation != "polkit-es5-gate-unread":
      # ES5 only (A13 review round 17, F10). Outside strings, comments and
      # regular expression literals, ES2015+ punctuation this lexer does
      # not read -- spread ``...``, ``**``, optional chaining ``?.`` and
      # ``??``, a private ``#name``, a decorator ``@`` -- an identifier
      # escape (``r\u0065turn``), Annex B's HTML-like comments ``<!--``
      # and ``-->``, and any non-ASCII byte (U+2028 ends a line, U+00A0 is
      # whitespace, to JavaScript and not to this lexer) make the file
      # unreadable: it names the account.
      if ord(c) >= 0x80 or c in {'#', '@', '\\'} or
          src.continuesWith("...", i) or src.continuesWith("**", i) or
          src.continuesWith("??", i) or src.continuesWith("<!--", i) or
          src.continuesWith("-->", i) or
          (src.continuesWith("?.", i) and
           not (i + 2 < src.len and src[i + 2] in Digits)):
        ok = false
        return
    let wasClosed = closed
    closed = pkGroup
    when DaemonMutation != "polkit-regex-hides-return":
      if c == '/':
        case slashRole(result, wasClosed)
        of srUnknown:
          ok = false
          return
        of srRegex:
          # A regular expression literal (ECMA-262 §12.9.5): up to the
          # first ``/`` outside a class and not escaped, then its flags. A
          # line break inside it is a syntax error.
          var s = ""
          var inClass = false
          inc i
          while true:
            if i >= src.len or src[i] in {'\n', '\r'}: ok = false; return
            let x = src[i]
            if x == '\\':
              if i + 1 >= src.len or src[i + 1] in {'\n', '\r'}:
                ok = false
                return
              s.add(src[i .. i + 1])
              i += 2
              continue
            if x == '[': inClass = true
            elif x == ']': inClass = false
            elif x == '/' and not inClass: break
            s.add(x)
            inc i
          inc i
          while i < src.len and src[i] in IdentChars: inc i   # flags
          result.add(Tok(kind: tkRegex, text: s))
          continue
        of srDivide: discard
      if c == '`':
        # A template literal: its ``${...}`` substitutions hold code, and
        # strings and templates nest inside them, which this lexer does not
        # follow; the file is unreadable (fail closed).
        ok = false
        return
    if c in {'"', '\''}:
      var s = ""
      inc i
      while i < src.len and src[i] != c:
        if src[i] == '\\':
          if i + 1 >= src.len: ok = false; return
          s.add(src[i + 1])     # an escape keeps the character it escapes
          i += 2
          continue
        if src[i] == '\n': ok = false; return
        s.add(src[i]); inc i
      if i >= src.len: ok = false; return
      inc i
      result.add(Tok(kind: tkString, text: s))
      continue
    if c == '`':
      result.add(Tok(kind: tkTemplate, text: ""))
      let e = src.find('`', i + 1)
      if e < 0: ok = false; return
      i = e + 1
      continue
    if c in IdentStartChars or c == '$':
      var s = ""
      while i < src.len and (src[i] in IdentChars or src[i] == '$'):
        s.add(src[i]); inc i
      result.add(Tok(kind: tkIdent, text: s))
      continue
    if c in Digits:
      var s = ""
      while i < src.len and src[i] in IdentChars + {'.'}:
        s.add(src[i]); inc i
      result.add(Tok(kind: tkNumber, text: s))
      continue
    # Multi-character operators this reader needs to tell apart.
    var op = $c
    for cand in ["===", "!==", "==", "!=", "&&", "||", "=>"]:
      if src.continuesWith(cand, i):
        op = cand
        break
    if op == "(":
      # ``o.if(1)`` calls a method named ``if``: a header only when the
      # word is a keyword, not a property name (F7).
      let w = if result.len > 0 and result[^1].kind == tkIdent and
                 (DaemonMutation == "polkit-property-name-as-keyword" or
                  not isPropertyName(result, result.high)):
                result[^1].text else: ""
      parens.add(if w in ControlHeaderWords: pkHeader
                 elif w == "while": pkWhile
                 else: pkGroup)
    elif op == ")":
      if parens.len > 0: closed = parens.pop()
    result.add(Tok(kind: tkPunct, text: op))
    i += op.len

type JsReader = object
  t: seq[Tok]
  i: int
  a: AccountNames
  why: string           ## set: the rules name the account (or uncertain)
  depth: int            ## statements being read, one inside another

const MaxStatementDepth = 200
  ## Statements nested deeper than this are not read (the file names the
  ## account): the reader recurses once per level, and a file of nothing
  ## but ``{`` must not exhaust its stack.

proc at(r: JsReader; s: string): bool =
  r.i < r.t.len and r.t[r.i].kind in {tkPunct, tkIdent} and r.t[r.i].text == s

proc fail(r: var JsReader; why: string) =
  if r.why.len == 0: r.why = why

proc skipBalanced(r: var JsReader; open, close: string): seq[Tok] =
  ## The tokens between ``open`` (at ``r.i``) and its ``close``.
  var depth = 0
  while r.i < r.t.len:
    let k = r.t[r.i]
    if k.kind == tkPunct and k.text == open:
      inc depth
      if depth == 1: inc r.i; continue
    elif k.kind == tkPunct and k.text == close:
      dec depth
      if depth == 0:
        inc r.i
        return
    result.add(k)
    inc r.i
  r.fail("unbalanced " & open & close)

const
  NonGrantResults = ["NO", "NOT_HANDLED", "AUTH_ADMIN", "AUTH_ADMIN_KEEP"]
  GrantResults = ["YES", "AUTH_SELF", "AUTH_SELF_KEEP"]

proc splitTop(ts: seq[Tok]; sep: string): seq[seq[Tok]] =
  var depth = 0
  var cur: seq[Tok]
  for k in ts:
    if k.kind == tkPunct and k.text in ["(", "[", "{"]: inc depth
    elif k.kind == tkPunct and k.text in [")", "]", "}"]: dec depth
    if depth == 0 and k.kind == tkPunct and k.text == sep:
      result.add(cur)
      cur = @[]
    else:
      cur.add(k)
  result.add(cur)

proc stripParens(ts: seq[Tok]): seq[Tok] =
  result = ts
  while result.len >= 2 and result[0].text == "(" and result[^1].text == ")":
    # Only when the outer pair encloses everything.
    var depth = 0
    var whole = true
    for j, k in result:
      if k.kind == tkPunct and k.text == "(": inc depth
      elif k.kind == tkPunct and k.text == ")":
        dec depth
        if depth == 0 and j < result.len - 1: whole = false
    if not whole: break
    result = result[1 .. ^2]

proc subjectTerm(ts: seq[Tok]; name: var string): bool =
  ## ``subject.user ==|=== "<n>"`` (either side) or
  ## ``subject.isInGroup("<n>")``.
  let t = stripParens(ts)
  if t.len == 5 and t[0].text == "subject" and t[1].text == "." and
      t[2].text == "user" and t[3].text in ["==", "==="] and t[4].kind == tkString:
    name = "unix-user:" & t[4].text
    return true
  if t.len == 5 and t[4].text == "user" and t[3].text == "." and
      t[2].text == "subject" and t[1].text in ["==", "==="] and t[0].kind == tkString:
    name = "unix-user:" & t[0].text
    return true
  if t.len == 6 and t[0].text == "subject" and t[1].text == "." and
      t[2].text == "isInGroup" and t[3].text == "(" and t[4].kind == tkString and
      t[5].text == ")":
    name = "unix-group:" & t[4].text
    return true
  false

proc hasTopLevel(ts: seq[Tok]; ops: openArray[string]): bool =
  ## Whether one of ``ops`` sits in ``ts`` outside every bracket.
  var depth = 0
  for k in ts:
    if k.kind == tkPunct and k.text in ["(", "[", "{"]: inc depth
    elif k.kind == tkPunct and k.text in [")", "]", "}"]: dec depth
    elif depth == 0 and k.kind == tkPunct and k.text in ops: return true

proc conjunctionTerms(cond: seq[Tok]): seq[seq[Tok]] =
  ## The top-level ``&&`` terms of an ``if`` condition, each of which must
  ## hold for the guarded result. A condition is a conjunction only when no
  ## operator that binds more loosely than ``&&`` sits at its top level:
  ## ``||``, ``?:`` (and ``??``, which this lexer splits into ``?``) and
  ## ``,`` (https://developer.mozilla.org/en-US/docs/Web/JavaScript/Reference/Operators/Operator_precedence).
  ## ``a && b || c`` is ``(a && b) || c``, true for every caller when ``c``
  ## is, so splitting it at ``&&`` would let ``a`` exclude what ``c``
  ## grants (A13 F2 audit). A condition that is one disjunction is a single
  ## term, judged as a whole by ``excludingDisjunction``; any other such
  ## condition has no term, and so excludes nothing.
  let c = stripParens(cond)
  when DaemonMutation != "guard-loose-operators-split":
    if hasTopLevel(c, ["?", ","]): return
    if hasTopLevel(c, ["||"]): return @[c]
  splitTop(c, "&&")

type DisjunctionVerdict = enum
  dxNone      ## not an excluding disjunction: it keeps nothing out
  dxExcludes  ## every operand names another account
  dxNames     ## an operand names this account

proc excludingDisjunction(a: AccountNames; term: seq[Tok];
                          named: var string): DisjunctionVerdict =
  ## A guard term that is a disjunction (``||``) of excluding subject terms
  ## -- ``subject.user == "<other>"`` or ``subject.isInGroup("<other
  ## group>")`` -- excludes the account: whichever operand holds, the
  ## caller is another account, so the polkit grant does not reach this one
  ## (§13 decision 58 as amended 2026-12-02, the owner's F2 answer; packagekit's rule on ubuntu-26.04 grants
  ## ``(subject.isInGroup("wheel") || subject.isInGroup("sudo"))``). An
  ## operand naming this account names it (``named``); any other operand,
  ## a nested disjunction among them, keeps nothing out (fail closed).
  let d = splitTop(stripParens(term), "||")
  if d.len < 2: return dxNone
  when DaemonMutation == "polkit-disjunction-unread":
    # FALSIFYING MUTATION: the reading before F2 -- only a top-level
    # ``&&`` term excludes, so a disjunction keeps nothing out.
    return dxNone
  var others = 0
  for op in d:
    var n: string
    if not subjectTerm(op, n): continue
    if identityNames(a, n):
      named = n
      return dxNames
    inc others
  if others == d.len: dxExcludes else: dxNone

proc judgeReturn(r: var JsReader; expr: seq[Tok]; guards: seq[seq[Tok]]) =
  let e = stripParens(expr)
  if e.len == 0: return
  if e.len == 1 and e[0].kind == tkString:
    let v = e[0].text
    if v in ["no", "not_handled", "auth_admin", "auth_admin_keep"]: return
    if v notin ["yes", "auth_self", "auth_self_keep"]:
      r.fail("a rule returns " & v)
      return
  elif e.len == 5 and e[0].text == "polkit" and e[1].text == "." and
      e[2].text == "Result" and e[3].text == ".":
    if e[4].text in NonGrantResults: return
    if e[4].text notin GrantResults:
      r.fail("a rule returns polkit.Result." & e[4].text)
      return
  elif e.len >= 2 and e[0].text == "[" and e[^1].text == "]":
    # addAdminRule: a list of identities.
    for part in splitTop(e[1 .. ^2], ","):
      if part.len != 1 or part[0].kind != tkString:
        r.fail("an administrator rule returns a computed identity")
        return
      if identityNames(r.a, part[0].text):
        r.fail("an administrator rule names " & part[0].text)
        return
    return
  else:
    r.fail("a rule returns a value this check does not judge")
    return
  # A grant: excluded only by a guard term naming another account.
  for g in guards:
    for term in conjunctionTerms(g):
      var n: string
      if subjectTerm(term, n):
        if identityNames(r.a, n):
          r.fail("a rule grants " & n)
          return
        return                     # this grant is another account's
      var named: string
      case excludingDisjunction(r.a, term, named)
      of dxExcludes: return        # every operand is another account
      of dxNames:
        r.fail("a rule grants " & named)
        return
      of dxNone: discard
  r.fail("a rule grants a result its conditions do not keep from this account")

proc statement(r: var JsReader; guards: seq[seq[Tok]])

proc block0(r: var JsReader; guards: seq[seq[Tok]]) =
  ## ``{`` statements ``}``.
  inc r.i
  while r.i < r.t.len and not r.at("}") and r.why.len == 0:
    let before = r.i
    r.statement(guards)
    when DaemonMutation != "polkit-block-no-progress":
      if r.i == before and r.why.len == 0:
        # A stray ``)`` or ``]``: no statement starts there, and reading
        # it again would never end (A13 review round 17, F8).
        r.fail("a rules file this check cannot parse")
        return
  if r.why.len > 0: return
  if r.i >= r.t.len:
    r.fail("unbalanced {}")
    return
  inc r.i

proc functionBody(r: var JsReader) =
  ## After ``function [name] (params)`` or ``(params) =>``: a body that may
  ## run under no condition of the code around it.
  if r.at("{"): r.block0(@[])
  else:
    var expr: seq[Tok]
    var depth = 0
    while r.i < r.t.len:
      let k = r.t[r.i]
      if depth == 0 and k.kind == tkPunct and k.text in [",", ")", ";", "}"]: break
      if k.kind == tkPunct and k.text in ["(", "[", "{"]: inc depth
      if k.kind == tkPunct and k.text in [")", "]", "}"]: dec depth
      expr.add(k)
      inc r.i
    r.judgeReturn(expr, @[])

const StatementKeywords = ["return", "if", "else", "for", "while", "do",
  "switch", "case", "default", "try", "catch", "finally", "throw", "break",
  "continue", "var", "let", "const", "with", "debugger", "class", "import",
  "export"]
  ## Words that begin a statement, or a clause of one (ECMA-262,
  ## "Statements and Declarations"). This reader takes an expression to run
  ## until ``;`` or ``}``, but JavaScript inserts a ``;`` at a line break
  ## (automatic semicolon insertion, ECMA-262 §12.10), and a label or a
  ## method body puts statements inside what reads as one expression. One of
  ## these words past an expression's first token is therefore a statement
  ## this reader did not judge -- ``var x = 1\n return "yes"`` grants every
  ## caller -- and names the account (§13 decision 58, A13 review round 17).

proc keywordInExpression(t: seq[Tok]; j, start: int): bool =
  ## ``t[j]`` is a statement keyword that is not the expression's first
  ## token (``start``) and not a property name (``x.return``).
  when DaemonMutation == "polkit-statement-in-expression-unread":
    # FALSIFYING MUTATION: round 16's reading -- an expression is skipped
    # to its ``;`` or ``}`` whatever statements it swallows.
    return false
  t[j].kind == tkIdent and t[j].text in StatementKeywords and j != start and
    not (j > 0 and t[j - 1].kind == tkPunct and t[j - 1].text == ".")

proc expression(r: var JsReader; stops: openArray[string]) =
  ## Skip an expression up to a stop token at depth 0, reading every
  ## function literal inside it. A statement keyword after its first token,
  ## or a ``:`` at depth 0 that closes no ``?`` (a label), names the
  ## account: it is a statement this reader does not judge.
  var depth = 0
  var ternaries = 0
  let start = r.i
  while r.i < r.t.len and r.why.len == 0:
    let k = r.t[r.i]
    if depth == 0 and k.kind == tkPunct and k.text in stops: return
    if keywordInExpression(r.t, r.i, start):
      r.fail("a statement (" & k.text & ") inside an expression")
      return
    if depth == 0 and k.kind == tkPunct and k.text == "?": inc ternaries
    if depth == 0 and k.kind == tkPunct and k.text == ":":
      when DaemonMutation != "polkit-statement-in-expression-unread":
        if ternaries == 0:
          r.fail("a labelled statement")
          return
      dec ternaries
    if k.kind == tkTemplate:
      r.fail("a template string")
      return
    if k.kind == tkIdent and k.text == "function":
      inc r.i
      if r.i < r.t.len and r.t[r.i].kind == tkIdent: inc r.i
      if not r.at("("):
        r.fail("a function without parameters")
        return
      discard r.skipBalanced("(", ")")
      if not r.at("{"):
        r.fail("a function without a body")
        return
      r.functionBody()
      continue
    if k.kind == tkPunct and k.text == "=>":
      inc r.i
      r.functionBody()
      continue
    if k.kind == tkIdent and k.text == "polkit" and r.i + 2 < r.t.len and
        r.t[r.i + 2].text == "Result":
      # polkit.Result outside a return: aliased or computed.
      r.fail("polkit.Result used outside a return")
      return
    if k.kind == tkPunct and k.text in ["(", "[", "{"]: inc depth
    if k.kind == tkPunct and k.text in [")", "]", "}"]:
      if depth == 0: return
      dec depth
    inc r.i

proc statement(r: var JsReader; guards: seq[seq[Tok]]) =
  if r.i >= r.t.len: return
  if r.depth >= MaxStatementDepth:
    r.fail("statements nested deeper than this check reads")
    return
  inc r.depth
  defer: dec r.depth
  let k = r.t[r.i]
  when DaemonMutation != "polkit-statement-in-expression-unread":
    if k.kind == tkIdent and k.text notin ["case", "default"] and
        r.i + 1 < r.t.len and r.t[r.i + 1].kind == tkPunct and
        r.t[r.i + 1].text == ":":
      r.fail("a labelled statement")
      return
  if k.kind == tkPunct and k.text == "{":
    r.block0(guards)
  elif k.kind == tkPunct and k.text == ";":
    inc r.i
  elif k.kind == tkIdent and k.text == "if":
    inc r.i
    if not r.at("("):
      r.fail("if without a condition")
      return
    let start = r.i
    let cond = r.skipBalanced("(", ")")
    # The condition itself may hold function literals.
    let after = r.i
    r.i = start + 1
    r.expression([")"])
    r.i = after
    r.statement(guards & @[cond])
    if r.at("else"):
      inc r.i
      r.statement(guards)
  elif k.kind == tkIdent and k.text == "return":
    inc r.i
    var expr: seq[Tok]
    var depth = 0
    while r.i < r.t.len:
      let x = r.t[r.i]
      if depth == 0 and x.kind == tkPunct and x.text in [";", "}"]: break
      if x.kind == tkPunct and x.text in ["(", "[", "{"]: inc depth
      if x.kind == tkPunct and x.text in [")", "]", "}"]: dec depth
      if x.kind == tkIdent and x.text in ["function"] or
          (x.kind == tkPunct and x.text == "=>"):
        r.fail("a rule returns a function")
        return
      if keywordInExpression(r.t, r.i, -1):
        r.fail("a statement (" & x.text & ") inside a return")
        return
      expr.add(x)
      inc r.i
    if r.at(";"): inc r.i
    r.judgeReturn(expr, guards)
  elif k.kind == tkIdent and k.text in ["for", "while", "switch", "with"]:
    inc r.i
    if r.at("("):
      let start = r.i
      discard r.skipBalanced("(", ")")
      let after = r.i
      r.i = start + 1
      r.expression([")"])
      r.i = after
    r.statement(guards)
  elif k.kind == tkIdent and k.text in ["do", "try", "finally", "else"]:
    inc r.i
    r.statement(guards)
  elif k.kind == tkIdent and k.text == "catch":
    inc r.i
    if r.at("("): discard r.skipBalanced("(", ")")
    r.statement(guards)
  elif k.kind == tkIdent and k.text in ["case", "default"]:
    r.expression([":"])
    if r.at(":"): inc r.i
  elif k.kind == tkIdent and k.text == "function":
    r.expression([";", "}"])
    if r.at(";"): inc r.i
  else:
    r.expression([";", "}"])
    if r.at(";"): inc r.i

const AssignOps = ["=", "+", "-", "*", "/", "%", "&", "|", "^", "<", ">", "?"]
  ## A punctuation token after ``subject.<member>`` that may begin an
  ## assignment (``=``, or the first character of ``+=``, ``<<=``, ``??=``
  ## and the rest, which this lexer splits) or an increment. Comparisons
  ## (``==``, ``===``, ``!=``, ``!==``) are single tokens and stay reads;
  ## anything here that is not one of those is refused, which also refuses
  ## arithmetic on a member -- never needed by a guard this reader takes.

proc paramList(t: seq[Tok]; open: int): seq[seq[Tok]] =
  ## The comma-separated parameters of the list whose ``(`` is ``t[open]``.
  var depth = 0
  var cur: seq[Tok]
  var j = open
  while j < t.len:
    let k = t[j]
    if k.kind == tkPunct and k.text in ["(", "[", "{"]:
      inc depth
      if depth == 1: inc j; continue
    elif k.kind == tkPunct and k.text in [")", "]", "}"]:
      dec depth
      if depth == 0:
        result.add(cur)
        return
    if depth == 1 and k.kind == tkPunct and k.text == ",":
      result.add(cur)
      cur = @[]
    else:
      cur.add(k)
    inc j

proc closesAt(t: seq[Tok]; open: int): int =
  ## The index of the token closing the bracket at ``t[open]``, or -1.
  var depth = 0
  for j in open ..< t.len:
    if t[j].kind == tkPunct and t[j].text in ["(", "[", "{"]: inc depth
    elif t[j].kind == tkPunct and t[j].text in [")", "]", "}"]:
      dec depth
      if depth == 0: return j
  -1

proc opensAt(t: seq[Tok]; close: int): int =
  ## The index of the token opening the bracket closed at ``t[close]``.
  var depth = 0
  var j = close
  while j >= 0:
    if t[j].kind == tkPunct and t[j].text in [")", "]", "}"]: inc depth
    elif t[j].kind == tkPunct and t[j].text in ["(", "[", "{"]:
      dec depth
      if depth == 0: return j
    dec j
  -1

proc isRuleCallback(t: seq[Tok]; start: int): bool =
  ## ``t[start]`` begins a function passed straight to ``polkit.addRule(``
  ## or ``polkit.addAdminRule(`` as its only argument.
  start >= 4 and t[start - 1].text == "(" and
    t[start - 2].text in ["addRule", "addAdminRule"] and
    t[start - 3].text == "." and t[start - 4].text == "polkit"

proc subjectBindingProblem(t: seq[Tok]): string =
  ## Why ``subject`` in this rules file may not be the rule's subject, or
  ## "" (see the module comment, A13 review round 7, finding 3).
  when DaemonMutation == "polkit-subject-rebind-trusted":
    # FALSIFYING MUTATION: round 6's reading -- every ``subject`` is the
    # rule's subject, whatever the rule binds to the name.
    return ""
  var params = initHashSet[int]()      # token indices that are parameters
  var ruleBodies: seq[(int, int)]      # callbacks taking subject: their span
  for j, k in t:
    if k.kind != tkIdent: continue
    if k.text in ["with", "eval", "Function", "arguments"]:
      return "a rules file using " & k.text
    var open = -1
    var start = j
    if k.text == "function":
      open = j + 1
      if open < t.len and t[open].kind == tkIdent: inc open
      if open >= t.len or t[open].text != "(": continue
    elif k.kind == tkIdent and j + 1 < t.len and t[j + 1].text == "=>":
      # ``subject => ...``: a single bare parameter.
      if k.text == "subject":
        return "a function whose parameter is subject, not a rule's"
      continue
    else:
      continue
    let ps = paramList(t, open)
    let close = closesAt(t, open)
    for pi, p in ps:
      for q in p:
        if q.kind == tkIdent and q.text == "subject":
          if not (isRuleCallback(t, start) and pi == 1 and p.len == 1):
            return "a function binds subject other than as its rule's " &
              "second parameter"
          ruleBodies.add((start, closesAt(t, start - 1)))
    for q in open .. max(open, close):
      params.incl(q)
  # Arrow functions with a parenthesised list: ``(a, subject) => ...``.
  for j, k in t:
    if k.kind == tkPunct and k.text == "=>" and j > 0 and t[j - 1].text == ")":
      let open = opensAt(t, j - 1)
      if open < 0: return "an arrow function this check cannot read"
      let ps = paramList(t, open)
      for pi, p in ps:
        for q in p:
          if q.kind == tkIdent and q.text == "subject":
            if not (isRuleCallback(t, open) and pi == 1 and p.len == 1):
              return "a function binds subject other than as its rule's " &
                "second parameter"
            ruleBodies.add((open, closesAt(t, open - 1)))
      for q in open .. j - 1: params.incl(q)
  for j, k in t:
    if k.kind != tkIdent or k.text != "subject" or j in params: continue
    if j > 0 and t[j - 1].text == ".": continue      # x.subject: a property
    if j > 0 and t[j - 1].text in ["var", "let", "const"]:
      return "a rule declares subject"
    if j > 0 and t[j - 1].text == "delete":
      return "a rule deletes subject"
    if j > 1 and t[j - 1].text in ["+", "-"] and t[j - 2].text == t[j - 1].text:
      return "a rule assigns subject"
    if j + 2 >= t.len or t[j + 1].text != "." or t[j + 2].kind != tkIdent:
      return "a rule uses subject other than by reading a member"
    let after = j + 3
    if after < t.len and t[after].kind == tkPunct and
        t[after].text in AssignOps:
      return "a rule assigns subject." & t[j + 2].text
    # Read inside a rule callback that takes it; elsewhere ``subject`` is
    # not the caller.
    var inside = false
    for (lo, hi) in ruleBodies:
      if hi >= 0 and j > lo and j < hi: inside = true
    if not inside:
      return "a rule reads subject outside a rule that takes it"
  ""

proc polkitRulesNames*(src: string; a: AccountNames): string =
  ## Why a polkit ``.rules`` file names the account, or "".
  var ok: bool
  let toks = lexJs(src, ok)
  if not ok: return "a rules file this check cannot read"
  when DaemonMutation != "polkit-modern-syntax-read":
    for j, k in toks:
      if k.kind == tkIdent and k.text in ModernSyntaxWords and
          not isPropertyName(toks, j):
        return "a rules file using " & k.text & " (F9)"
  let binding = subjectBindingProblem(toks)
  if binding.len > 0: return binding
  for k in toks:
    if k.kind == tkString and literalNames(a, k.text):
      return "names \"" & k.text & "\""
  var r = JsReader(t: toks, a: a)
  while r.i < r.t.len and r.why.len == 0:
    let before = r.i
    r.statement(@[])
    if r.i == before:
      inc r.i                       # a stray closing token
      r.fail("a rules file this check cannot parse")
  r.why

# --- .pkla, localauthority.conf.d, D-Bus ------------------------------------

proc iniIdentitiesName(src: string; keys: openArray[string]; a: AccountNames): string =
  for raw in src.splitLines():
    let l = raw.strip()
    if l.len == 0 or l[0] in {'#', ';', '['}: continue
    let eq = l.find('=')
    if eq <= 0: continue
    let k = l[0 ..< eq].strip()
    if k notin keys: continue
    for id in l[eq + 1 .. ^1].split(';'):
      if id.strip().len > 0 and identityNames(a, id):
        return k & "=" & id.strip()
  ""

proc xmlAttr(tag, name: string; vals: var seq[string]) =
  var i = 0
  while true:
    let j = tag.find(name, i)
    if j < 0: return
    i = j + name.len
    if j > 0 and tag[j - 1] notin Whitespace: continue
    var k = i
    while k < tag.len and tag[k] in Whitespace: inc k
    if k >= tag.len or tag[k] != '=': continue
    inc k
    while k < tag.len and tag[k] in Whitespace: inc k
    if k >= tag.len or tag[k] notin {'"', '\''}: continue
    let q = tag[k]
    let e = tag.find(q, k + 1)
    if e < 0: return
    vals.add(tag[k + 1 ..< e])
    i = e + 1

proc dbusFileNames(src, path: string; a: AccountNames; scanned: HashSet[string];
                   root: string): string =
  ## Why a D-Bus configuration file names the account, or "".
  var i = 0
  while true:
    let lt = src.find('<', i)
    if lt < 0: return ""
    if src.continuesWith("<!--", lt):
      let e = src.find("-->", lt)
      if e < 0: return "an unterminated comment in " & path
      i = e + 3
      continue
    let gt = src.find('>', lt)
    if gt < 0: return "an unterminated element in " & path
    let tag = src[lt + 1 ..< gt]
    i = gt + 1
    let name = tag.strip().split({' ', '\t', '\n', '/'})[0]
    if name in ["include", "includedir"]:
      let ce = src.find("</" & name, gt)
      if ce < 0: return "an unterminated " & name & " in " & path
      if "if_selinux_enabled" in tag:
        # SELinux's own context associations (dbus-daemon(1), "include"):
        # read only when SELinux is enabled, and they name no account.
        i = ce
        continue
      var target = src[gt + 1 ..< ce].strip()
      if not target.startsWith("/"): target = parentDir(path) / target
      target = normalizedPath(target)
      if target notin scanned:
        return "an " & name & " of " & target & " this check does not read"
      i = ce
      continue
    if name notin ["policy", "allow", "deny"]: continue
    var users, groups: seq[string]
    xmlAttr(tag, "user", users)
    xmlAttr(tag, "group", groups)
    for u in users:
      # ``<allow user="*"/>`` lets anyone connect, which is the bus's
      # default; a ``<policy user="*">`` grants to everyone.
      if u == "*" and name != "policy": continue
      if u == "*" or namesUser(a, u):
        return "<" & name & " user=\"" & u & "\"> in " & path
    for g in groups:
      if g == "*" and name != "policy": continue
      if g == "*" or namesGroup(a, g):
        return "<" & name & " group=\"" & g & "\"> in " & path

proc privilegedDaemonGrant*(a: AccountNames; root = "/"): string =
  ## Why a host polkit rule or D-Bus system policy names the account (or
  ## cannot be shown not to), or "" (spec §13 decision 58).
  when DaemonMutation == "privileged-daemons-unread":
    return ""
  for d in PolkitRuleDirs:
    let full = rootedPath(root, d)
    if not dirExists(full): continue
    for kind, f in walkDir(full):
      if not f.endsWith(".rules"): continue
      var src = ""
      try: src = readFile(f)
      except IOError, OSError: return "the polkit rule " & f & " cannot be read"
      let why = polkitRulesNames(src, a)
      if why.len > 0: return "the polkit rule " & d / f.extractFilename & ": " & why
  for d in PolkitPklaRoots:
    let full = rootedPath(root, d)
    if not dirExists(full): continue
    for f in walkDirRec(full):
      if not f.endsWith(".pkla"): continue
      var src = ""
      try: src = readFile(f)
      except IOError, OSError: return "the polkit authority " & f & " cannot be read"
      let why = iniIdentitiesName(src, ["Identity"], a)
      if why.len > 0: return "the polkit authority " & f & ": " & why
  for d in PolkitAuthorityConfDirs:
    let full = rootedPath(root, d)
    if not dirExists(full): continue
    for kind, f in walkDir(full):
      if not f.endsWith(".conf"): continue
      var src = ""
      try: src = readFile(f)
      except IOError, OSError: return "the polkit configuration " & f & " cannot be read"
      let why = iniIdentitiesName(src, ["AdminIdentities"], a)
      if why.len > 0: return "the polkit configuration " & f & ": " & why
  var files: seq[string]
  var scanned = initHashSet[string]()
  for f in DbusSystemFiles:
    scanned.incl(f)
    if fileExists(rootedPath(root, f)): files.add(f)
  for d in DbusSystemDirs:
    scanned.incl(d)
    let full = rootedPath(root, d)
    if not dirExists(full): continue
    for kind, f in walkDir(full, relative = true):
      if f.endsWith(".conf"):
        files.add(d / f)
        scanned.incl(d / f)
  for f in files:
    var src = ""
    try: src = readFile(rootedPath(root, f))
    except IOError, OSError: return "the D-Bus policy " & f & " cannot be read"
    let why = dbusFileNames(src, f, a, scanned, root)
    if why.len > 0: return "the D-Bus system policy: " & why
  ""
