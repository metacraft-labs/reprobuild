## ``repro branch --mainline`` from a workspace whose source clone lost packs
## under its multi-pack-index reports the repo ``clone_corrupt``, naming the
## broken refs and the repair, not ``mainline_fetch_failed``.
##
## Why: on 2026-11-24 ``repro branch --mainline`` aborted with
## ``codetracer-pm=mainline_fetch_failed: object ... not found``. The cause
## was the source clone: its multi-pack-index named deleted packs, and a
## local branch that was never pushed and 24 remote-tracking refs named
## missing objects. The refusal blamed the fetch and offered ``--no-fetch``, which would cut
## the new workspace from the corrupt clone. Before the fix the first case
## below reports ``mainline_fetch_failed``.
##
## Sub-cases:
##   1. ``t_corrupt_source_clone_is_clone_corrupt`` -- lib-b's clone gets
##      the issue's state with real git (a new pack holding an unpushed
##      branch's commit and a fetched upstream commit, under a
##      multi-pack-index, then that pack deleted behind git's back). Its
##      upstream advanced again, so the role fetch has to negotiate, and git
##      itself refuses it: the negotiation walks every local ref, and the
##      unpushed branch names a missing object (measured with git 2.54.0:
##      ``fatal: bad object refs/heads/<branch>`` / ``did not send all
##      necessary objects``). The fork refuses before creating anything
##      (exit 2); lib-b is ``clone_corrupt``; the diagnostic names the lost
##      branch, its id and reflog subject, the stale index, exactly the
##      number of remote-tracking refs still naming missing objects (the
##      fork's earlier fetches can restore them, so the test counts them in
##      the source clone itself) and ``repro health`` ``clone-integrity``,
##      then the fetch's own error, and does not offer ``--no-fetch``.
##   2. ``t_intact_clone_with_an_unservable_remote_stays_mainline_fetch_failed``
##      -- negative control: an intact clone whose remote cannot serve its
##      mainline still reports ``mainline_fetch_failed``.
##
## Real components (no mocks): the real ``git`` binary, real bare repos with
## ``file://`` URLs standing in for network remotes, and the production
## ``build/bin/repro`` (or ``REPRO_BRANCH_TEST_BINARY``, to run the same
## test against a preserved pre-fix image) as a subprocess. Every deletion
## is inside the test's own temp directory (``deleteInsideScratch``).
##
## Skip rule: ``git`` missing on PATH.

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc requireGit(command: string; cwd = ""): string =
  let res = execCmdEx(command, workingDir = cwd)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    quit 1
  res.output

proc reproBinary(): string =
  requireBinary(getEnv("REPRO_BRANCH_TEST_BINARY",
    currentSourcePath().parentDir.parentDir.parentDir / "build" / "bin" /
      addFileExt("repro", ExeExt)), "reprobuild.apps.repro")

proc gitConfig(gitBin, repoPath: string) =
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.name \"Corrupt Tester\"")

proc seedGitOrigin(gitBin, originPath, workPath: string) =
  discard requireGit(q(gitBin) & " init --bare -b main " & q(originPath))
  discard requireGit(q(gitBin) & " init -b main " & q(workPath))
  gitConfig(gitBin, workPath)
  writeFile(workPath / "README.md", "corrupt-clone fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(fileUrl(originPath)))
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " push origin main")

proc seedBareWithFiles(gitBin, scratch, barePath: string;
                       files: openArray[(string, string)]) =
  let workPath = scratch / ("seed-" & extractFilename(barePath))
  discard requireGit(q(gitBin) & " init -b main " & q(workPath))
  gitConfig(gitBin, workPath)
  for entry in files:
    let absPath = workPath / entry[0]
    createDir(absPath.splitPath.head)
    writeFile(absPath, entry[1])
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add -A")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " clone --bare " & q(workPath) & " " &
    q(barePath))

proc projectToml(repos: openArray[(string, string)]): string =
  result = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"alpha\"\n\n"
  for (repo, url) in repos:
    result.add("[[remote]]\nname = \"" & repo & "-origin\"\nfetch = \"" &
      url & "\"\n\n")
  result.add("includes = [\n")
  for (repo, _) in repos:
    result.add("  \"repos/" & repo & ".toml\",\n")
  result.add("]\n")

proc repoToml(name: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n[repo]\nname = \"" & name &
    "\"\npath = \"" & name & "\"\nremote = \"" & name & "-origin\"\n" &
    "mainline = \"main\"\n"

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    origins: seq[(string, string)] ## (repo name, bare origin path)

proc setupFixture(gitBin, slug: string): Fixture =
  ## A source workspace with one project (lib-a, lib-b) whose root declares
  ## its mainline, so ``--mainline`` cuts every repo from ``main``.
  result.scratch = createTempDir("repro-branch-corrupt-" & slug & "-", "")
  result.reproBin = reproBinary()
  for name in ["lib-a", "lib-b"]:
    let origin = result.scratch / ("origin-" & name & ".git")
    seedGitOrigin(gitBin, origin, result.scratch / ("seed-" & name))
    result.origins.add((name, origin))
  let rootBare = result.scratch / "origin-repro-workspace.git"
  seedBareWithFiles(gitBin, result.scratch, rootBare, [
    ("repro-workspace.toml", "schema = \"reprobuild.workspace.settings.v1\"" &
      "\n\n[workspace]\nmainline = \"main\"\n"),
    ("projects/alpha.toml", projectToml([
      ("lib-a", fileUrl(result.origins[0][1])),
      ("lib-b", fileUrl(result.origins[1][1]))])),
    ("repos/lib-a.toml", repoToml("lib-a")),
    ("repos/lib-b.toml", repoToml("lib-b")),
  ])
  result.workspaceRoot = result.scratch / "source-workspace"
  discard requireGit(q(gitBin) & " clone " & q(fileUrl(rootBare)) & " " &
    q(result.workspaceRoot))
  gitConfig(gitBin, result.workspaceRoot)
  for (name, origin) in result.origins:
    discard requireGit(q(gitBin) & " clone " & q(fileUrl(origin)) & " " &
      q(result.workspaceRoot / name))
    gitConfig(gitBin, result.workspaceRoot / name)
  writeWorkspaceProjects(result.workspaceRoot, @["alpha"])
  writeWorkspaceBranch(result.workspaceRoot, project = "alpha", branch = "main")

proc deleteInsideScratch(fx: Fixture; path: string) =
  ## Remove ``path`` only when it is strictly inside this test's temp dir.
  let scratch = normalizedPath(absolutePath(fx.scratch))
  let target = normalizedPath(absolutePath(path))
  doAssert path.isAbsolute, "refusing a relative delete: " & path
  doAssert target.startsWith(scratch & DirSep) and target != scratch,
    "refusing to delete outside the test scratch dir: " & target
  if fileExists(target):
    removeFile(target)

proc advanceOrigin(gitBin: string; fx: Fixture; name, body: string) =
  let seed = fx.scratch / ("seed-" & name)
  writeFile(seed / "README.md", body)
  discard requireGit(q(gitBin) & " -C " & q(seed) & " commit -qam " &
    q("advance: " & body.strip()))
  discard requireGit(q(gitBin) & " -C " & q(seed) & " push -q origin main")

proc packsOf(repo: string): seq[string] =
  for kind, path in walkDir(repo / ".git" / "objects" / "pack"):
    if path.endsWith(".pack"): result.add(path.extractFilename)

proc corruptLikeTheIssue(gitBin: string; fx: Fixture; name: string):
    tuple[lostTip, lostPack: string] =
  ## The issue's clone, recreated: everything the checkout already had in one
  ## pack; then a fetched upstream commit and an unpushed local branch in a
  ## second pack; a multi-pack-index over both; then the second pack's files
  ## deleted behind git's back.
  let repo = fx.workspaceRoot / name
  discard requireGit(q(gitBin) & " -C " & q(repo) & " repack -a -d -q")
  advanceOrigin(gitBin, fx, name, "upstream moved on\n")
  discard requireGit(q(gitBin) & " -C " & q(repo) & " fetch -q origin")
  discard requireGit(q(gitBin) & " -C " & q(repo) &
    " switch -q -c bt/code-pane-overflow-menu")
  writeFile(repo / "issue.md", "the menu escapes\n")
  discard requireGit(q(gitBin) & " -C " & q(repo) & " add issue.md")
  discard requireGit(q(gitBin) & " -C " & q(repo) & " commit -q -m " &
    q("issues: the Code pane's file menu escapes"))
  result.lostTip = requireGit(q(gitBin) & " -C " & q(repo) &
    " rev-parse HEAD").strip()
  discard requireGit(q(gitBin) & " -C " & q(repo) & " switch -q main")
  let before = packsOf(repo)
  discard requireGit(q(gitBin) & " -C " & q(repo) & " repack -d -q")
  for p in packsOf(repo):
    if p notin before: result.lostPack = p
  doAssert result.lostPack.len > 0, "premise: a second pack was written"
  discard requireGit(q(gitBin) & " -C " & q(repo) & " multi-pack-index write")
  let stem = result.lostPack.changeFileExt("")
  for kind, path in walkDir(repo / ".git" / "objects" / "pack"):
    if path.extractFilename.startsWith(stem & "."):
      deleteInsideScratch(fx, path)
  # Upstream advances once more, so the role fetch must negotiate.
  advanceOrigin(gitBin, fx, name, "upstream moved on again\n")

proc breakRemoteMainline(gitBin: string; fx: Fixture; name: string) =
  ## Push a new ``main`` commit to ``name``'s origin, then delete that commit
  ## object from the origin: ``ls-remote`` still lists it, ``fetch`` fails.
  var origin = ""
  for (repo, path) in fx.origins:
    if repo == name: origin = path
  advanceOrigin(gitBin, fx, name, "advanced mainline\n")
  let sha = requireGit(q(gitBin) & " -C " & q(origin) &
    " rev-parse refs/heads/main").strip()
  let objectPath = origin / "objects" / sha[0 .. 1] / sha[2 .. ^1]
  doAssert fileExists(objectPath), "pushed commit is not loose: " & objectPath
  deleteInsideScratch(fx, objectPath)

proc invokeFork(fx: Fixture; path: string;
                extra: seq[string] = @[]): CmdResult =
  var argv = @[fx.reproBin, "branch", "--write-report", path,
               "--workspace-root=" & fx.workspaceRoot]
  for e in extra: argv.add(e)
  runShell(shellCommand(argv))

proc readReport(root: string): JsonNode =
  let reportPath = root / ".repro" / "build" / "reports" / "branch-report.json"
  check fileExists(reportPath)
  if fileExists(reportPath): parseFile(reportPath) else: newJObject()

proc entryByPath(report: JsonNode; path: string): JsonNode =
  if report.hasKey("repos"):
    for entry in report["repos"]:
      if entry["path"].getStr() == path: return entry
  newJNull()

proc outcomeOf(report: JsonNode; path: string): string =
  let entry = entryByPath(report, path)
  if entry.kind == JObject: entry["outcome"].getStr() else: "<absent>"

suite "repro branch reports a corrupt source clone as clone_corrupt":

  test "t_corrupt_source_clone_is_clone_corrupt":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "corrupt")
      defer: removeDirEventually(fx.scratch)
      let (lostTip, lostPack) = corruptLikeTheIssue(gitBin, fx, "lib-b")
      # Premise: git itself cannot fetch into this clone.
      let fetch = execCmdEx(q(gitBin) & " -C " &
        q(fx.workspaceRoot / "lib-b") & " fetch origin main")
      checkpoint("plain fetch: " & fetch.output)
      require fetch.exitCode != 0

      let dest = fx.scratch / "trunk-refused"
      let res = invokeFork(fx, dest, @["--mainline"])
      checkpoint("fork: " & res.output)
      check res.code == 2
      check not dirExists(dest)
      let report = readReport(fx.workspaceRoot)
      check report["exitCode"].getInt() == 2
      check outcomeOf(report, "lib-b") == "clone_corrupt"
      check outcomeOf(report, "lib-a") == "ready"
      let entry = entryByPath(report, "lib-b")
      let diag = if entry.kind == JObject: entry["diagnostic"].getStr() else: ""
      check "refs/heads/bt/code-pane-overflow-menu" in diag
      check lostTip in diag
      check "issues: the Code pane's file menu escapes" in diag
      check "multi-pack-index" in diag
      check lostPack.changeFileExt("idx") in diag
      # Remote-tracking refs: the fork's pre-flight and role fetches run
      # before the probe and can restore them, so the diagnostic must name
      # exactly the ones still missing in the source clone, which nothing
      # after the probe touches. Measured independently of repro here.
      let srcRepo = fx.workspaceRoot / "lib-b"
      var missingRemote = 0
      for line in requireGit(q(gitBin) & " -C " & q(srcRepo) &
          " for-each-ref --format=" & q("%(objectname) %(refname)") &
          " refs/remotes").splitLines():
        let id = line.split(' ')[0]
        if id.len == 0: continue
        if execCmdEx("GIT_NO_LAZY_FETCH=1 " & q(gitBin) & " -C " & q(srcRepo) &
            " -c core.multiPackIndex=false cat-file -e " & id).exitCode != 0:
          inc missingRemote
      checkpoint("remote-tracking refs naming missing objects: " &
        $missingRemote)
      if missingRemote > 0:
        check ($missingRemote & " remote-tracking ref(s)") in diag
      else:
        check "remote-tracking ref(s)" notin diag
      check "clone-integrity" in diag
      check "health" in diag
      # The fetch's own error follows, and --no-fetch is not the way out.
      check "fetch" in diag
      check "--no-fetch" notin diag
      # The text output names the outcome too.
      check "clone_corrupt" in res.output

  test "t_intact_clone_with_an_unservable_remote_stays_mainline_fetch_failed":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "intact")
      defer: removeDirEventually(fx.scratch)
      breakRemoteMainline(gitBin, fx, "lib-b")
      let dest = fx.scratch / "trunk-unfetchable"
      let res = invokeFork(fx, dest, @["--mainline"])
      checkpoint("fork: " & res.output)
      check res.code == 2
      check not dirExists(dest)
      let report = readReport(fx.workspaceRoot)
      check outcomeOf(report, "lib-b") == "mainline_fetch_failed"
      check outcomeOf(report, "lib-a") == "ready"
