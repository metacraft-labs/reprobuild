## `redactUrlUserinfo` — the one helper a fetch, clone or refusal message
## passes a URL (or the whole message) through before anyone reads it.
##
## A fetch or clone URL can carry a credential in its userinfo
## (`https://user:secret@host/repo`), and reprobuild quotes such URLs in
## errors, refusals and logs. These cases pin what the helper hides (the whole
## userinfo, user and password alike) and what it keeps (scheme, host, port,
## path, and every byte of text around the URL).
##
## Pure string function: no fixture, no mocks. The sites that use it are
## pinned by `libs/repro_workspace_vcs/tests/t_fetch_and_clone_messages_redact_url_credentials.nim`.
##
## Falsifiable: end the authority at a sub-delimiter (`;`, `,`, `(`, `'`) and
## a password holding one is printed; resume the scan after the authority
## instead of after the `@` and the second URL of `…@a,https://u:t@b` keeps
## its credential; redact the whole URL and the host/path assertions fail.

import std/[strutils, unittest]

import repro_core/url_redaction

suite "redactUrlUserinfo":

  test "user and password become *** and the host and path stay":
    check redactUrlUserinfo("https://user:secret@host/repo") ==
      "https://***@host/repo"
    check urlUserinfoRedaction == "***"
    # A token alone, as a forge's CI helper writes it, and a user name alone.
    check redactUrlUserinfo("https://x-access-token:secret@github.com/o/r.git") ==
      "https://***@github.com/o/r.git"
    check redactUrlUserinfo("https://secret@host/repo") ==
      "https://***@host/repo"
    check redactUrlUserinfo("ssh://git@host:2222/org/repo") ==
      "ssh://***@host:2222/org/repo"

  test "a password holding sub-delimiters or a raw @ is hidden whole":
    # RFC 3986 allows ' ( ) , ; ! $ & * + = unencoded in userinfo.
    for password in ["se;cret", "se,cret", "se(cr)et", "se'cret",
                     "s!e$c&r*e+t=", "se@cret", "se%40cret", "se:cret"]:
      let url = "https://user:" & password & "@host/repo"
      let shown = redactUrlUserinfo(url)
      checkpoint(url & " -> " & shown)
      check shown == "https://***@host/repo"
      check "cr" notin shown

  test "every URL in a message is redacted, with or without delimiters":
    let text = "fatal: unable to access 'https://u1:secret@a.invalid/x/': " &
      "failed\nalso https://u2:secret@b.invalid/y,https://u3:secret@c.invalid/z" &
      " and (http://u4:secret@d.invalid:8080)"
    let shown = redactUrlUserinfo(text)
    checkpoint(shown)
    check "secret" notin shown
    check shown.count("***@") == 4
    for kept in ["fatal: unable to access 'https://***@a.invalid/x/': failed\n",
                 "also https://***@b.invalid/y,https://***@c.invalid/z",
                 " and (http://***@d.invalid:8080)"]:
      check kept in shown

  test "hosts in brackets, ports, queries and fragments survive":
    check redactUrlUserinfo("https://u:secret@[::1]:8443/p") ==
      "https://***@[::1]:8443/p"
    check redactUrlUserinfo("http://u:secret@127.0.0.1:8080/r.git") ==
      "http://***@127.0.0.1:8080/r.git"
    check redactUrlUserinfo("https://u:secret@host?x=1#f") ==
      "https://***@host?x=1#f"
    check redactUrlUserinfo("https://u:secret@host") == "https://***@host"

  test "text with no credential is returned byte-for-byte":
    for text in ["https://host/repo", "https://host/a@b/c", "file:///tmp/r@x",
                 "git@github.com:org/repo.git", "/srv/git/repo.git",
                 "../sibling", "no url here :// at all", "mail me@host", ""]:
      check redactUrlUserinfo(text) == text

  test "redacting twice is redacting once":
    for text in ["https://user:secret@host/repo",
                 "a https://u:secret@h/x,https://v:secret@i/y b"]:
      let once = redactUrlUserinfo(text)
      check redactUrlUserinfo(once) == once
