## `redactCredentials`: what tool provisioning says and records keeps a URL's
## host and path and drops the credentials quoted with it -- a URL's userinfo
## and query values, and a Nix configuration line Nix quoted.

import std/unittest

import repro_core/credential_redaction

const R = urlUserinfoRedaction

suite "credential redaction":

  test "a password holding sub-delims is redacted whole":
    check redactCredentials("get https://u:pa;ss,w(o)r'd@host/x failed") ==
      "get https://" & R & "@host/x failed"
    check redactUrlUserinfo("'https://u:it's@host'") ==
      "'https://" & R & "@host'"
    # Punctuation around a URL with no userinfo is copied as it is.
    check redactCredentials("(see https://host/x), or 'https://host'.") ==
      "(see https://host/x), or 'https://host'."

  test "query values go, names, path and fragment stay":
    check redactCredentials(
      "https://h/a.tgz?private_token=t0k&X-Amz-Signature=s1g#frag") ==
      "https://h/a.tgz?private_token=" & R & "&X-Amz-Signature=" & R & "#frag"
    check redactCredentials("unable to download 'https://h/a?sig=x': 403") ==
      "unable to download 'https://h/a?sig=" & R & "': 403"
    # A pair with no `=` may be a token itself.
    check redactCredentials("https://h/a?BareToken42") == "https://h/a?" & R
    check redactCredentials("https://h/a? retry") == "https://h/a? retry"
    # The push transcript's redaction keeps the query.
    check redactUrlUserinfo("https://u:p@h/a?ref=main") ==
      "https://" & R & "@h/a?ref=main"

  test "a URL nested in another is redacted too":
    check redactCredentials("https://h/web/https://u:p@inner/x?token=t") ==
      "https://h/web/https://" & R & "@inner/x?token=" & R

  test "a Nix configuration line Nix rejects is not quoted":
    check redactCredentials("error: syntax error in configuration line " &
      "'access-tokens example.invalid=T0KEN' in \"NIX_CONFIG\"") ==
      "error: syntax error in configuration line '" & R &
      "' in \"NIX_CONFIG\""
    check redactCredentials("error: syntax error in configuration line " &
      "'extra-substituters https://u:p@c.example'") ==
      "error: syntax error in configuration line '" & R
    check redactCredentials("access-tokens = github.com=T0KEN\n" &
      "extra-access-tokens gitlab.example=T1\nthe setting 'access-tokens'") ==
      "access-tokens = " & R & "\nextra-access-tokens " & R &
      "\nthe setting 'access-tokens'"

  test "text with no credential is returned byte-for-byte, and twice is once":
    for text in ["", "no url here :// at all", "file:///tmp/x.tar.gz",
                 "https://h:8443/p/a.tgz#sha256", "git@github.com:o/r.git",
                 "nix build nixpkgs#hello: exit 1"]:
      check redactCredentials(text) == text
    let once = redactCredentials("https://u:p@h/a?t=1 and access-tokens x=y")
    check redactCredentials(once) == once
