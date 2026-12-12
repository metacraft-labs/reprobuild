## Credentials in URLs quoted into messages.
##
## A fetch or clone URL can carry a credential in its ``userinfo``:
## ``https://<user>:<token>@<host>/<path>``, the form a forge's CI helper
## writes (``x-access-token:<token>@``) and the form a user types to clone a
## private repository without a credential helper. Reprobuild quotes such URLs
## in errors, refusals, logs and reports, and git's own output can quote them
## too. Every one of those messages passes the URL (or the whole message)
## through ``redactUrlUserinfo``, so a message names the host and path a reader
## needs and never the credential.
##
## This lives in `repro_core` so that every library that prints a URL —
## `repro_workspace_vcs`, `repro_cli_support`, the fetchers — redacts it the
## same way. `repro_cli_support` re-exports it.

import std/strutils

const urlUserinfoRedaction* = "***"
  ## What replaces the ``userinfo`` component of a URL quoted into a
  ## message: ``https://user:secret@host/repo`` reads
  ## ``https://***@host/repo``. The COMPONENT, not the URL: the host and path
  ## name the repository an operator has to reach, and withholding those makes
  ## a refusal unactionable.

const urlAuthorityEnd = {'/', '?', '#', '\\', '"', '`', '<', '>', '[', ']',
                         '{', '}', ' ', '\t', '\r', '\n'}
  ## Bytes that end a URL's authority wherever the URL is quoted: the RFC 3986
  ## delimiters (``/``, ``?``, ``#``), whitespace, and the quotes and brackets
  ## that never appear unencoded inside one. NOT the sub-delimiters
  ## (``'``, ``(``, ``)``, ``,``, ``;``, ``!``, ``$``, ``&``, ``*``, ``+``,
  ## ``=``): RFC 3986 allows them unencoded in ``userinfo``, so a password can
  ## contain them, and ending the authority at one would print the rest of it.

proc redactUrlUserinfo*(text: string): string =
  ## Replace the ``userinfo`` of every scheme-bearing URL in ``text`` with
  ## ``urlUserinfoRedaction``, and leave every other byte alone. ``text`` is
  ## one URL or free text quoting any number of them (a git transcript, a
  ## whole diagnostic).
  ##
  ## Only ``userinfo`` goes, so the redacted URL still names the host and the
  ## path. ``userinfo`` runs to the LAST ``@`` of the authority, because a
  ## password may hold a percent-encoded ``%40`` or, typed by hand, a raw
  ## ``@``. The scp-like SSH form (``git@host:path``) is left intact on
  ## purpose: its ``git@`` is a login name, the key never appears in the URL,
  ## and stripping it would delete a host coordinate while hiding nothing.
  ##
  ## After a redacted ``userinfo`` the scan resumes right after its ``@``, and
  ## after an authority without one it resumes at the authority's start, so a
  ## second URL that follows without a delimiter (``…@a,https://u:t@b``) is
  ## found and redacted as well.
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    let sep = text.find("://", start = i)
    if sep < 0:
      result.add(text[i .. ^1])
      return
    let authorityStart = sep + 3
    # A scheme is a non-empty run of RFC 3986 scheme bytes ending at ``://``.
    # Without one there is no URL here and ``://`` is ordinary text.
    var schemeStart = sep
    while schemeStart > i and text[schemeStart - 1] in
        {'a'..'z', 'A'..'Z', '0'..'9', '+', '-', '.'}:
      dec schemeStart
    result.add(text[i ..< authorityStart])
    if schemeStart == sep:
      i = authorityStart
      continue
    var j = authorityStart
    var at = -1
    while j < text.len and text[j] notin urlAuthorityEnd:
      if text[j] == '@': at = j
      inc j
    if at >= 0:
      result.add(urlUserinfoRedaction)
      result.add('@')
      i = at + 1
    else:
      i = authorityStart
