## Credentials in URLs quoted into messages.
##
## A fetch or clone URL can carry a credential in two places: its
## ``userinfo`` (``https://<user>:<token>@<host>/<path>``, the form a forge's
## CI helper writes and the form a user types to clone a private repository
## without a credential helper) and its query (a private archive's
## ``?private_token=``, a presigned download's ``X-Amz-Signature=``, a shared
## access signature's ``sig=``). Reprobuild quotes such URLs in errors,
## refusals, logs and reports, and the output of git, ssh and curl can echo
## them, sometimes without the scheme (``user:token@host``). Every one of
## those messages passes through this module, so it names the host and path a
## reader needs and never the credential.
##
## Four entry points, by what the caller holds:
##
## * ``redactUrl(url)`` -- ONE URL value (a remote, a fetch URL, an origin).
##   Its ``userinfo`` runs to the ``@`` before its host whatever bytes
##   precede that ``@``, so a hand-typed password holding a space, ``/``,
##   ``?``, ``#`` or ``@`` is hidden whole; its query values go too.
## * ``redactUrlCredentials(text)`` -- running text quoting any number of
##   URLs: their ``userinfo`` and query values (all but a revision
##   coordinate's: ``QueryCoordinateNames``).
## * ``redactUrlCredentials(text, urls)`` -- running text and the URLs it is
##   about: their credentials also go where the text echoes them without a
##   scheme, percent-decoded, or in a shape the scan cannot take apart.
## * ``redactUrlUserinfo(text)`` -- running text, ``userinfo`` only; the query
##   is kept.
##
## This lives in `repro_core` so that every library that prints a URL --
## `repro_workspace_vcs`, `repro_cli_support`, the fetchers -- redacts it the
## same way. `repro_cli_support` re-exports it.

import std/strutils

const urlUserinfoRedaction* = "***"
  ## What replaces the ``userinfo`` component of a URL quoted into a
  ## message, and each value of its query: ``https://user:secret@host/repo``
  ## reads ``https://***@host/repo``. The COMPONENT, not the URL: the host and
  ## path name the repository an operator has to reach, and withholding those
  ## makes a refusal unactionable.

const
  SchemeChars = {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}
  UrlEnd = {'"', '\'', '`', '<', '>', '\\', ' ', '\t', '\r', '\n'}
    ## Bytes that end a URL quoted in running text: whitespace, the quotes and
    ## angle brackets that set a URL off, and a backslash (JSON text).
  AuthorityEnd = {'/', '?', '#', '\\', '"', '`', '<', '>', '[', ']', '{',
                  '}', ' ', '\t', '\r', '\n'}
    ## Bytes that end a URL's authority in running text: the RFC 3986
    ## delimiters (``/``, ``?``, ``#``), whitespace, and the quotes and
    ## brackets that never appear unencoded inside one. NOT the sub-delimiters
    ## (``'``, ``(``, ``)``, ``,``, ``;``, ``!``, ``$``, ``&``, ``*``, ``+``,
    ## ``=``): RFC 3986 allows them unencoded in ``userinfo``, so a password
    ## can hold them, and ending the authority at one would print the rest.
  LookAheadEnd = UrlEnd - {'\''}
    ## How far a password cut short by ``/``, ``?`` or ``#`` is followed to
    ## its ``@``: to the end of the quoted URL, but through a ``'``, which a
    ## password may hold. A URL set off by a quote is followed to the end of
    ## its line instead, through a space too.
  Quotes = {'\'', '"', '`'}
  HostChars = {'a'..'z', 'A'..'Z', '0'..'9', '.', '-', '_', '~', '%'}
  HostFollow = UrlEnd + {'/', '?', '#', ')', ',', ';', ']', '}'}
    ## What may follow a host and its port in a URL quoted in text.
  QueryCoordinateNames = ["ref", "rev", "tag", "branch", "dir", "subdir",
                          "narHash", "submodules", "shallow", "allRefs",
                          "lfs", "lastModified", "revCount", "exportIgnore",
                          "host"]
    ## Query names whose values stay: the revision coordinates of a git, Nix
    ## flake, Cargo or Nimble reference (``?ref=main&rev=<commit>``,
    ## ``?subdir=pkg``), which are what a reader of a failed fetch has to
    ## check, and which no forge or object store carries a credential in.
    ## Every other value goes -- an unknown name may hold a token -- and so
    ## does a coordinate's value that holds an ``@``.
  EchoedSecretMinLen = 8
    ## A known URL's password (or token) shorter than this is not looked for
    ## on its own: a short word would be replaced wherever the text used it.

proc schemeStart(text: string; sep, low: int): int =
  ## Where the scheme ending at ``sep`` (the ``:`` of ``://``) starts, not
  ## before ``low``; ``sep`` when there is none.
  result = sep
  while result > low and text[result - 1] in SchemeChars:
    dec result

proc pastSlashes(text, scheme: string; a: int): int =
  ## ``a`` (just past ``://``), and past any further ``/`` of a hand-typed
  ## URL (``https:///u:pw@host``), except for a ``file`` URL, whose third
  ## ``/`` starts its path.
  result = a
  if not scheme.toLowerAscii.endsWith("file"):
    while result < text.len and text[result] == '/':
      inc result

proc hostShapedAt(text: string; start: int): bool =
  ## Whether a ``host[:port]`` starts at ``start`` and is followed by the end
  ## of the text, a path, query or fragment, or a byte that ends a URL: a
  ## name or address, or a bracketed IPv6 literal.
  var i = start
  if i < text.len and text[i] == '[':
    let close = text.find(']', i)
    if close < 0:
      return false
    i = close + 1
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

proc credentialShaped(text: string; a, b: int): bool =
  ## Whether ``text[a ..< b]``, an authority cut short by ``/``, ``?`` or
  ## ``#`` before any ``@``, reads as ``user:password`` rather than
  ## ``host:port``: a ``:`` followed by something that is not a port number.
  let colon = text.find(':', a)
  if colon < 0 or colon >= b - 1:
    return false
  for k in colon + 1 ..< b:
    if text[k] notin Digits:
      return true
  false

proc atAfterCutShortPassword(text: string; stop: int; quoted: bool): int =
  ## The ``@`` that ends a password holding an unencoded ``/``, ``?`` or
  ## ``#`` (``https://u:pa/ss@host/r``, which git refuses and quotes back)
  ## or, in a URL set off by a quote (``'https://u:pa ss@host/r/'``), a
  ## space: the first ``@`` from ``stop`` on that a host follows, within the
  ## URL (``LookAheadEnd``), or within the line when ``quoted``; -1 when
  ## there is none.
  var j = stop
  while j < text.len and
      (if quoted: text[j] notin {'\r', '\n'} else: text[j] notin LookAheadEnd):
    if text[j] == '@' and hostShapedAt(text, j + 1):
      return j
    inc j
  -1

proc addQuery(result: var string; text: string; q, e: int) =
  ## Append ``text[q ..< e]``, a query and its fragment (``q`` at the ``?``),
  ## with the value of every pair replaced but a revision coordinate's
  ## (``QueryCoordinateNames``). A pair with no ``=`` may be a token itself
  ## and goes whole. The names and the fragment stay, so a reader still sees
  ## which kind of URL it was.
  result.add('?')
  var k = q + 1
  while k < e and text[k] != '#':
    var pairEnd = k
    while pairEnd < e and text[pairEnd] notin {'&', ';', '#'}:
      inc pairEnd
    let eq = text.find('=', k)
    if eq >= 0 and eq < pairEnd:
      result.add(text[k .. eq])
      if eq + 1 < pairEnd:
        if text[k ..< eq] in QueryCoordinateNames and
            '@' notin text[eq + 1 ..< pairEnd]:
          result.add(text[eq + 1 ..< pairEnd])
        else:
          result.add(urlUserinfoRedaction)
    elif pairEnd > k:
      result.add(urlUserinfoRedaction)
    k = pairEnd
    if k < e and text[k] in {'&', ';'}:
      result.add(text[k])
      inc k
  if k < e:
    result.add(text[k ..< e])

proc redactUrls(text: string; queryValues: bool): string =
  ## The scan behind ``redactUrlUserinfo`` and ``redactUrlCredentials``.
  ##
  ## ``userinfo`` runs to the LAST ``@`` of the authority, because a password
  ## may hold a percent-encoded ``%40`` or, typed by hand, a raw ``@``. When
  ## the authority is cut short by ``/``, ``?`` or ``#`` -- or, in a URL set
  ## off by a quote, by a space -- before any ``@`` but reads as
  ## ``user:password``, the password held that byte unencoded, and its
  ## ``userinfo`` runs to the first ``@`` a host follows. The scp-like SSH
  ## form (``git@host:path``) is left intact on purpose: its ``git@`` is a
  ## login name, the key never appears in the URL, and stripping it would
  ## delete a host coordinate while hiding nothing.
  ##
  ## A URL nested in another (a redirect, an archive service's path) and a
  ## URL that follows another without a delimiter (``…@a,https://u:t@b``) are
  ## found and redacted as well.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let sep = text.find("://", start = i)
    if sep < 0:
      result.add(text[i .. ^1])
      return
    let s = schemeStart(text, sep, i)
    if s == sep:
      # Without a scheme there is no URL here and ``://`` is ordinary text.
      result.add(text[i ..< sep + 3])
      i = sep + 3
      continue
    let a = pastSlashes(text, text[s ..< sep], sep + 3)
    let quoted = s > 0 and text[s - 1] in Quotes
    result.add(text[i ..< a])
    var j = a
    var at = -1
    while j < text.len and text[j] notin AuthorityEnd:
      if text[j] == '@':
        at = j
      inc j
    if at < 0 and j < text.len and
        (text[j] in {'/', '?', '#'} or quoted and text[j] in {' ', '\t'}) and
        credentialShaped(text, a, j):
      at = atAfterCutShortPassword(text, j, quoted)
    var p = a
    if at >= 0:
      result.add(urlUserinfoRedaction)
      result.add('@')
      p = at + 1
    # The rest of this URL, to where the quoted URL ends. A URL nested in it
    # is left to the next round, unless this URL's query comes first and
    # takes the nested URL with its values.
    var e = p
    while e < text.len and text[e] notin UrlEnd:
      inc e
    var nested = -1
    var probe = p
    while true:
      let n = text.find("://", start = probe)
      if n < 0 or n >= e:
        break
      if schemeStart(text, n, p) < n:
        nested = n
        break
      probe = n + 3
    var q = text.find('?', start = p)
    if q >= e:
      q = -1
    if queryValues and q >= 0 and (nested < 0 or q < nested):
      result.add(text[p ..< q])
      result.addQuery(text, q, e)
      i = e
    elif nested >= 0:
      let ns = schemeStart(text, nested, p)
      result.add(text[p ..< ns])
      i = ns
    else:
      result.add(text[p ..< e])
      i = e

proc redactUrlUserinfo*(text: string): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` with
  ## ``urlUserinfoRedaction``, and leave every other byte alone -- the query
  ## included. ``text`` is running text quoting any number of URLs (a git
  ## transcript, a whole diagnostic).
  redactUrls(text, queryValues = false)

proc redactUrlCredentials*(text: string): string =
  ## ``redactUrlUserinfo``, and the value of every query pair of every URL in
  ## ``text`` too: a private archive, mirror or presigned download carries its
  ## token there (``?private_token=``, ``X-Amz-Signature=``, ``sig=``). The
  ## query's NAMES, the fragment, and the value of a revision coordinate
  ## (``?ref=``, ``?rev=``, ``?subdir=``: ``QueryCoordinateNames``) stay.
  redactUrls(text, queryValues = true)

proc urlUserinfoBounds*(url: string): tuple[first, at: int] =
  ## Where the ``userinfo`` of ONE URL value lies: ``url[first ..< at]``, and
  ## ``url[at]`` is the ``@`` before its host. ``(-1, -1)`` when it has none
  ## or ``url`` does not start with a scheme.
  ##
  ## A value has no neighbours to be told apart from, so its ``userinfo``
  ## runs to the ``@`` before its host whatever bytes precede it: a
  ## hand-typed password may hold a space, ``/``, ``?``, ``#`` or ``@``
  ## unencoded (git refuses such a URL and quotes it back whole). That ``@``
  ## is the LAST one a host follows before the query or fragment. An ``@``
  ## that opens a path segment (``/@scope/pkg``) is not it, and neither is
  ## one in the query or fragment, unless the authority reads as
  ## ``user:password`` cut short before any ``@`` -- a password holding the
  ## ``/``, ``?`` or ``#``.
  result = (-1, -1)
  let sep = url.find("://")
  if sep <= 0 or schemeStart(url, sep, 0) != 0:
    return
  let a = pastSlashes(url, url[0 ..< sep], sep + 3)
  var authEnd = a
  var atInAuthority = false
  while authEnd < url.len and url[authEnd] notin {'/', '?', '#'}:
    if url[authEnd] == '@':
      atInAuthority = true
    inc authEnd
  let cutShort = not atInAuthority and credentialShaped(url, a, authEnd)
  var firstQ = a
  while firstQ < url.len and url[firstQ] notin {'?', '#'}:
    inc firstQ
  var best = -1
  for k in a ..< firstQ:
    if url[k] == '@' and hostShapedAt(url, k + 1) and
        (k == a or url[k - 1] != '/' or cutShort):
      best = k
  if best < 0 and cutShort:
    for k in firstQ ..< url.len:
      if url[k] == '@' and hostShapedAt(url, k + 1):
        best = k
        break
  if best >= 0:
    result = (a, best)

proc redactUrl*(url: string): string =
  ## ``url`` -- ONE URL value: a remote, a fetch URL, an origin -- with its
  ## ``userinfo`` (``urlUserinfoBounds``) and the value of every pair of its
  ## query replaced by ``urlUserinfoRedaction``. A value that is not a URL
  ## (a scp-like ``git@host:path``, a path) comes back as
  ## ``redactUrlCredentials`` returns it.
  let (first, at) = urlUserinfoBounds(url)
  if at < 0:
    return redactUrlCredentials(url)
  redactUrlCredentials(url[0 ..< first] & urlUserinfoRedaction & url[at .. ^1])

proc percentDecoded(s: string): string =
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '%' and i + 2 < s.len and s[i + 1] in HexDigits and
        s[i + 2] in HexDigits:
      result.add(char(parseHexInt(s[i + 1 .. i + 2])))
      i += 3
    else:
      result.add(s[i])
      inc i

proc redactUrlCredentials*(text: string; urls: openArray[string]): string =
  ## ``redactUrlCredentials(text)``, and the credential of each URL in
  ## ``urls`` -- the URLs ``text`` is about -- wherever ``text`` echoes it in
  ## another shape: without its scheme (ssh's ``user:token@host: Permission
  ## denied``, git's ``unable to look up user:token@host``), percent-decoded,
  ## or quoted in a form the scan of running text cannot take apart (a
  ## password holding a space). Each ``userinfo`` before an ``@`` goes,
  ## literal and percent-decoded, and so does its password (or token) on its
  ## own when it is at least ``EchoedSecretMinLen`` bytes long. A login name
  ## with no password in an SSH URL (``ssh://git@host``) is not a credential
  ## and stays.
  result = text
  for url in urls:
    let (first, at) = urlUserinfoBounds(url)
    if at <= first:
      continue
    let userinfo = url[first ..< at]
    let colon = userinfo.find(':')
    if colon < 0 and "ssh" in url[0 ..< url.find("://")].toLowerAscii:
      continue
    let secret = if colon >= 0: userinfo[colon + 1 .. ^1] else: userinfo
    for form in [userinfo, percentDecoded(userinfo)]:
      result = result.replace(form & "@", urlUserinfoRedaction & "@")
    for form in [secret, percentDecoded(secret)]:
      if form.len >= EchoedSecretMinLen:
        result = result.replace(form, urlUserinfoRedaction)
  result = redactUrlCredentials(result)
