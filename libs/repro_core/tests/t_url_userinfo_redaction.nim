## `repro_core/url_redaction` -- the helper a fetch, clone or refusal message
## passes a URL (or the whole message) through before anyone reads it.
##
## These cases pin what it hides (the userinfo, and every query value but a
## revision coordinate's) and what it keeps (scheme, host, port, path, query
## names, `?ref=`/`?rev=`-style coordinates, a fragment that names a place, an
## SSH login name, and every byte of text around the URL).
##
## Pure functions: no fixture, no mocks. The sites that use them are pinned by
## `libs/repro_workspace_vcs/tests/t_fetch_and_clone_messages_redact_url_credentials.nim`
## and `libs/repro_cli_support/tests/t_workspace_failure_report_redacts_url_credentials.nim`.

import std/[json, strutils, times, unittest]

import repro_core/url_redaction

proc quotedByAGcSafeCaller(url: string): seq[string] {.gcsafe.} =
  ## Every entry point can be called from a ``gcsafe`` proc: the HTTP client
  ## quotes URLs from one. This is checked when the test is compiled.
  @[redactUrl(url), redactUrlCredentials(url),
    redactUrlCredentials(url, [url]), redactUrlUserinfo(url)]

suite "url credential redaction":

  test "a gcsafe caller can quote a URL":
    for shown in quotedByAGcSafeCaller("https://u:t0k3n@h/r"):
      check shown == "https://***@h/r"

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
      "ssh://git@host:2222/org/repo"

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
    for text in ["https://host/repo", "https://h.example/a@b/c", "file:///tmp/r@x",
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
                "https://u:pa?s s@host/r", "https://u:pa#s s@host/r",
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
    # A whole query value goes, whatever bytes it holds.
    for value in ["ab'cd", "ab\"cd", "ab`cd", "ab<cd>", "ab\\cd", "ab cd"]:
      checkpoint(value)
      check redactUrl("https://h/a?token=" & value) == "https://h/a?token=***"

  test "a password holding a bracket, a quote or a backslash is hidden whole":
    for mark in ["[", "]", "{", "}", "<", ">", "\"", "'", "`", "\\"]:
      let url = "https://user:s3" & mark & "cret@host/r"
      checkpoint(url)
      check redactUrl(url) == "https://***@host/r"
      check redactUrlCredentials(url) == "https://***@host/r"
      check redactUrlCredentials("cannot open " & url & " now") ==
        "cannot open https://***@host/r now"

  test "a login that a / or an @ splits is hidden whole in running text":
    for url in ["https://user:/s3cret@host/r", "https://user:12345/6@host/r",
                "https://t0ken/x@host/r", "https://user:a@b/s3cret@host/r",
                "https://user:a/b@c/s3cret@host/r",
                "https://user:a@b/s3cret-word@host.invalid/r"]:
      let shown = if ".invalid" in url: "https://***@host.invalid/r"
                  else: "https://***@host/r"
      checkpoint(url)
      check redactUrl(url) == shown
      check redactUrlCredentials(url) == shown
      check redactUrlCredentials("fatal: '" & url & "': 403") ==
        "fatal: '" & shown & "': 403"
    check redactUrlCredentials("open 'https://u:a@s3 cret@host/r' failed") ==
      "open 'https://***@host/r' failed"

  test "a login is hidden whatever follows its host":
    for (url, shown) in [
        ("https://user:s3cret@github.com:org/repo.git",
          "https://***@github.com:org/repo.git"),
        ("ssh://git:s3cret@github.com:org/r.git",
          "ssh://***@github.com:org/r.git"),
        ("https://user:s3cret@host|x", "https://***@host|x"),
        ("https://user:s3cret@host&x", "https://***@host&x"),
        ("https://user:s3cret@$HOST/r", "https://***@$HOST/r"),
        ("https://user:s3cret@h\xC3\xB6st/r", "https://***@h\xC3\xB6st/r")]:
      checkpoint(url)
      check redactUrl(url) == shown
      check redactUrlCredentials(url) == shown
      check redactUrlCredentials("open '" & url & "': no") ==
        "open '" & shown & "': no"
      check "s3cret" notin withoutUrlCredentials(url)
      check "s3cret" notin redactUrlCredentials(%url).getStr
    check redactUrlCredentials("https://u:s3cret@host:8080: refused") ==
      "https://***@host:8080: refused"
    check redactUrlCredentials("git:s3cret-long@github.com:org: denied",
      ["ssh://git:s3cret-long@github.com:org/r.git"]) ==
      "***@github.com:org: denied"

  test "a password that starts with digits, or a bare token, is hidden whole":
    for url in ["https://user:/a#s3cret@host/r", "https://user:?a#s3cret@host/r",
                "https://user:123#s3cret@host/r", "https://ab#s3cret@host/r",
                "https://user:p@ss#w0rd@host/r", "https://ab?s3cret@host/r",
                "https://user:12<s3cret@host/r", "https://user:12\"s3cret@host/r",
                "https://ab\\s3cret@host/r"]:
      checkpoint(url)
      check redactUrl(url) == "https://***@host/r"
      check redactUrlCredentials(url) == "https://***@host/r"
      check redactUrlCredentials("open " & url & " now") ==
        "open https://***@host/r now"
    for password in [" s3cret", "'s3cret", "<s3cret", "\\s3cret"]:
      for user in ["user", "user.name"]:
        let url = "https://" & user & ":" & password & "@host/r"
        checkpoint(url)
        check redactUrlCredentials("open '" & url & "': no") ==
          "open 'https://***@host/r': no"
    # Not a login: a mail address in a query, a fragment of a dotted host.
    check redactUrl("https://host?mail=a@b.example") == "https://host?mail=***"
    check redactUrl("https://h.example#a@b") == "https://h.example#a@b"

  test "the text after a quoted URL is not read as its login":
    for text in ["open 'https://h:x/ y' and ops@corp.example",
                 "<a href=\"https://gitlab\">x</a> mail bob@corp.example"]:
      check redactUrlCredentials(text) == text

  test "running text without a login keeps the @ of its paths":
    for text in ["pkg https://h/x@v4", "https://github.example/a/b@main",
                 "https://[::1]:8080/r", "git@host.example:o/r",
                 "https://h/npm/p@1.3.0/x.js and https://h/r"]:
      check redactUrlCredentials(text) == text
    check redactUrlCredentials("https://user:a/b@1.3/r") == "https://***@1.3/r"
    check redactUrlCredentials("https://user:s3}cret@host/r") ==
      "https://***@host/r"
    check redactUrlCredentials(
      "fatal: unable to access 'https://user:a@b/s3cret-word@host/r/'",
      ["https://user:a@b/s3cret-word@host/r"]) ==
      "fatal: unable to access 'https://***@host/r/'"

  test "the login name of an SSH URL stays and its password goes":
    for scheme in ["ssh", "git+ssh", "ssh+git"]:
      let url = scheme & "://git@github.com/o/r.git"
      checkpoint(url)
      check redactUrl(url) == url
      check redactUrlCredentials("clone " & url & " failed") ==
        "clone " & url & " failed"
      check withoutUrlCredentials(url) == url
      check redactUrl(scheme & "://git:pw@h/r") == scheme & "://***@h/r"
      check withoutUrlCredentials(scheme & "://git:pw@h/r") ==
        scheme & "://git@h/r"
    # Elsewhere a user name alone may be a token.
    check redactUrl("https://git@h/r") == "https://***@h/r"

  test "a URL for a program loses its credential and stays usable":
    for (url, shown) in [
        ("https://u:t0k3n@h/r.git", "https://h/r.git"),
        ("https://t0k3n@h:8443/r.git", "https://h:8443/r.git"),
        ("https://u:t0k3n@h/r?ref=main&token=t&rev=0123",
          "https://h/r?ref=main&rev=0123"),
        ("https://h/r?token=t#head", "https://h/r#head"),
        ("https://h/r?token=t&dir=sub#head", "https://h/r?dir=sub#head"),
        ("https://h/r#access_token=t", "https://h/r"),
        ("https://h/r?token=a?b", "https://h/r"),
        ("https://h/r.git", "https://h/r.git"),
        # The `@` may be the path's: never another host without a mark.
        ("https://gitlab/team/app@next", "https://***@next"),
        ("https://localhost:3000/u/bob@corp.example/x",
          "https://***@corp.example/x"),
        ("ssh://git@github.com/o/r@main", "ssh://***@main"),
        ("https://u:t@gitlab/team/app@next", "https://***@next"),
        ("https://localhost:80?a@b", "https://***@b"),
        ("https://gitlab#x@y", "https://***@y"),
        ("https://user:pa/ss@h/r", "https://h/r"),
        ("git@github.com:o/r.git", "git@github.com:o/r.git"),
        ("/srv/git/r.git", "/srv/git/r.git")]:
      checkpoint(url)
      check withoutUrlCredentials(url) == shown

  test "a command's argument is redacted before it is quoted":
    # Quoted first, the password would be split at its own quote.
    check redactArgument("https://user:it's-s3cret@h/r") == "https://***@h/r"
    check redactArgument("--remote=https://user:it's s3cret@h/r") ==
      "--remote=https://***@h/r"
    for arg in ["", "-q", "--branch=main", "/srv/r", "a=b"]:
      check redactArgument(arg) == arg

  test "two URLs that read the same say that their credentials differ":
    check credentialsNote("https://u:a@h/r", "https://u:b@h/r") ==
      " (they differ in their credentials)"
    check credentialsNote("https://u:a@h/r", "https://u:a@h/r") == ""
    check credentialsNote("https://u:a@h/r", "https://u:a@h/s") == ""

  test "a JSON document is redacted value by value":
    let shown = redactUrlCredentials(%*{
      "fetchUrl": "https://user:p\"q\\r@host/r",
      "spaced": "https://user:pa ss@host/r",
      "login": "ssh://git@host/r",
      "count": 3,
      "none": nil,
      "https://u:t0k3n@h/key": true,
      "https://u:other@h/key": false,
      "rows": ["https://h/a?token=t", "clone of 'https://u:t@h/r' failed",
               "https://h/a?token=t answered 403", "plain",
               "https://h.example is down, see bob@corp.example",
               "https://user:12 34@h/r", "https://tok en@h/r",
               "https://user.name: s3cret@h/r"]})
    let large = parseJson("18446744073709551616")
    check $redactUrlCredentials(large) == $large
    check shown == %*{
      "fetchUrl": "https://host/r",
      "spaced": "https://***@host/r",
      "login": "ssh://git@host/r",
      "count": 3,
      "none": nil,
      "https://***@h/key": true,
      "https://***@h/key*": false,
      "rows": ["https://h/a", "clone of 'https://***@h/r' failed",
               "https://h/a?token=*** answered 403", "plain",
               "https://h.example is down, see bob@corp.example",
               "https://***@h/r", "https://***@h/r",
               "https://***@h/r"]}

  test "a long line of URLs is read in time":
    # Text from a remote ends up here, so the work has to stay linear and
    # the call depth bounded, whatever the line holds.
    for part in ["a://", "a://#", "a://?", "'https://b:c/ ", "'https://b:c/",
                 "https://b:c/", "a://@", "@", "a://b:c@", "a://b?c=", "[",
                 "a://b@[", "://", "\"a://b\">",
                 "'a://b< "]:
      checkpoint(part)
      let text = part.repeat(1_000_000 div part.len)
      let start = cpuTime()
      let shown = redactUrlCredentials(text)
      discard redactUrl(text)
      check shown.len > 0
      check cpuTime() - start < 60.0
    let deep = redactUrlCredentials("a://#".repeat(40) & "https://u:t0k3n@h/r")
    checkpoint(deep)
    check "t0k3n" notin deep

  test "an @ before a version in the path is not a login's":
    for url in ["https://cdn.example/npm/left-pad@1.3.0/index.js",
                "https://cdn.example/react@18/index.js",
                "https://cdn.example/std@v0.224.0/mod.ts",
                "https://cdn.example/p@1.0.0-rc.1/x",
                "https://github.example/actions/checkout@v4",
                "https://[::1]:8443/npm/left-pad@1.3.0/x.js",
                "https://[2001:db8::1]/@scope/pkg",
                "https://host:8443/p@1.3.0/x", "https://10.0.0.1/p@1.3.0/x"]:
      checkpoint(url)
      check redactUrl(url) == url
      check redactUrlCredentials(url) == url
    check redactUrl("https://u:t0k3n@cdn.example/p@1.3.0/x") ==
      "https://***@cdn.example/p@1.3.0/x"

  test "an @ in the path that may be a login's still hides what precedes it":
    # Nothing says that `tok` is a host, or that `u:p.w` is not a login ...
    check redactUrl("https://tok/en@1.3.0/r") == "https://***@1.3.0/r"
    check redactUrl("https://u:p.w/x@10.1/r") == "https://***@10.1/r"
    check redactUrl("https://u:p.w/a@b/x@10.1/r") == "https://***@10.1/r"
    # ... and a token can hold a dot, when a host follows the `@`.
    for host in ["host", "h.example", "10.0.0.1", "[::1]", "10.1:8080",
                 "3com"]:
      checkpoint(host)
      check redactUrl("https://t0.k3n/x@" & host & "/r") ==
        "https://***@" & host & "/r"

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
    # Neither is the padding of a token a `=`.
    check redactUrlCredentials("https://h/a?dG9rZW4xMjM=") == "https://h/a?***"
    check redactUrlCredentials("https://h/a#dG9rZW4=") == "https://h/a#***"
    check redactUrlCredentials("https://h/a?ref=&x==") == "https://h/a?ref=&***"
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

  test "a fragment's values are hidden and one that names a place is kept":
    for (url, shown) in [
        ("https://h/p#access_token=t0k3n", "https://h/p#access_token=***"),
        ("https://h/p#access_token=t0k3n&state=s1",
          "https://h/p#access_token=***&state=***"),
        ("https://h/p?a=1#access_token=t0k3n",
          "https://h/p?a=***#access_token=***"),
        ("https://u:p@h/p#access_token=t0k3n",
          "https://***@h/p#access_token=***"),
        ("https://h/cb#/done?code=t0k3n", "https://h/cb#/done?code=***")]:
      checkpoint(url)
      check redactUrl(url) == shown
      check redactUrlCredentials(url) == shown
      check redactUrlCredentials("cannot open '" & url & "': 403") ==
        "cannot open '" & shown & "': 403"
      check redactUrlCredentials(shown) == shown
    # A place, a revision or a flake's output is what a reader looks for.
    for url in ["https://h/r#head", "https://h/r#pkgs.hello", "https://h/r#",
                "git+https://h/r?branch=main#0123abcd"]:
      check redactUrl(url) == url
      check redactUrlCredentials(url) == url
    check redactUrlUserinfo("https://u:p@h/p#access_token=t") ==
      "https://***@h/p#access_token=t"

  test "a URL nested in a query name or a fragment loses its credential":
    check redactUrlCredentials("https://h/web#https://u:t0k3n@inner/r") ==
      "https://h/web#https://***@inner/r"
    check redactUrlCredentials("https://h/a?k=v#https://u:t0k3n@inner/r") ==
      "https://h/a?k=***#https://***@inner/r"
    check redactUrlCredentials("https://h/a?https://u:t0k3n@inner/r?x=1") ==
      "https://h/a?***"
    check redactUrl("https://proxy.example/https://u:t0k3n@inner/r") ==
      "https://proxy.example/https://***@inner/r"

  test "a byte right after a query value goes with it":
    # A value may hold a `)`, `,` or `:`; stopping at one would print the
    # rest. What follows the next space is text again.
    for mark in [")", ",", ":", "),"]:
      let text = "(see https://h/a?token=t0" & mark & "k3n" & mark & " next"
      checkpoint(text)
      check redactUrlCredentials(text) == "(see https://h/a?token=*** next"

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
    # A query value on its own.
    check redactUrlCredentials("fatal: '/a.tgz?private_token=t0k3n-long' 403",
      ["https://h/a.tgz?private_token=t0k3n-long"]) ==
      "fatal: '/a.tgz?private_token=***' 403"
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
