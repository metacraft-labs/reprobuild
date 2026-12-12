## `repro_core/url_redaction` -- the one helper a fetch, clone or refusal
## message passes a URL (or the whole message) through before anyone reads it.
##
## A fetch or clone URL can carry a credential in its userinfo
## (`https://user:secret@host/repo`) or its query (`?private_token=`), and
## reprobuild quotes such URLs in errors, refusals, logs and reports, as do
## git, ssh and curl, sometimes without the scheme. These cases pin what the
## helper hides (the whole userinfo, user and password alike, and every query
## value but a revision coordinate's) and what it keeps (scheme, host, port,
## path, query names, `?ref=`/`?rev=`-style coordinates, fragment, and every
## byte of text around the URL).
##
## Pure string functions: no fixture, no mocks. The sites that use them are
## pinned by `libs/repro_workspace_vcs/tests/t_fetch_and_clone_messages_redact_url_credentials.nim`
## and `libs/repro_cli_support/tests/t_workspace_failure_report_redacts_url_credentials.nim`.
##
## Falsifiable: end the authority at a sub-delimiter (`;`, `,`, `(`, `'`) and
## a password holding one is printed; stop at a `/`, `?` or `#` without
## following a `user:password` authority to its `@` and a password holding one
## is printed; resume the scan after the authority instead of after the `@`
## and the second URL of `…@a,https://u:t@b` keeps its credential; keep query
## values and a presigned URL's signature is printed; match a known URL only
## with its scheme and ssh's `user:token@host` echo keeps its token; redact
## the whole URL and the host/path assertions fail.

import std/[strutils, unittest]

import repro_core/url_redaction

suite "url credential redaction":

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
                 "../sibling", "no url here :// at all", "mail me@host", "",
                 "https://registry.example/@scope/pkg",
                 "https://host:8443/@scope/pkg", "git+file:///C:/x@y",
                 "see https://host/r (mail me@host)"]:
      check redactUrlUserinfo(text) == text
      check redactUrlCredentials(text) == text

  test "a password holding an unencoded /, ?, # or space is hidden whole":
    # git refuses such a URL and quotes it back whole. An authority cut short
    # by the byte before any @ that reads as user:password is followed to the
    # @ a host follows; in a URL set off by a quote, past a space too.
    for url in ["https://u:pa/ss@host/r", "https://u:pa?ss@host/r",
                "https://u:pa#ss@host/r", "https://u:pass/@host/r",
                "https://u:p/a@ss@host/r", "https://u:it's/x@host/r",
                "https://u:pa ss@host/r", "https://u:p a/b c@host/r"]:
      let quoted = "fatal: unable to access '" & url & "/': URL rejected"
      let shown = redactUrlUserinfo(quoted)
      checkpoint(quoted & " -> " & shown)
      check shown ==
        "fatal: unable to access 'https://***@host/r/': URL rejected"
      check redactUrlCredentials(quoted) == shown

  test "extra slashes after the scheme do not hide the userinfo":
    check redactUrlUserinfo("https:///u:pw@host/r") == "https:///***@host/r"
    check redactUrlUserinfo("see https:////u:pw@host/r") ==
      "see https:////***@host/r"

  test "one URL value: its userinfo runs to the @ before its host":
    # A value has no neighbours, so whatever bytes precede the host's @ are
    # userinfo: a space, a token holding /, an @ and a / together.
    for url in ["https://u:pa ss@host/r", "https://tok/en+x@host/r",
                "https://u:p@ss/wd@host/r", "https://u:pa?ss@host/r",
                "https://u:pa#ss@host/r", "https://u:pass/@host/r",
                "https://user:secret@host/r"]:
      checkpoint(url)
      check redactUrl(url) == "https://***@host/r"
    check redactUrl("https:///u:pw@host/r") == "https:///***@host/r"
    # An @ in the query is not the host's, and its value goes with the query.
    check redactUrl("https://u:t@host/r?e=a@b.example") ==
      "https://***@host/r?e=***"
    # Not userinfo: an @ opening a path segment, a port, a scp-like remote.
    for url in ["https://registry.example/@scope/pkg",
                "https://host:8443/@scope/pkg", "git@github.com:org/repo.git",
                "https://host/repo.git", "/srv/git/repo.git"]:
      check redactUrl(url) == url
    # An @ in a value's path that a host follows reads as the end of its
    # userinfo: hiding a path segment is the side that prints nothing.
    check redactUrl("https://host/a@b/c") == "https://***@b/c"

  test "query values are hidden and their names kept":
    check redactUrlCredentials("https://h/a.tgz?private_token=t0k3n" &
      "&X-Amz-Credential=AKIA%2F1&X-Amz-Signature=s1g#frag") ==
      "https://h/a.tgz?private_token=***&X-Amz-Credential=***" &
      "&X-Amz-Signature=***#frag"
    check redactUrlCredentials(
      "unable to download 'https://h/a?sv=2026&sig=x': 403") ==
      "unable to download 'https://h/a?sv=***&sig=***': 403"
    # A pair with no `=` may be a token itself; an empty query stays.
    check redactUrlCredentials("https://h/a?BareToken42") == "https://h/a?***"
    check redactUrlCredentials("https://h/a? retry") == "https://h/a? retry"
    # The userinfo goes too; redactUrlUserinfo keeps the query.
    check redactUrlCredentials("https://u:p@h/a?token=t&x=1") ==
      "https://***@h/a?token=***&x=***"
    check redactUrlUserinfo("https://u:p@h/a?token=t") ==
      "https://***@h/a?token=t"
    # A revision coordinate is what a reader of a failed fetch checks, and
    # stays -- unless its value holds an `@`.
    check redactUrlCredentials("error: cannot fetch 'git+https://h/r.git" &
      "?ref=main&rev=0123abcd&dir=sub&narHash=sha256-AbC%2B%3D'") ==
      "error: cannot fetch 'git+https://h/r.git" &
      "?ref=main&rev=0123abcd&dir=sub&narHash=sha256-AbC%2B%3D'"
    check redactUrlCredentials("https://h/o/r?subdir=pkg&token=t#head") ==
      "https://h/o/r?subdir=pkg&token=***#head"
    check redactUrlCredentials("https://h/r?ref=u:p@inner&Ref=x") ==
      "https://h/r?ref=***&Ref=***"
    check redactUrl("https://u:p@h/r?ref=v1&private_token=t") ==
      "https://***@h/r?ref=v1&private_token=***"
    # A URL nested in another is redacted too.
    check redactUrlCredentials("https://h/web/https://u:p@inner/x?token=t") ==
      "https://h/web/https://***@inner/x?token=***"

  test "known URLs: the credential goes wherever the text echoes it":
    # Without the scheme: ssh and git's own protocol name the host that way.
    check redactUrlCredentials(
      "user:pw-s3cret@host: Permission denied (publickey).",
      ["ssh://user:pw-s3cret@host/r"]) ==
      "***@host: Permission denied (publickey)."
    check redactUrlCredentials(
      "fatal: unable to look up user:pw-s3cret@host (port 9418)",
      ["git://user:pw-s3cret@host/r"]) ==
      "fatal: unable to look up ***@host (port 9418)"
    # Percent-decoded, and the password on its own.
    check redactUrlCredentials("as u:p@ss-w0rd@host then p@ss-w0rd again",
      ["https://u:p%40ss-w0rd@host/r"]) == "as ***@host then *** again"
    # A password holding a space, which the scan of running text stops at.
    check redactUrlCredentials(
      "fatal: unable to access 'https://u:pa ss-w0rd@host/r/'",
      ["https://u:pa ss-w0rd@host/r"]) ==
      "fatal: unable to access 'https://***@host/r/'"
    # A login name with no password is no credential, and no URL leaves the
    # text as redactUrlCredentials(text) leaves it.
    check redactUrlCredentials("git@host: Permission denied (publickey).",
      ["ssh://git@host/r"]) == "git@host: Permission denied (publickey)."
    check redactUrlCredentials("https://u:t@h/x?k=v", newSeq[string]()) ==
      "https://***@h/x?k=***"

  test "redacting twice is redacting once":
    for text in ["https://user:secret@host/repo",
                 "a https://u:secret@h/x,https://v:secret@i/y b"]:
      let once = redactUrlUserinfo(text)
      check redactUrlUserinfo(once) == once
    for text in ["https://u:p@h/a?private_token=t#f", "https://u:pa/ss@host/r"]:
      let once = redactUrlCredentials(text)
      check redactUrlCredentials(once) == once
      check redactUrl(redactUrl(text)) == redactUrl(text)
