## Credentials in URLs quoted into messages.
##
## A fetch or clone URL can carry a credential in its ``userinfo``
## (``https://<user>:<token>@<host>/<path>``), in its query
## (``?private_token=``, ``X-Amz-Signature=``, ``sig=``) and in a fragment of
## the same form (``#access_token=``). A message that quotes such a URL, or
## the output of git, ssh or curl about it, goes through this module: it
## names the host and path a reader needs and not the credential.
##
## By what the caller holds, and who reads the result:
##
## * ``redactUrl(url)`` -- ONE URL value (a remote, a fetch URL, an origin)
##   quoted for a person.
## * ``redactUrlCredentials(text)`` -- running text quoting any number of
##   URLs.
## * ``redactUrlCredentials(text, urls)`` -- running text and the URLs it is
##   about: their credentials also go where the text echoes them in another
##   shape (without the scheme, percent-decoded). Pass the text as it is, not
##   redacted already: the credential is looked for as the URL spells it.
## * ``withoutUrlCredentials(url)`` -- ONE URL value for a program: the
##   credential is left out instead of marked, so the URL still works.
## * ``redactUrlCredentials(node)`` -- a JSON document, value by value, before
##   it is serialized.
## * ``redactUrlUserinfo(text)`` -- running text, ``userinfo`` only; queries
##   and fragments are kept.
##
## A login name with no password in an SSH URL (``ssh://git@host``) is part of
## the address, not a credential, and stays everywhere.
##
## This lives in `repro_core` so that every library that prints a URL
## redacts it the same way.

import std/[json, strutils]

const urlUserinfoRedaction* = "***"
  ## What replaces the ``userinfo`` of a URL quoted into a message, and each
  ## value of its query: ``https://user:secret@host/repo`` reads
  ## ``https://***@host/repo``. The COMPONENT, not the URL: the host and path
  ## name the repository an operator has to reach.

const
  SchemeChars = {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}
  Space = {' ', '\t', '\r', '\n'}
  Quotes = {'\'', '"', '`'}
  UrlEnd = Space + Quotes + {'<', '>', '\\'}
    ## Bytes that end a URL quoted in running text, unless they stand in its
    ## login: see ``loginReach``.
  HostChars = {'a'..'z', 'A'..'Z', '0'..'9', '.', '-', '_', '~', '%'}
  HostFollow = UrlEnd + {'/', '?', '#', ')', ',', ';', ']', '}'}
    ## What may follow a host and its port in a URL quoted in text.
  AfterQuote = Space + {':', ';', ',', '.', ')', ']', '}', '>'}
    ## What may follow the quote that closes a quoted URL. A quote before any
    ## other byte may belong to a password.
  QueryCoordinateNames = ["ref", "rev", "tag", "branch", "dir", "subdir",
                          "narHash", "submodules", "shallow", "allRefs",
                          "lfs", "lastModified", "revCount", "exportIgnore",
                          "host"]
    ## Query names whose values stay: the revision coordinates of a git, Nix
    ## flake, Cargo or Nimble reference (``?ref=main&rev=<commit>``), which
    ## are what a reader of a failed fetch has to check. Every other value
    ## goes, and so does a coordinate's value that holds an ``@``.
  EchoedSecretMinLen = 8
    ## The length from which a known URL's password, token or query value is
    ## replaced on its own too: a shorter word would be replaced wherever the
    ## text used it.
  LoginReach = 1024
    ## How many bytes past the end of its URL a login is followed. It bounds
    ## the work for text that is full of ``https://a:b/``.
  NestedMax = 32
    ## How many URLs nested in one another are read one by one. What follows
    ## the last of them is hidden. It bounds the work in the same way.
  LoginNameMaxLen = 32
    ## The longest SSH login name (``useradd``'s limit).

proc schemeStart(text: string; sep, low: int): int =
  ## Where the scheme ending at ``sep`` (the ``:`` of ``://``) starts, not
  ## before ``low``; ``sep`` when there is none.
  result = sep
  while result > low and text[result - 1] in SchemeChars:
    dec result

proc pastSlashes(text: string; s, sep: int): int =
  ## Just past the ``://`` at ``sep``, and past any further ``/`` of a
  ## hand-typed URL (``https:///u:pw@host``), except for a ``file`` URL,
  ## whose third ``/`` starts its path. ``s`` is where the scheme starts.
  result = sep + 3
  if sep - s < 4 or cmpIgnoreCase(text[sep - 4 ..< sep], "file") != 0:
    while result < text.len and text[result] == '/':
      inc result

proc hostShapedAt(text: string; start: int): bool =
  ## Whether a ``host[:port]`` starts at ``start`` and is followed by the end
  ## of the text, a path, query or fragment, or a byte that ends a URL: a
  ## name or address, or a bracketed IPv6 literal.
  var i = start
  if i < text.len and text[i] == '[':
    inc i
    while i < text.len and text[i] in HexDigits + {':', '.', '%'}:
      inc i
    if i == text.len or text[i] != ']':
      return false
    inc i
  else:
    while i < text.len and text[i] in HostChars:
      inc i
    if i == start:
      return false
  if i < text.len and text[i] == ':':
    inc i
    while i < text.len and text[i] in Digits:
      inc i
  i == text.len or text[i] in HostFollow

proc credentialShaped(authority: string): bool =
  ## Whether ``authority``, which holds no ``@``, reads as ``user:password``
  ## rather than ``host:port``: a ``:`` followed by something that is not a
  ## port number. An address in brackets is a host.
  if authority.startsWith('['):
    return false
  let colon = authority.find(':')
  if colon < 0:
    return false
  for k in colon + 1 ..< authority.len:
    if authority[k] notin Digits:
      return true
  false

proc isVersion(name: string): bool =
  ## ``1.3.0``, ``18``, ``v4``, ``v1.2.3`` or ``1.0.0-rc.1``, and not a
  ## four-part address.
  var i = 0
  if name.startsWith('v'):
    inc i
  var parts = 0
  while true:
    let first = i
    while i < name.len and name[i] in Digits:
      inc i
    if i == first:
      return false
    inc parts
    if i == name.len:
      return parts != 4 or name[0] == 'v'
    if name[i] in {'-', '~'}:
      return true
    if name[i] != '.':
      return false
    inc i

proc canNameHost(text: string; start: int): bool =
  ## Whether the name at ``start`` (a ``hostShapedAt`` one) can be a host to
  ## connect to: anything but a version. A name with a port or in brackets is
  ## a host.
  var i = start
  while i < text.len and text[i] in HostChars:
    inc i
  i == start or (i < text.len and text[i] == ':') or
    not isVersion(text[start ..< i])

proc namesHost(name: string): bool =
  ## Whether ``name``, an authority without its login, is clearly a host and
  ## not the start of a token that holds a ``/``: one with a dot or a port.
  ('.' in name or ':' in name) and
    name.allCharsInSet(HostChars + {':', '[', ']'}) and canNameHost(name, 0)

proc nestedAt(text: string; first, e: int): int =
  ## Where the first URL in ``text[first ..< e]`` starts, or -1.
  var probe = first
  while probe < e:
    let n = text.find("://", probe, e - 1)
    if n < 0:
      break
    let s = schemeStart(text, n, first)
    if s < n:
      return s
    probe = n + 3
  -1

proc loginEnd(url: string; a: int; prose: bool): int =
  ## The ``@`` that ends the login of the URL whose authority starts at
  ## ``a``, or -1. ``url`` ends with the URL.
  ##
  ## It is the LAST ``@`` that a host follows before the query or fragment,
  ## whatever bytes precede it: a hand-typed password may hold a space, ``/``
  ## or ``@`` unencoded (git refuses such a URL and quotes it back whole).
  ## Where the authority reads as ``user:password`` with no ``@``, the
  ## password was cut short and may hold a ``?`` or ``#`` as well, so the
  ## query and fragment are searched too. So they are when one of the two
  ## follows the authority at once with an ``@`` and no ``=`` in it. An ``@``
  ## in the authority ends a login whatever follows it.
  ##
  ## Not it: an ``@`` that opens a path segment (``/@scope/pkg``), and one
  ## before a version when the authority is clearly a host
  ## (``https://cdn.example/npm/left-pad@1.3.0/index.js``). Where that is in
  ## doubt, the path is hidden rather than a login printed. In running text
  ## (``prose``) a name with a dot and no login counts as clearly a host
  ## whatever its path holds: ``https://host.example/tree/pkg@main``.
  ## There an ``@`` before a version is the path's after any host.
  result = -1
  var authEnd = a
  var hostStart = a
  while authEnd < url.len and url[authEnd] notin {'/', '?', '#'}:
    if url[authEnd] == '@':
      hostStart = authEnd + 1
    inc authEnd
  if authEnd == a:
    return   # A ``file`` URL: no authority, all of it a path.
  let host = url[hostStart ..< authEnd]
  let dotted = hostStart == a and '.' in host
  let cutShort =
    if hostStart == a and (credentialShaped(host) or
        not dotted and host.endsWith(':')): true
    elif dotted or authEnd == url.len or url[authEnd] == '/': false
    else:
      let rest = url[authEnd ..^ 1]
      let mark = rest.find('@')
      mark >= 0 and '=' notin rest[0 ..< mark]
  let hostFirst = not cutShort and namesHost(host)
  if prose and hostFirst and hostStart == a and
      ('.' in host or host.startsWith('[')):
    return
  # The ``@`` of a URL that is nested in this one, or follows it without a
  # space, is that URL's own.
  var stop = url.len
  if not cutShort:
    let nested = nestedAt(url, a, url.len)
    if nested > a:
      stop = nested
  for k in a ..< stop:
    if url[k] in {'?', '#'} and not cutShort:
      break
    if url[k] == '@' and hostShapedAt(url, k + 1) and
        (k == a or url[k - 1] != '/' or cutShort) and
        not ((hostFirst or prose and hostStart == a and not cutShort) and
          k > authEnd and not canNameHost(url, k + 1)):
      result = k
  result = max(result, hostStart - 1)
  if hostStart == a and result < a:
    result = -1

proc loginReach(text: string; s, a, e: int): int =
  ## How far the URL at ``s``, whose authority starts at ``a`` and which ends
  ## at ``e`` by its first ``UrlEnd`` byte, may reach if that byte stands in
  ## its login; ``e`` when nothing suggests it.
  ##
  ## Something does when the authority reads as ``user:password`` with no
  ## ``@`` so far. Then a URL set off by a quote is followed to the closing
  ## quote, through spaces, and any other one to the next space. So is one
  ## whose authority ends at its ``:``, or, no dotted name, at a quote, an
  ## angle bracket or a backslash. A quoted URL whose login ends at a space is followed as well.
  result = e
  var authEnd = a
  var at = false
  while authEnd < e and text[authEnd] notin {'/', '?', '#'}:
    at = at or text[authEnd] == '@'
    inc authEnd
  let quote = if s > 0 and text[s - 1] in Quotes: text[s - 1] else: '\0'
  let suggested =
    if at: quote != '\0' and authEnd == e and e < text.len and text[e] == ' '
    else: credentialShaped(text[a ..< authEnd]) or
      (authEnd == e and e > a and e < text.len and
        (text[e - 1] == ':' or
          text[e] notin Space and text.find('.', a, e - 1) < 0))
  if not suggested:
    return
  let limit = min(text.len, e + LoginReach)
  while result < limit and text[result] notin {'\r', '\n'}:
    if quote == '\0':
      if text[result] in Space:
        break
    elif text[result] == quote and
        (result + 1 == text.len or text[result + 1] in AfterQuote):
      break
    inc result

proc isLoginName(url: string; s, a, at: int): bool =
  ## Whether ``url[a ..< at]`` is the login name of an SSH URL, no password.
  let scheme = url[s ..< url.find("://", s)].toLowerAscii
  scheme in ["ssh", "git+ssh", "ssh+git"] and at > a and
    at - a <= LoginNameMaxLen and
    url[a ..< at].allCharsInSet(Letters + Digits + {'.', '_', '-'})

iterator queryPairs(text: string; first, e: int; inQuery: bool):
    tuple[k, eq, stop: int] =
  ## The pairs of ``text[first ..< e]``, up to the ``#`` of a query
  ## (``inQuery``). ``eq`` is the pair's ``=``, or -1. A ``=`` with nothing
  ## behind it is the padding of a token, not the end of a name, unless the
  ## name is a coordinate's.
  var k = first
  while k < e and not (inQuery and text[k] == '#'):
    var stop = k
    var eq = -1
    while stop < e and text[stop] notin {'&', ';'} and
        not (inQuery and text[stop] == '#'):
      if eq < 0 and text[stop] == '=':
        eq = stop
      inc stop
    if eq >= 0 and text[eq ..< stop].allCharsInSet({'='}) and
        text[k ..< eq] notin QueryCoordinateNames:
      eq = -1
    yield (k, eq, stop)
    k = if stop < e and text[stop] notin {'&', ';'}: stop else: stop + 1

proc keptValue(text: string; k, eq, stop: int): bool =
  ## Whether the pair ``text[k ..< stop]`` is a revision coordinate's.
  eq >= 0 and text[k ..< eq] in QueryCoordinateNames and
    '@' notin text[eq + 1 ..< stop]

proc addPairs(dest: var string; text: string; first, e: int;
              inQuery: bool): int =
  ## Append the pairs of ``text[first ..< e]``, with the value of every pair
  ## replaced but a revision coordinate's, and return where they end. A pair
  ## with no name goes whole, and so does one whose name holds a URL.
  result = first
  for (k, eq, stop) in queryPairs(text, first, e, inQuery):
    if keptValue(text, k, eq, stop):
      dest.add(text[k ..< stop])
    elif eq >= 0 and "://" notin text[k ..< eq]:
      dest.add(text[k .. eq])
      dest.add(urlUserinfoRedaction)
    elif stop > k:
      dest.add(urlUserinfoRedaction)
    result = stop
    if stop < e and text[stop] in {'&', ';'}:
      dest.add(text[stop])
      inc result

proc addUrl(dest: var string; text: string; start, stop: int;
            queryValues, prose: bool): int =
  ## Append the URL at ``start`` with its credentials replaced, and return
  ## where it ends. It ends at ``stop``, or in running text (``prose``) at
  ## its first ``UrlEnd`` byte past its login. URLs nested in it are read in
  ## turn, up to ``NestedMax``.
  var s = start
  var e = stop
  for level in 0 .. NestedMax:
    let a = pastSlashes(text, s, text.find("://", s))
    if level == NestedMax:
      dest.add(text[s ..< a])
      dest.add(urlUserinfoRedaction)
      return e
    var at = -1
    if prose:
      if level == 0:
        e = a
        while e < stop and text[e] notin UrlEnd:
          inc e
      let reach = loginReach(text, s, a, e)
      at = loginEnd(text[s ..< reach], a - s, prose)
      if at >= 0:
        at += s
      if at >= e:
        e = at + 1
        while e < stop and text[e] notin UrlEnd:
          inc e
    else:
      at = loginEnd(text[s ..< e], a - s, prose)
      if at >= 0:
        at += s
    dest.add(text[s ..< a])
    var p = a
    if at >= 0:
      dest.add(if isLoginName(text, s, a, at): text[a ..< at]
               else: urlUserinfoRedaction)
      p = at
    var q = p
    while q < e and text[q] notin {'?', '#'}:
      inc q
    var next = nestedAt(text, p, e)
    if queryValues and q < e and (next < 0 or q < next):
      dest.add(text[p ..< q])
      if text[q] == '?':
        dest.add('?')
        q = dest.addPairs(text, q + 1, e, inQuery = true)
      if q >= e:
        return e
      dest.add('#')
      p = q + 1
      if '=' in text[p ..< e]:
        discard dest.addPairs(text, p, e, inQuery = false)
        return e
      # A fragment with no pairs names a place or a revision.
      next = nestedAt(text, p, e)
    if next < 0:
      dest.add(text[p ..< e])
      return e
    dest.add(text[p ..< next])
    s = next
  e

proc redactUrls(text: string; queryValues: bool): string =
  ## The scan behind ``redactUrlUserinfo`` and ``redactUrlCredentials``. The
  ## scp-like SSH form (``git@host:path``) has no scheme and stays.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let sep = text.find("://", start = i)
    if sep < 0:
      result.add(text[i .. ^1])
      return
    let s = schemeStart(text, sep, i)
    result.add(text[i ..< s])
    if s == sep:
      # Without a scheme there is no URL here and ``://`` is ordinary text.
      result.add("://")
      i = sep + 3
    else:
      i = result.addUrl(text, s, text.len, queryValues, prose = true)

proc redactUrlUserinfo*(text: string): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` with
  ## ``urlUserinfoRedaction`` and leave every other byte alone, the query and
  ## the fragment included.
  redactUrls(text, queryValues = false)

proc redactUrlCredentials*(text: string): string =
  ## ``redactUrlUserinfo``, and the value of every query pair of every URL in
  ## ``text`` too. A fragment that holds pairs (``#access_token=``) is
  ## treated alike. The NAMES, a fragment with no ``=``, and the value of a
  ## revision coordinate (``QueryCoordinateNames``) stay.
  ##
  ## A value runs to the end of the quoted URL, so a ``)``, ``,`` or ``:``
  ## that the sentence puts right after it goes too: a value may hold any of
  ## them, and stopping at one would print the rest.
  redactUrls(text, queryValues = true)

proc isUrlValue(url: string): bool =
  let sep = url.find("://")
  sep > 0 and schemeStart(url, sep, 0) == 0

proc redactUrl*(url: string): string =
  ## ``url`` -- ONE URL value: a remote, a fetch URL, an origin -- with its
  ## ``userinfo`` and the value of every pair of its query or fragment
  ## replaced by ``urlUserinfoRedaction``. It has no neighbours to be told
  ## apart from, so every byte of it is read as part of the URL. A value that
  ## is not a URL (a scp-like ``git@host:path``, a path) comes back as
  ## ``redactUrlCredentials`` returns it.
  if not isUrlValue(url):
    return redactUrlCredentials(url)
  discard result.addUrl(url, 0, url.len, queryValues = true, prose = false)

proc urlUserinfoBounds*(url: string): tuple[first, at: int] =
  ## Where the ``userinfo`` of ONE URL value lies: ``url[first ..< at]``, and
  ## ``url[at]`` is the ``@`` before its host. ``(-1, -1)`` when it has none
  ## or ``url`` does not start with a scheme.
  result = (-1, -1)
  if isUrlValue(url):
    let a = pastSlashes(url, 0, url.find("://"))
    let at = loginEnd(url, a, prose = false)
    if at >= 0:
      result = (a, at)

proc withoutUrlCredentials*(url: string): string =
  ## ``url`` -- ONE URL value -- for a program that will use it: its password
  ## or token is left out, not marked, and so is every query pair but a
  ## revision coordinate's. The user of an SSH URL stays. A value that is not
  ## a URL comes back as ``redactUrl`` returns it, and so does one whose
  ## ``@`` may belong to its path: leaving out what precedes that one could
  ## name another host, so the mark stays to show it.
  if not isUrlValue(url):
    return redactUrl(url)
  let (first, at) = urlUserinfoBounds(url)
  if at > first:
    var cut = first
    while cut < at and url[cut] notin {'/', '?', '#'}:
      inc cut
    if cut < at and ('@' in url[first ..< cut] or
        not credentialShaped(url[first ..< cut])):
      return redactUrl(url)
  var p = pastSlashes(url, 0, url.find("://"))
  result = url[0 ..< p]
  if at >= 0:
    let colon = url.find(':', first, at)
    let nameEnd = if colon < 0: at else: colon
    if isLoginName(url, 0, first, nameEnd):
      result.add(url[first ..< nameEnd])
      result.add('@')
    p = at + 1
  var q = p
  while q < url.len and url[q] notin {'?', '#'}:
    inc q
  # A URL in the path or the fragment is quoted for a reader: no program
  # fetches it from here.
  result.add(redactUrlCredentials(url[p ..< q]))
  if q < url.len and url[q] == '?':
    var mark = '?'
    var stopAt = q + 1
    for (k, eq, stop) in queryPairs(url, q + 1, url.len, inQuery = true):
      if keptValue(url, k, eq, stop):
        result.add(mark)
        result.add(url[k ..< stop])
        mark = '&'
      stopAt = stop
    q = stopAt
    while q < url.len and url[q] != '#':
      inc q
  if q < url.len and '=' notin url[q ..^ 1]:
    result.add(redactUrlCredentials(url[q .. ^1]))

proc percentDecoded(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len and s[i + 1] in HexDigits and
        s[i + 2] in HexDigits:
      result.add(char(fromHex[int](s[i + 1 .. i + 2])))
      i += 3
    else:
      result.add(s[i])
      inc i

proc redactUrlCredentials*(text: string; urls: openArray[string]): string =
  ## ``redactUrlCredentials(text)``, and the credential of each URL in
  ## ``urls`` -- the URLs ``text`` is about -- wherever ``text`` echoes it in
  ## another shape: without its scheme (ssh's ``user:token@host: Permission
  ## denied``), percent-decoded, or in a form the scan of running text cannot
  ## take apart. Each ``userinfo`` before an ``@`` goes. The password or
  ## token, and each query value, also goes on its own when it is at least
  ## ``EchoedSecretMinLen`` bytes long; a shorter one stays there.
  result = text
  proc hide(dest: var string; word: string; mark: string) =
    for form in [word, percentDecoded(word)]:
      if form.len > 0:
        dest = dest.replace(form & mark, urlUserinfoRedaction & mark)
  for url in urls:
    if not isUrlValue(url):
      continue
    let (first, at) = urlUserinfoBounds(url)
    if at > first and not isLoginName(url, 0, first, at):
      let userinfo = url[first ..< at]
      result.hide(userinfo, "@")
      let secret = userinfo[userinfo.find(':') + 1 .. ^1]
      if secret.len >= EchoedSecretMinLen:
        result.hide(secret, "")
    var q = max(at, 0)
    while q < url.len and url[q] notin {'?', '#'}:
      inc q
    if q < url.len:
      for (k, eq, stop) in queryPairs(url, q + 1, url.len, inQuery = false):
        if not keptValue(url, k, eq, stop):
          let value = url[(if eq >= 0: eq + 1 else: k) ..< stop]
          if value.len >= EchoedSecretMinLen:
            result.hide(value, "")
  result = redactUrlCredentials(result)

proc spacedLogin(s: string): bool =
  ## Whether the space in ``s``, which starts with a URL, stands in the URL's
  ## login and not between the URL and a sentence about it. A dotted name
  ## before the space is a host, unless a ``:`` follows it.
  let a = pastSlashes(s, 0, s.find("://"))
  var e = a
  while e < s.len and s[e] notin Space + {'/', '?', '#', '@'}:
    inc e
  e > a and e < s.len and s[e] in Space and
    ('.' notin s[a ..< e] or s[e - 1] == ':') and
    urlUserinfoBounds(s).at > e

proc redactUrlCredentials*(node: JsonNode): JsonNode =
  ## A copy of ``node`` for a report or another program, with the credentials
  ## of the URLs in it left out. Each string is read for itself: one that is a
  ## URL as ``withoutUrlCredentials`` returns it, any other as running text
  ## (one that starts with a URL and holds a space, as a quoted URL would be,
  ## unless the space stands in its login).
  ## Do this BEFORE the document is serialized: a serialized password has its
  ## quotes escaped, and the scan of the whole text can't tell where one value
  ## ends.
  if node.isNil:
    return nil
  case node.kind
  of JString:
    let s = node.getStr
    let shown =
      if not isUrlValue(s): redactUrlCredentials(s)
      elif s.find(Space) < 0: withoutUrlCredentials(s)
      elif spacedLogin(s): redactUrl(s)
      else: redactUrlCredentials('`' & s & '`')[1 .. ^2]
    # An integer too large for ``int`` is a string node too, and stays one.
    result = if shown == s: node else: newJString(shown)
  of JObject:
    result = newJObject()
    for key, value in node:
      var name = redactUrlCredentials(key)
      while result.hasKey(name):
        name.add('*')   # Two keys that differ in their credentials only.
      result[name] = redactUrlCredentials(value)
  of JArray:
    result = newJArray()
    for value in node:
      result.add(redactUrlCredentials(value))
  else:
    result = node

proc redactArgument*(arg: string): string =
  ## One command-line argument, for a line that shows the command: a URL, or
  ## an option whose value is one (``--remote=https://...``). Do this before
  ## the argument is quoted for a shell, which splits a password that holds a
  ## quote.
  let eq = arg.find('=')
  if arg.startsWith('-') and eq > 0:
    redactUrlCredentials(arg[0 .. eq]) & redactUrl(arg[eq + 1 .. ^1])
  else:
    redactUrl(arg)

proc credentialsNote*(a, b: string): string =
  ## What a message that shows two different URLs adds when they read the
  ## same once redacted, and "" when they don't.
  if a != b and redactUrl(a) == redactUrl(b):
    " (they differ in their credentials)"
  else:
    ""
