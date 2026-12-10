## How `clone_integrity` judges and words what a probe found
## (`repro health`, "Clone integrity"):
##
## * a ref naming a missing object is a LOST COMMIT when it is a branch or
##   HEAD, REFETCHABLE when it is a remote-tracking ref, and a missing object
##   otherwise;
## * a clone is CORRUPT when its multi-pack-index is stale or any broken ref
##   is not refetchable; it HAS FINDINGS when anything at all was found;
## * each finding is described with the reflog's last word when there is one;
## * a multi-pack-index names its packs in its PNAM chunk, and the header's
##   pack count must agree; an index is STALE when a pack it names has lost
##   either its `.idx` or its `.pack`.

import std/[os, osproc, strutils, tempfiles, unittest]

import clone_integrity

proc be32(v: int): string =
  for shift in [24, 16, 8, 0]: result.add(char((v shr shift) and 0xff))

proc be64(v: int): string = be32(0) & be32(v)

proc midx(declaredPacks: int; names: openArray[string]): string =
  ## A minimal version-1 multi-pack-index: header, a PNAM chunk and the
  ## table's terminating entry.
  var pnam = ""
  for n in names: pnam.add(n & "\0")
  let tableEnd = 12 + 2 * 12
  result = "MIDX" & "\x01\x01\x01\x00" & be32(declaredPacks)
  result.add("PNAM" & be64(tableEnd))
  result.add("\0\0\0\0" & be64(tableEnd + pnam.len))
  result.add(pnam)

proc git(cwd: string; args: varargs[string]): string =
  var cmd = "git -C " & quoteShell(cwd) &
    " -c user.name=t -c user.email=t@t.invalid -c commit.gpgsign=false"
  for a in args: cmd.add(" " & quoteShell(a))
  let (output, code) = execCmdEx(cmd)
  doAssert code == 0, cmd & "\n" & output
  output.strip()

proc report(refs: varargs[BrokenRef]): CloneIntegrityReport =
  result.checked = true
  for r in refs: result.brokenRefs.add(r)

suite "clone integrity findings":
  test "a broken ref is classified by where it lives":
    check classifyBrokenRef("refs/remotes/origin/main") == brkRefetchable
    check classifyBrokenRef("refs/heads/feature") == brkLostCommit
    check classifyBrokenRef("HEAD") == brkLostCommit
    check classifyBrokenRef("refs/tags/v1.0") == brkMissingObject
    check classifyBrokenRef("refs/stash") == brkMissingObject

  test "only refetchable refs: a finding, but not corruption":
    let r = report(BrokenRef(name: "refs/remotes/origin/main",
      objectId: "a".repeat(40), kind: brkRefetchable))
    check r.hasFindings
    check not r.isCorrupt
    check r.describeRefetchable("ws/app") ==
      @["ws/app: 1 remote-tracking ref(s) name missing objects (refetchable)"]
    check r.describeLostCommits("ws/app").len == 0

  test "a tag naming a missing object is corruption, and described as such":
    let r = report(BrokenRef(name: "refs/tags/v1", objectId: "b".repeat(40),
      kind: brkMissingObject))
    check r.hasFindings
    check r.isCorrupt
    check r.otherMissingRefs.len == 1
    check r.describeLostCommits("ws/app") == @["ws/app: ref refs/tags/v1 at " &
      "b".repeat(40) & " (no reflog entry) names an object that could not " &
      "be found in this clone"]

  test "a lost commit names the reflog's last entry when there is one":
    let r = report(
      BrokenRef(name: "refs/heads/wip", objectId: "c".repeat(40),
        kind: brkLostCommit, reflogMessage: "commit: half done"),
      BrokenRef(name: "refs/heads/old", objectId: "d".repeat(40),
        kind: brkLostCommit))
    check r.isCorrupt
    check r.lostCommits.len == 2
    check r.describeLostCommits("ws/app") == @[
      "ws/app: lost commit refs/heads/wip at " & "c".repeat(40) &
        " (last reflog entry: \"commit: half done\"): the commit could not " &
        "be found in this clone",
      "ws/app: lost commit refs/heads/old at " & "d".repeat(40) &
        " (no reflog entry): the commit could not be found in this clone"]

  test "a clean report has no findings and is not corrupt":
    let r = report()
    check not r.hasFindings
    check not r.isCorrupt
    check r.describeFindings("ws/app").len == 0

  test "the PNAM chunk's names are read, and a header that disagrees is refused":
    check parseMultiPackIndexPackNames(midx(2, ["pack-a.idx", "pack-b.idx"])) ==
      @["pack-a.idx", "pack-b.idx"]
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(midx(3, ["pack-a.idx",
          "pack-b.idx"]))
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(midx(1, ["pack-a.idx",
          "pack-b.idx"]))
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames("XDIM" & midx(1, ["pack-a.idx"])[4 .. ^1])

  test "a pack that lost only its .pack makes the multi-pack-index stale":
    let scratch = createTempDir("clone-integrity-", "")
    defer: removeDir(scratch)
    let repo = scratch / "repo"
    createDir(repo)
    discard git(repo, "init", "-q", "-b", "main")
    for i in 1 .. 2:
      writeFile(repo / ("f" & $i), $i & "\n")
      discard git(repo, "add", ".")
      discard git(repo, "commit", "-q", "-m", $i)
      discard git(repo, "repack", "-q")
    discard git(repo, "multi-pack-index", "write")
    let packDir = repo / ".git" / "objects" / "pack"
    var idxNames: seq[string]
    for kind, path in walkDir(packDir):
      if path.endsWith(".idx"): idxNames.add(path.extractFilename)
    check idxNames.len == 2
    let fresh = readMultiPackIndexes(repo / ".git" / "objects")
    check fresh.readable
    check fresh.stale.len == 0

    removeFile(packDir / idxNames[0].changeFileExt("pack"))
    let stale = readMultiPackIndexes(repo / ".git" / "objects")
    check stale.readable
    check stale.stale.len == 1
    if stale.stale.len == 1:
      check stale.stale[0].missingPacks == @[idxNames[0]]
      var r = report()
      r.index = stale
      check r.isCorrupt
      check r.describeStaleIndex("ws/app") == @["ws/app: multi-pack-index " &
        stale.stale[0].path & " names 1 missing pack(s): " & idxNames[0]]
