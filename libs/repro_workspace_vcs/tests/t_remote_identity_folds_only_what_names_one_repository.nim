## `canonicalRemoteIdentity` answers "do these two fetch URLs name the same
## repository" for the shared clone pool. Its documented folds: the scheme, a
## trailing `.git` or `/`, userinfo, host case, a redundant DEFAULT port and
## empty path segments. Its documented non-folds: path case, path
## punctuation and a non-default port.
##
## `urlSlug` is the pool's on-disk NAME for a URL (its documented examples
## are checked verbatim), and `isLocalRemoteSpelling` is git's own rule for
## when a spelling is a path: a scheme-less spelling is scp-like only if no
## slash comes before its first colon.

import std/unittest

import shared_clones

suite "remote identity":
  test "the documented folds: scheme, .git, trailing slash, userinfo, host case, default port, empty segments":
    const want = "github.com/org/repo"
    for spelled in [
        "https://github.com/org/repo",
        "https://github.com/org/repo.git",
        "https://github.com/org/repo.GIT",
        "https://github.com/org/repo.git/",
        "ssh://git@github.com/org/repo.git",
        "git@github.com:org/repo.git",
        "https://alice@github.com/org/repo",
        "https://GitHub.COM/org/repo",
        "https://github.com:443/org/repo",
        "ssh://git@github.com:22/org/repo",
        "git://github.com:9418/org/repo",
        "http://github.com:80/org/repo",
        "https://github.com//org///repo"]:
      checkpoint(spelled)
      check canonicalRemoteIdentity(spelled) == want

  test "the documented non-folds: path case and a non-default port":
    check canonicalRemoteIdentity("https://github.com/Org/Repo") ==
      "github.com/Org/Repo"
    check canonicalRemoteIdentity("https://h:8443/o/r") == "h:8443/o/r"
    check canonicalRemoteIdentity("http://h:443/o/r") == "h:443/o/r"
    check canonicalRemoteIdentity("https://h:22/o/r") == "h:22/o/r"
    check canonicalRemoteIdentity("https://h/a:b/r") !=
      canonicalRemoteIdentity("https://h/a_b/r")

  test "the slug's documented examples":
    check urlSlug("https://github.com/org/repo.git") == "github.com/org/repo.git"
    check urlSlug("git@github.com:org/repo.git") == "github.com/org/repo.git"
    check urlSlug("file:///tmp/origin-lib-a.git") == "_local_/tmp/origin-lib-a.git"
    check urlSlug("/tmp/origin-lib-a.git") == "_local_/tmp/origin-lib-a.git"

  test "a slash before the first colon makes a path; none makes an scp-like host":
    check isLocalRemoteSpelling("dir/sub:name")
    check isLocalRemoteSpelling("./a:b")
    check isLocalRemoteSpelling("C:/repos/lib")
    check isLocalRemoteSpelling("d:\\repos\\lib")
    check isLocalRemoteSpelling("relative-dir")
    check isLocalRemoteSpelling("file:relative")
    check not isLocalRemoteSpelling("host:o/r")
    check not isLocalRemoteSpelling("git@host:o/r.git")
    check not isLocalRemoteSpelling("https://host/o/r")
