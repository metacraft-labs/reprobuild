## The client's extractor reads a source archive's paths as the client's
## file system will.
##
## * A member whose path has a component the file system may take for
##   `.git` is refused: `.git` itself in any version's archive, and the
##   names Windows and HFS+ fold into it (`.git.`, `.git `, `GIT~1`,
##   `.git::$INDEX_ALLOCATION`, `.git` with code points HFS+ ignores). A
##   longer name (`.github`, `.gitignore`) is a name like any other.
## * A link is matched whatever its letter case: on a case-insensitive file
##   system `a/UP` is the link `a/up`, so a link reaching through it
##   reaches through a link and is refused.

# The test owns its binary-cache route: the import removes the caller's
# cache variables and switches the cache off (repro_test_support/binary_cache_route).
import repro_test_support/binary_cache_route
import std/[os, strutils, tempfiles, unittest]

import repro_nimble_fetch

import ./fetch_fixtures

proc verdict(work, label: string; members: seq[TarMember]): string =
  ## The extractor's rule for ``members``, or `accepted`.
  let staging = work / label
  createDir(staging)
  result = "accepted"
  try:
    discard extractArchive(tarOf(members), staging,
      ExtractOptions(limits: DefaultExtractLimits))
  except ExtractRefusal as e:
    result = $e.rule
    checkpoint label & ": " & e.msg

suite "the extractor reads paths as the client's file system will":
  test "a member path a file system may take for .git is refused":
    let work = createTempDir("npc-extract-git-names-", "")
    let benign = regular("pkg.nimble", "version = \"1.0.0\"\n")
    var i = 0
    for n in [".git", ".GIT", ".git.", ".git ", ".Git. .", "GIT~1",
              "git~1..", ".git::$INDEX_ALLOCATION", "x\\.git",
              ".g\u200Cit", "\uFEFF.git"]:
      inc i
      checkpoint n.escape()
      check verdict(work, "name-" & $i, @[benign,
        regular("sub/" & n & "/config", "[core]\n")]) == $xrName
      check verdict(work, "top-" & $i, @[benign,
        regular(n & "/HEAD", "x\n")]) == $xrName
    for n in [".github", ".gitignore", ".gitx", "x.git", "GIT~2", "git~10"]:
      inc i
      checkpoint n.escape()
      check verdict(work, "kept-" & $i, @[benign,
        regular("sub/" & n & "/x", "x\n")]) == "accepted"

  test "a link reached through another letter case is a link":
    let work = createTempDir("npc-extract-folded-links-", "")
    let benign = regular("pkg.nimble", "version = \"1.0.0\"\n")
    check verdict(work, "exact", @[benign, regular("a/f", "x\n"),
      linkMember("a/up", ".."), linkMember("b", "a/up/..")]) ==
        $xrLinkOutside
    check verdict(work, "folded", @[benign, regular("a/f", "x\n"),
      linkMember("a/up", ".."), linkMember("b", "a/UP/..")]) ==
        $xrLinkOutside
    check verdict(work, "folded-to-file", @[benign, regular("a/f", "x\n"),
      linkMember("a/up", ".."), linkMember("c", "a/Up")]) == $xrLinkOutside
    check verdict(work, "inside", @[benign, regular("a/f", "x\n"),
      linkMember("a/up", ".."), linkMember("c", "a/F")]) == "accepted"
    # A link whose own name holds capitals is found from a lower-case path.
    check verdict(work, "folded-stored", @[benign, regular("A/f", "x\n"),
      linkMember("A/Up", ".."), linkMember("b", "a/up/..")]) ==
        $xrLinkOutside
