## The values a committed file hands to a VCS command line, and the paths a
## run deletes beneath a cache root, are refused by `vcs_argv_values` before
## any subprocess or `removeDir` sees them. Each case below states one clause
## of that module's documented rule and checks it from the outside: the
## refusal text a caller shows, or what is (and is not) left on disk.

import std/[os, strutils, tempfiles, unittest]

import vcs_argv_values

suite "vcs_argv_values":
  test "a value that git would read as an option is option-shaped, leading whitespace included":
    check gitOptionShaped("--upload-pack=touch /tmp/x")
    check gitOptionShaped("-c")
    # Some callers strip a value before it reaches argv, so whitespace in
    # front of the dash must not hide it.
    check gitOptionShaped("  --config=core.sshCommand=x")
    check gitOptionShaped("\t-x")
    check not gitOptionShaped("https://example.invalid/o/r")
    check not gitOptionShaped("main")
    check not gitOptionShaped("refs/heads/a-b")
    check not gitOptionShaped("")

  test "a shown value is escaped, quoted and bounded at 120 characters":
    check argvValueShown("a\nb") == "\"a\\x0Ab\""
    check argvValueShown("say \"hi\"") == "\"say \\\"hi\\\"\""
    let exact = "x".repeat(120)
    check argvValueShown(exact) == "\"" & exact & "\""
    let longer = "y".repeat(121)
    check argvValueShown(longer) == "\"" & "y".repeat(120) & "...\""

  test "one path component: every documented refusal, and an ordinary name accepted":
    check pathComponentRejection("") == "is empty"
    check pathComponentRejection("a\0b") == "contains a control character"
    check pathComponentRejection("a\nb") == "contains a control character"
    check pathComponentRejection("a\x7fb") == "contains a control character"
    check pathComponentRejection("a/b") == "contains a path separator"
    check pathComponentRejection("a\\b") == "contains a path separator"
    check pathComponentRejection("a..b") == "contains '..'"
    check pathComponentRejection(".hidden") == "begins with '.'"
    check pathComponentRejection("-rf") == "begins with '-'"
    check pathComponentRejection("nim-cli-spec") == ""
    check pathComponentRejection("v1.2.3") == ""

  test "an exact object id is 40 or 64 hex digits and nothing else":
    check isExactObjectId("0123456789abcdef0123456789abcdef01234567")
    check isExactObjectId("0123456789ABCDEF0123456789abcdef01234567")
    check isExactObjectId("a".repeat(64))
    check not isExactObjectId("a".repeat(39))
    check not isExactObjectId("a".repeat(41))
    check not isExactObjectId("a".repeat(63))
    check not isExactObjectId("g".repeat(40))
    check not isExactObjectId("-" & "a".repeat(39))
    check not isExactObjectId("z".repeat(64))

  test "strictly inside never means the root itself or a sibling sharing its prefix":
    let root = getTempDir() / "argv-values-root"
    check strictlyInside(root / "a", root)
    check strictlyInside(root / "a" / "b", root)
    check not strictlyInside(root, root)
    check not strictlyInside(root & "/", root)
    check not strictlyInside(root & "-sibling" / "a", root)
    check not strictlyInside(root & "x", root)
    check not strictlyInside(root / ".." / "elsewhere", root)
    check not strictlyInside("/", "/")
    check strictlyInside("/a", "/")

  test "a contained delete: beneath the root, the root beneath the anchor, no link on the way":
    let scratch = createTempDir("argv-values-", "")
    defer: removeDir(scratch)
    let anchor = scratch / "workspace"
    let root = anchor / "cache"
    createDir(root / "real" / "deeper")
    writeFile(root / "real" / "deeper" / "file", "x")
    check containedPathRejection(root / "real" / "deeper" / "file", root,
        anchor) == ""
    check containedPathRejection(root / "not-yet" / "file", root, anchor) == ""

    # outside the root
    check containedPathRejection(scratch / "other", root, anchor).startsWith(
      "it is not beneath ")
    # a root that is not beneath the anchor it was given
    let strayRoot = scratch / "stray"
    createDir(strayRoot)
    check containedPathRejection(strayRoot / "x", strayRoot, anchor) ==
      "its root " & strayRoot & " is not beneath " & anchor

    # a link to a directory INSIDE the root is still a link: a delete beneath
    # the root never goes through one, whatever it points at
    createSymlink(root / "real", root / "link")
    let why = containedPathRejection(root / "link" / "deeper" / "file", root,
      anchor)
    check why == root / "link" & " is a symbolic link (or junction); " &
      "a delete beneath " & root & " never goes through one"
    check containedPathRejection(root / "link" / "deeper" / "file", root,
      anchor, act = "") == root / "link" & " is a symbolic link (or junction)"
    # the leaf may be a link: it is removed itself, never followed
    check containedPathRejection(root / "link", root, anchor) == ""

  test "removeContainedPath refuses with REFUSED: and removes nothing; a leaf link is unlinked, not followed":
    let scratch = createTempDir("argv-values-rm-", "")
    defer: removeDir(scratch)
    let root = scratch / "root"
    let outside = scratch / "outside"
    createDir(root)
    createDir(outside)
    writeFile(outside / "keep", "precious")

    var refused = ""
    try:
      removeContainedPath(outside / "keep", root)
    except OSError as err:
      refused = err.msg
    check refused.startsWith("REFUSED: not removing " & outside / "keep")
    check refused.endsWith("nothing was removed")
    check fileExists(outside / "keep")

    createSymlink(outside, root / "to-outside")
    removeContainedPath(root / "to-outside", root)
    check not symlinkExists(root / "to-outside")
    check fileExists(outside / "keep")

    createDir(root / "tree" / "sub")
    writeFile(root / "tree" / "sub" / "f", "x")
    removeContainedPath(root / "tree", root)
    check not dirExists(root / "tree")
