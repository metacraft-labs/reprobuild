## ``clone_integrity``: the multi-pack-index parser, the clone probe and the
## stale-index rewrite, against real git object stores.
##
## Why: on 2026-11-24 a workspace clone lost the packs its multi-pack-index
## still named. An unpushed branch and the remote-tracking refs then named
## missing objects, and nothing in repro could say so. The rules under test:
## ``repro health``'s ``clone-integrity`` row names both states, and a
## stale multi-pack-index is rewritten, never trusted, before any gc or
## repack.
##
## No mocks: every index is written by the real ``git multi-pack-index
## write`` and every corruption is a real deletion of pack files, inside the
## test's own temp directory, the way the issue's clone lost them. The
## malformed-input cases are byte strings derived from a real index, because
## git cannot be made to write a malformed one.
##
## Cases:
##   - the parser reads the PNAM names of a real index, and refuses input
##     that is not the format (no signature, unknown version, truncated
##     table, no PNAM chunk);
##   - the probe reports a stale index, a lost local branch with its id and
##     reflog subject, a detached linked-worktree HEAD, and the refetchable
##     remote-tracking refs; an intact clone with an index is the negative
##     control;
##   - the rewrite of a stale single index and of a stale incremental chain
##     keeps the old files as evidence, leaves a consistent index that
##     ``git multi-pack-index verify`` accepts, and leaves every ref as it was.

import std/[os, osproc, strutils, tempfiles, unittest]

import clone_integrity

proc q(value: string): string = quoteShell(value)

proc git(cwd: string; args: string): string =
  let res = execCmdEx("GIT_NO_LAZY_FETCH=1 git -C " & q(cwd) & " " & args)
  doAssert res.exitCode == 0, "git " & args & " in " & cwd & ":\n" & res.output
  res.output.strip()

proc gitCode(cwd: string; args: string): int =
  execCmdEx("GIT_NO_LAZY_FETCH=1 git -C " & q(cwd) & " " & args).exitCode

const GlobalConfig = """
[user]
  name = Clone Integrity Tester
  email = tester@example.invalid
[init]
  defaultBranch = main
"""

type Fixture = object
  root, remote, clone, gitBin: string
  lostTip, lostPack: string

proc packsOf(repo: string): seq[string] =
  for kind, path in walkDir(repo / ".git/objects/pack"):
    if path.endsWith(".pack"): result.add(path.extractFilename)

proc setUp(root: string): Fixture =
  ## A full clone whose newest pack holds an unpushed branch's commit and the
  ## objects of a fetched remote commit, under a multi-pack-index. The pack is
  ## then deleted (``corrupt``) the way the issue's clone lost its packs.
  result.root = root
  result.gitBin = findExe("git")
  writeFile(root / "gitconfig", GlobalConfig)
  putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
  putEnv("GIT_CONFIG_NOSYSTEM", "1")
  let seed = root / "seed"
  createDir(seed)
  discard git(seed, "init -q")
  for i in 1 .. 3:
    writeFile(seed / ("f" & $i), $i & "\n")
    discard git(seed, "add -A")
    discard git(seed, "commit -q -m c" & $i)
  result.remote = root / "remote.git"
  discard git(root, "clone -q --bare " & q(seed) & " " & q(result.remote))
  result.clone = root / "clone"
  discard git(root, "clone -q " & q(result.remote) & " " & q(result.clone))
  discard git(result.clone, "repack -a -d -q")
  # Upstream moves on, and the clone fetches it.
  writeFile(seed / "f4", "4\n")
  discard git(seed, "add -A")
  discard git(seed, "commit -q -m c4")
  discard git(seed, "push -q " & q(result.remote) & " main")
  discard git(result.clone, "fetch -q origin")
  # The unpushed work.
  discard git(result.clone, "switch -q -c bt/unpushed-work")
  writeFile(result.clone / "local", "local work\n")
  discard git(result.clone, "add -A")
  discard git(result.clone, "commit -q -m " & q("issues: the local subject"))
  result.lostTip = git(result.clone, "rev-parse HEAD")
  discard git(result.clone, "switch -q main")
  # Everything new goes into its own pack (no -a: the old pack stays).
  let before = packsOf(result.clone)
  discard git(result.clone, "repack -d -q")
  for p in packsOf(result.clone):
    if p notin before: result.lostPack = p
  doAssert result.lostPack.len > 0, "premise: a second pack was written"
  discard git(result.clone, "multi-pack-index write")

proc corrupt(f: Fixture) =
  ## Delete the newest pack behind git's back.
  let packDir = f.clone / ".git/objects/pack"
  let stem = f.lostPack.changeFileExt("")
  for kind, path in walkDir(packDir):
    let name = path.extractFilename
    doAssert path.startsWith(f.root & DirSep)
    if name.startsWith(stem & "."):
      removeFile(path)

proc tearDown() =
  delEnv("GIT_CONFIG_GLOBAL")
  delEnv("GIT_CONFIG_NOSYSTEM")

suite "clone integrity: multi-pack-index and missing ref objects":

  test "the parser reads the pack names of a real index and refuses others":
    let root = createTempDir("repro-clone-integrity-parse-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    let data = readFile(f.clone / ".git/objects/pack/multi-pack-index")
    let names = parseMultiPackIndexPackNames(data)
    var expected: seq[string]
    for p in packsOf(f.clone): expected.add(p.changeFileExt("idx"))
    check names.len == 2
    for name in expected:
      check name in names
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames("XIDM" & data[4 .. ^1])
    var badVersion = data
    badVersion[4] = char(9)
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(badVersion)
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(data[0 ..< 20])
    # Rename the PNAM chunk id: the parser must not guess where names are.
    let at = data.find("PNAM")
    doAssert at > 0
    var noNames = data
    noNames[at .. at + 3] = "XXXX"
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(noNames)
    # The bounded file reader (header, chunk table and PNAM only) agrees
    # with the in-memory parser on the real index.
    check readMultiPackIndexPackNames(
      f.clone / ".git/objects/pack/multi-pack-index") == names
    # A chunk offset with its high bit set is a format error, not a Defect
    # that would abort `repro health`. PNAM's offset is the 8 bytes after
    # its 4-byte id in the chunk table.
    var hugeOffset = data
    hugeOffset[at + 4] = char(0xff)
    expect MultiPackIndexFormatError:
      discard parseMultiPackIndexPackNames(hugeOffset)
    let hugeFile = root / "huge-offset.midx"
    writeFile(hugeFile, hugeOffset)
    expect MultiPackIndexFormatError:
      discard readMultiPackIndexPackNames(hugeFile)
    let truncatedFile = root / "truncated.midx"
    writeFile(truncatedFile, data[0 ..< 20])
    expect MultiPackIndexFormatError:
      discard readMultiPackIndexPackNames(truncatedFile)

  test "the probe names the lost commit, the stale index and refetchable refs":
    let root = createTempDir("repro-clone-integrity-probe-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    # Negative control: the same clone before the loss is intact.
    let intact = probeCloneIntegrity(f.gitBin, f.clone)
    check intact.checked
    check not intact.hasFindings
    check not intact.isCorrupt
    check intact.index.indexFiles.len == 1
    # A detached linked worktree on the unpushed commit, so its HEAD is a
    # root of its own.
    let wt = root / "linked"
    discard git(f.clone, "worktree add -q --detach " & q(wt) & " " & f.lostTip)
    corrupt(f)
    let report = probeCloneIntegrity(f.gitBin, f.clone)
    checkpoint($report)
    check report.checked
    check report.hasFindings
    check report.index.stale.len == 1
    check report.index.stale[0].missingPacks ==
      @[f.lostPack.changeFileExt("idx")]
    let lost = report.lostCommits
    var lostNames: seq[string]
    for b in lost: lostNames.add(b.name)
    check "refs/heads/bt/unpushed-work" in lostNames
    check ("HEAD (worktree " & wt & ")") in lostNames
    for b in lost:
      check b.objectId == f.lostTip
      if b.name == "refs/heads/bt/unpushed-work":
        check b.reflogMessage == "commit: issues: the local subject"
    # refs/remotes/origin/main and refs/remotes/origin/HEAD name c4.
    check report.refetchableRefs.len == 2
    check report.isCorrupt
    # main's commit is in the surviving pack: not reported.
    check "refs/heads/main" notin lostNames
    let lines = describeFindings(report, "clone")
    check lines[0].contains("lost commit refs/heads/bt/unpushed-work")
    check lines[0].contains(f.lostTip)
    check lines[0].contains("issues: the local subject")
    check lines[^1].contains("2 remote-tracking ref(s)")
    # The probe from the linked worktree examines the same common dir.
    let fromLinked = probeCloneIntegrity(f.gitBin, wt)
    check fromLinked.commonDir == report.commonDir
    check fromLinked.index.stale.len == 1

  test "the rewrite keeps evidence, leaves a verified index and keeps refs":
    let root = createTempDir("repro-clone-integrity-rewrite-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    corrupt(f)
    let refsBefore = git(f.clone, "for-each-ref --format=" &
      q("%(objectname) %(refname)"))
    check gitCode(f.clone, "multi-pack-index verify") != 0
    # Premise measured for the docs: git refuses to write over it.
    check gitCode(f.clone, "multi-pack-index write") != 0
    let gitDir = f.clone / ".git"
    let r = rewriteStaleMultiPackIndex(f.gitBin, gitDir)
    checkpoint(r.diagnostic)
    check r.ok
    check r.rewritten
    check r.evidenceDir.startsWith(gitDir / RepairsDirName)
    check fileExists(r.evidenceDir / MultiPackIndexName)
    check gitCode(f.clone, "multi-pack-index verify") == 0
    check readMultiPackIndexes(gitDir / "objects").stale.len == 0
    check git(f.clone, "for-each-ref --format=" &
      q("%(objectname) %(refname)")) == refsBefore
    # A second pass has nothing to do.
    let again = rewriteStaleMultiPackIndex(f.gitBin, gitDir)
    check again.ok
    check not again.rewritten
    check refuseOnStaleMultiPackIndex(f.gitBin, gitDir) == ""

  test "a stale incremental chain is replaced by one consistent index":
    let root = createTempDir("repro-clone-integrity-chain-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    let packDir = f.clone / ".git/objects/pack"
    removeFile(packDir / MultiPackIndexName)
    # One layer per pack, oldest first.
    for p in packsOf(f.clone):
      if p != f.lostPack:
        discard execCmdEx("echo " & q(p.changeFileExt("idx")) &
          " | git -C " & q(f.clone) &
          " multi-pack-index write --incremental --stdin-packs")
    discard execCmdEx("echo " & q(f.lostPack.changeFileExt("idx")) &
      " | git -C " & q(f.clone) &
      " multi-pack-index write --incremental --stdin-packs")
    let chain = packDir / MultiPackIndexChainDir / MultiPackIndexChainName
    require fileExists(chain)
    block:
      check readMultiPackIndexes(f.clone / ".git/objects").indexFiles.len == 3
      corrupt(f)
      let stale = readMultiPackIndexes(f.clone / ".git/objects")
      check stale.stale.len == 1
      # Premise: git's incremental write leaves the stale chain in place.
      discard gitCode(f.clone, "multi-pack-index write --incremental")
      check readMultiPackIndexes(f.clone / ".git/objects").stale.len == 1
      let r = rewriteStaleMultiPackIndex(f.gitBin, f.clone / ".git")
      checkpoint(r.diagnostic)
      check r.ok
      check dirExists(r.evidenceDir / MultiPackIndexChainDir)
      check not dirExists(packDir / MultiPackIndexChainDir)
      check fileExists(packDir / MultiPackIndexName)
      check gitCode(f.clone, "multi-pack-index verify") == 0

  test "a rewrite that cannot keep its evidence changes nothing":
    let root = createTempDir("repro-clone-integrity-refuse-", "")
    defer:
      tearDown()
      removeDir(root)
    let f = setUp(root)
    corrupt(f)
    let gitDir = f.clone / ".git"
    writeFile(gitDir / RepairsDirName, "not a directory\n")
    let r = rewriteStaleMultiPackIndex(f.gitBin, gitDir)
    check not r.ok
    check not r.rewritten
    check fileExists(gitDir / "objects/pack" / MultiPackIndexName)
    let refusal = refuseOnStaleMultiPackIndex(f.gitBin, gitDir)
    check refusal.contains(gitDir)
    check refusal.contains("refusing")

  test "a ref is classified by what deleting it would lose":
    # Remote-tracking refs are restored by a fetch; local branches and a
    # detached HEAD are lost commits; any other ref (a tag, notes,
    # tool-owned refs) names an object that may not exist anywhere else.
    check classifyBrokenRef("refs/remotes/origin/main") == brkRefetchable
    check classifyBrokenRef("refs/heads/bt/x") == brkLostCommit
    check classifyBrokenRef("HEAD") == brkLostCommit
    check classifyBrokenRef("HEAD (worktree /w)") == brkLostCommit
    check classifyBrokenRef("refs/tags/v1") == brkMissingObject
    check classifyBrokenRef("refs/notes/commits") == brkMissingObject
    # Only remote-tracking refs: reported, but not corrupt.
    let onlyRemote = CloneIntegrityReport(checked: true, brokenRefs: @[
      BrokenRef(name: "refs/remotes/origin/main", objectId: "a",
        kind: brkRefetchable)])
    check onlyRemote.hasFindings
    check not onlyRemote.isCorrupt
    let tag = CloneIntegrityReport(checked: true, brokenRefs: @[
      BrokenRef(name: "refs/tags/v1", objectId: "b",
        kind: brkMissingObject)])
    check tag.isCorrupt
    check tag.lostCommits.len == 0
    let lines = describeFindings(tag, "clone")
    check lines.len == 1
    check lines[0] == "clone: ref refs/tags/v1 at b (no reflog entry) " &
      "names an object that could not be found in this clone"
    check "lost commit" notin lines[0]
