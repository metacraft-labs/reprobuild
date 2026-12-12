## repro_core/credential_redaction.nim
##
## Keeping credentials out of what Reprobuild reports.
##
## A diagnostic quotes URLs, and other programs' accounts of them, and three
## shapes of that text can carry a credential:
##
## * a URL's ``userinfo`` (``<scheme>://<user>:<token>@<host>/<path>``): a
##   personal access token in an ``https`` git remote, the
##   ``x-access-token:<ghs_...>@github.com`` form a forge's CI helper writes,
##   a private archive mirror, gem server or binary cache;
## * a URL's query: ``?private_token=...``, a presigned URL's
##   ``X-Amz-Credential=...&X-Amz-Signature=...``, a SAS ``sig=...``;
## * a Nix configuration line Nix quotes because it cannot parse it, an
##   ``access-tokens`` line among them.
##
## The URL is still worth quoting -- its host and path are what an operator
## has to go and check -- so a diagnostic keeps them and drops only the
## credential-bearing parts. ``redactUrlUserinfo`` is the git push
## transcript's redaction; ``redactCredentials`` is the one every error and
## warning of tool provisioning, and every URL its receipts record, goes
## through.

import std/strutils

const urlUserinfoRedaction* = "<redacted>"
  ## What replaces the ``userinfo`` component of a URL quoted into a
  ## diagnostic (and a query value, and a quoted Nix configuration line). The
  ## COMPONENT, not the URL: the host and path name the backend an operator
  ## has to reach, and withholding those is what made a push refusal
  ## unactionable.

const
  AuthorityEnd = {'/', '?', '#', '\\', '"', '`', '<', '>', '[', ']', '{',
                  '}', ' ', '\t', '\r', '\n'}
    ## What ends a URL's authority. Every byte RFC 3986 permits in
    ## ``userinfo`` -- unreserved, ``%``, the sub-delims ``!$&'()*+,;=`` and
    ## ``:`` -- continues it, so a password holding one is redacted whole.
    ## Punctuation around a URL is still never redacted unless an ``@``
    ## follows it before one of these bytes.
  UrlEnd = {'"', '\'', '`', '<', '>', '\\', ' ', '\t', '\r', '\n'}
    ## What ends a URL's path, query or fragment in running text.
  QueryValueEnd = UrlEnd + {'&', ';', '#'}
    ## What ends one ``name=value`` pair of a query.
  SchemeChars = {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}

proc nestedUrlAt(text: string; p, low: int): int =
  ## Where a URL nested at ``p`` (a ``://``, as in a redirect or an archive
  ## service's path) starts, at or after ``low``; ``p`` when there is none.
  result = p
  if p + 2 < text.len and text[p] == ':' and text[p + 1] == '/' and
      text[p + 2] == '/':
    while result > low and text[result - 1] in SchemeChars:
      dec result

proc redactUrls(text: string; queryValues: bool): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` and,
  ## with ``queryValues``, the value of every pair of its query (a pair with
  ## no ``=`` is a value whole) with ``urlUserinfoRedaction``. Every other
  ## byte stays: scheme, host, port, path, the query's names and the
  ## fragment.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let sep = text.find("://", start = i)
    if sep < 0:
      result.add(text[i .. ^1])
      return
    # A scheme is a non-empty run of RFC 3986 scheme bytes ending at ``://``.
    # Without one there is no URL here and ``://`` is ordinary text.
    var schemeStart = sep
    while schemeStart > i and text[schemeStart - 1] in SchemeChars:
      dec schemeStart
    if schemeStart == sep:
      result.add(text[i .. sep + 2])
      i = sep + 3
      continue
    # Within the authority, ``userinfo`` runs to the LAST ``@``: RFC 3986
    # permits percent-encoded bytes inside ``userinfo``, so it is the final
    # ``@`` that delimits.
    let authorityStart = sep + 3
    var j = authorityStart
    var at = -1
    while j < text.len and text[j] notin AuthorityEnd:
      if text[j] == '@': at = j
      inc j
    result.add(text[i ..< authorityStart])
    if at >= 0:
      result.add(urlUserinfoRedaction)
      result.add(text[at ..< j])
    else:
      result.add(text[authorityStart ..< j])
    i = j
    if not queryValues:
      continue
    # The path, copied as it is; then the query, pair by pair. A URL nested
    # in the path or the fragment is handed back to this loop from its
    # scheme on, so its own userinfo and query are redacted too.
    let pathStart = i
    var nested = false
    while i < text.len and text[i] notin UrlEnd + {'?', '#'}:
      let inner = nestedUrlAt(text, i, pathStart)
      if inner < i:
        result.setLen(result.len - (i - inner))
        i = inner
        nested = true
        break
      result.add(text[i])
      inc i
    if nested:
      continue
    if i < text.len and text[i] == '?':
      result.add('?')
      inc i
      while i < text.len and text[i] notin UrlEnd + {'#'}:
        var e = i
        while e < text.len and text[e] notin QueryValueEnd:
          inc e
        let eq = text.find('=', start = i, last = e - 1)
        if eq >= 0:
          result.add(text[i .. eq])
          if eq + 1 < e:
            result.add(urlUserinfoRedaction)
        elif e > i:
          result.add(urlUserinfoRedaction)
        i = e
        if i < text.len and text[i] in {'&', ';'}:
          result.add(text[i])
          inc i
    # The fragment (a Nix flake output attribute, an anchor) stays.
    let fragmentStart = i
    while i < text.len and text[i] notin UrlEnd:
      let inner = nestedUrlAt(text, i, fragmentStart)
      if inner < i:
        result.setLen(result.len - (i - inner))
        i = inner
        break
      result.add(text[i])
      inc i

proc redactUrlUserinfo*(text: string): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` with
  ## ``urlUserinfoRedaction``, and leave every other byte alone.
  ##
  ## Only ``userinfo`` goes, so the redacted URL still names the backend and
  ## the path -- the two facts a reader needs. The scp-like SSH form
  ## (``git@host:path``) is left intact on purpose: its ``git@`` is a LOGIN
  ## NAME, the key never appears in the URL, and stripping it would delete a
  ## host coordinate while protecting nothing.
  redactUrls(text, queryValues = false)

proc redactUrlCredentials*(text: string): string =
  ## ``redactUrlUserinfo``, and the value of every query pair of every URL in
  ## ``text`` too: a private archive, mirror or presigned download carries
  ## its token there (``?private_token=``, ``X-Amz-Signature=``, ``sig=``).
  ## The query's NAMES stay, so a reader still sees which kind of URL it was.
  redactUrls(text, queryValues = true)

proc redactNixConfigurationQuotes*(text: string): string =
  ## ``text`` without the Nix configuration Nix quoted into it: the line of
  ## every ``configuration line '<line>' in <source>`` (Nix's wording for a
  ## line it cannot parse; it runs to the last ``' in `` of the text's line,
  ## or to the line's end) and every value after ``access-tokens`` or
  ## ``extra-access-tokens`` (``access-tokens = v`` or ``access-tokens v``).
  ## The source and a setting merely NAMED (``'access-tokens'``) stay.
  const lineMarker = "configuration line '"
  result = newStringOfCap(text.len)
  var i = 0
  while true:
    let at = text.find(lineMarker, start = i)
    if at < 0:
      result.add(text[i .. ^1])
      break
    let start = at + lineMarker.len
    var lineEnd = text.find('\n', start = start)
    if lineEnd < 0: lineEnd = text.len
    var stop = lineEnd
    let quoteEnd = text.rfind("' in ", start = start, last = lineEnd - 1)
    if quoteEnd >= 0: stop = quoteEnd
    result.add(text[i ..< start])
    if stop > start:
      result.add(urlUserinfoRedaction)
    i = stop
  const setting = "access-tokens"
  var redacted = newStringOfCap(result.len)
  i = 0
  while true:
    let at = result.find(setting, start = i)
    if at < 0:
      redacted.add(result[i .. ^1])
      break
    var j = at + setting.len
    redacted.add(result[i ..< j])
    i = j
    if at > 0 and result[at - 1] in IdentChars:
      continue
    if j < result.len and result[j] in IdentChars:
      continue
    var k = j
    while k < result.len and result[k] in {' ', '\t'}:
      inc k
    if k < result.len and result[k] == '=':
      inc k
      while k < result.len and result[k] in {' ', '\t'}:
        inc k
    elif k == j:
      continue
    var e = k
    while e < result.len and result[e] notin {'\'', '"', '\n', '\r'}:
      inc e
    if e > k:
      redacted.add(result[j ..< k])
      redacted.add(urlUserinfoRedaction)
      i = e
  result = redacted

proc redactCredentials*(text: string): string =
  ## Every credential a diagnostic of tool provisioning may quote, replaced
  ## with ``urlUserinfoRedaction``: the userinfo and query values of every
  ## URL (``redactUrlCredentials``), and any Nix configuration line or
  ## ``access-tokens`` value Nix quoted (``redactNixConfigurationQuotes``) --
  ## a Nix provisioning failure relays what Nix said.
  redactNixConfigurationQuotes(redactUrlCredentials(text))
