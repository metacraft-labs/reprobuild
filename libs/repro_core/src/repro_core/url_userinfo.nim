## repro_core/url_userinfo.nim
##
## Keeping the credentials a URL carries out of what Reprobuild reports.
##
## A credential reaches a diagnostic by one route: baked into a URL as
## ``<scheme>://<user>:<token>@<host>/<path>``. A personal access token in an
## ``https`` git remote, the ``x-access-token:<ghs_...>@github.com`` form a
## forge's CI helper writes, a private archive mirror, gem server or binary
## cache reached through a token: all of them put it in the URL's
## ``userinfo``. The URL is still worth quoting -- its host and path are what
## an operator has to go and check -- so a diagnostic keeps the URL and drops
## that one component.
##
## ``redactUrlUserinfo`` is the one implementation. Every diagnostic that
## quotes such a URL, or another program's account of one, goes through it:
## a git push transcript, and every error and warning of tool provisioning
## (an archive, mirror, closure-entry or gem URL, the binary cache a realized
## prefix is published to, and what curl, Nix or Scoop said about them).

import std/strutils

const urlUserinfoRedaction* = "<redacted>"
  ## What replaces the ``userinfo`` component of a URL quoted into a
  ## diagnostic. The COMPONENT, not the URL: the host and path name the backend
  ## an operator has to reach, and withholding those is what made a push
  ## refusal unactionable.

proc redactUrlUserinfo*(text: string): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` with
  ## ``urlUserinfoRedaction``, and leave every other byte alone.
  ##
  ## Only ``userinfo`` goes, so the redacted URL still names the backend and
  ## the path -- the two facts a reader needs. The scp-like SSH form
  ## (``git@host:path``) is left intact on purpose: its ``git@`` is a LOGIN
  ## NAME, the key never appears in the URL, and stripping it would delete a
  ## host coordinate while protecting nothing.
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
    while schemeStart > i and text[schemeStart - 1] in
        {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}:
      dec schemeStart
    if schemeStart == sep:
      result.add(text[i .. sep + 2])
      i = sep + 3
      continue
    # The authority ends at the first byte that cannot continue it. Within it,
    # ``userinfo`` runs to the LAST ``@``: RFC 3986 permits percent-encoded
    # bytes inside ``userinfo``, so it is the final ``@`` that delimits.
    let authorityStart = sep + 3
    var j = authorityStart
    var at = -1
    while j < text.len:
      let ch = text[j]
      if ch == '@': at = j
      elif ch in {'/', '?', '#', '\\', '"', '\'', '`', '<', '>', ',', ';',
                  '(', ')', '[', ']', '{', '}', ' ', '\t', '\r', '\n'}:
        break
      inc j
    result.add(text[i ..< authorityStart])
    if at >= 0:
      result.add(urlUserinfoRedaction)
      result.add(text[at ..< j])
    else:
      result.add(text[authorityStart ..< j])
    i = j
