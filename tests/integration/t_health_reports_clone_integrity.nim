## ``repro health``'s ``clone-integrity`` row: a workspace clone whose packs
## were removed under its multi-pack-index.
##
## Why: on 2026-11-24 a full clone kept a multi-pack-index naming packs that
## no longer existed, one unpushed local branch and 24 remote-tracking refs
## named missing objects, and nothing in repro said so. Before the fix there is no ``clone-integrity`` row at all, so every
## assertion on it below fails.
##
## The fixture recreates that clone with real git: a full clone with a
## multi-pack-index whose newest pack holds an unpushed branch's commit and
## a fetched remote commit, then that pack's files are deleted behind git's
## back. An intact sibling checkout with its own index is the negative
## control. No mocks; the production CLI binary (``build/bin/repro``, or
## ``REPRO_HEALTH_TEST_BINARY`` to run the same test against a preserved
## pre-fix image) runs against an isolated HOME/XDG/cache.
##
## Asserted:
##   - the row is ``fail`` and names the lost branch, its id and its reflog
##     subject, the stale index and the refetchable count; it does not name
##     the intact sibling; the remedy spells out the repair;
##   - ``--fix`` keeps the stale index under ``<git-dir>/repro-repairs/``,
##     rewrites it (``git multi-pack-index verify`` passes), and leaves every
##     ref, the lost one included, exactly as it was; the row still fails on
##     the lost commit, which only the operator may resolve.

import std/[json, os, osproc, strutils, tempfiles, unittest]
import repro_test_support

proc run(args: string; cwd = ""): string =
  let r = execCmdEx(args, workingDir = cwd)
  doAssert r.exitCode == 0, args & "\n" & r.output
  r.output.strip()

proc code(args: string; cwd = ""): int =
  execCmdEx(args, workingDir = cwd).exitCode

proc projectToml(origins: openArray[(string, string)]): string =
  result = "schema = \"reprobuild.workspace.project.v1\"\n[project]\n" &
    "name = \"demo\"\n"
  for (name, origin) in origins:
    result.add("[[remote]]\nname = \"" & name & "-origin\"\nfetch = \"" &
      origin & "\"\n")
  result.add("includes = [")
  for (name, _) in origins:
    result.add("\"repos/" & name & ".toml\", ")
  result.add("]\n")

proc repoToml(name: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n[repo]\nmainline = \"main\"\n" &
    "name = \"" & name & "\"\npath = \"" & name & "\"\nremote = \"" & name &
    "-origin\"\nrevision = \"main\"\n"

proc packsOf(repo: string): seq[string] =
  for kind, path in walkDir(repo / ".git/objects/pack"):
    if path.endsWith(".pack"): result.add(path.extractFilename)

proc seedClone(root, name: string): tuple[repo, origin, seed: string] =
  ## A bare origin with three commits, and a clone of it in the workspace
  ## whose objects are one pack under a multi-pack-index.
  result.seed = root / ("seed-" & name)
  result.origin = root / (name & ".git")
  discard run("git init -q -b main " & quoteShell(result.seed))
  for i in 1 .. 3:
    writeFile(result.seed / ("f" & $i), $i & "\n")
    discard run("git add -A", result.seed)
    discard run("git commit -q -m c" & $i, result.seed)
  discard run("git clone -q --bare " & quoteShell(result.seed) & " " &
    quoteShell(result.origin))
  result.repo = root / "workspace" / name
  discard run("git clone -q " & quoteShell(result.origin) & " " &
    quoteShell(result.repo))
  discard run("git repack -a -d -q", result.repo)
  discard run("git multi-pack-index write", result.repo)

suite "health clone-integrity":
  test "a stale multi-pack-index and a lost local commit are reported and the index is rewritten":
    let root = createTempDir("health-clone-integrity-", "")
    defer: removeDir(root)
    writeFile(root / "gitconfig", "[user]\n  name = Tester\n  email = " &
      "tester@example.invalid\n[init]\n  defaultBranch = main\n")
    putEnv("GIT_CONFIG_GLOBAL", root / "gitconfig")
    putEnv("GIT_CONFIG_NOSYSTEM", "1")
    defer:
      delEnv("GIT_CONFIG_GLOBAL")
      delEnv("GIT_CONFIG_NOSYSTEM")
    let ws = root / "workspace"
    for dir in [ws / "projects", ws / "repos", ws / ".repro"]:
      createDir(dir)
    let intact = seedClone(root, "lib-a")
    let broken = seedClone(root, "lib-b")
    writeFile(ws / "projects/demo.toml", projectToml([
      ("lib-a", intact.origin), ("lib-b", broken.origin)]))
    writeFile(ws / "repos/lib-a.toml", repoToml("lib-a"))
    writeFile(ws / "repos/lib-b.toml", repoToml("lib-b"))
    # lib-b: upstream moves on and is fetched; local work is committed and
    # never pushed; both land in a new pack under the index.
    writeFile(broken.seed / "f4", "4\n")
    discard run("git add -A", broken.seed)
    discard run("git commit -q -m c4", broken.seed)
    discard run("git push -q " & quoteShell(broken.origin) & " main",
      broken.seed)
    let repo = broken.repo
    discard run("git fetch -q origin", repo)
    discard run("git switch -q -c bt/code-pane-overflow-menu", repo)
    writeFile(repo / "issue.md", "the menu escapes\n")
    discard run("git add -A", repo)
    discard run("git commit -q -m " & quoteShell(
      "issues: the Code pane's file menu escapes"), repo)
    let lostTip = run("git rev-parse HEAD", repo)
    discard run("git switch -q main", repo)
    let before = packsOf(repo)
    discard run("git repack -d -q", repo)
    var lostPack = ""
    for p in packsOf(repo):
      if p notin before: lostPack = p
    require lostPack.len > 0
    discard run("git multi-pack-index write", repo)
    let stem = lostPack.changeFileExt("")
    for kind, path in walkDir(repo / ".git/objects/pack"):
      if path.extractFilename.startsWith(stem & "."):
        doAssert path.startsWith(root & DirSep)
        removeFile(path)
    require code("git multi-pack-index verify", repo) != 0
    let refsBefore = run("git for-each-ref --format='%(objectname) %(refname)'",
      repo)

    let bin = requireBinary(getEnv("REPRO_HEALTH_TEST_BINARY",
      currentSourcePath().parentDir.parentDir.parentDir / "build/bin/repro"),
      "reprobuild.apps.repro")
    proc invoke(extra = ""; jsonMode = true): string =
      let isolated = "env HOME=" & quoteShell(root / "home") &
        " XDG_DATA_HOME=" & quoteShell(root / "data") &
        " XDG_CONFIG_HOME=" & quoteShell(root / "config") &
        " XDG_CACHE_HOME=" & quoteShell(root / "cache") &
        " XDG_STATE_HOME=" & quoteShell(root / "state") &
        " REPRO_DAEMON_ENDPOINT=" & quoteShell(root / "absent.sock") &
        " REPRO_DAEMON_STATE_DIR=" & quoteShell(root / "daemon") &
        " REPRO_WORKSPACE_CLONES=" & quoteShell(root / "clones") &
        " REPROBUILD_REPRO=" & quoteShell(bin) & " "
      execCmdEx(isolated & quoteShell(bin) & " health demo " &
        (if jsonMode: "--json " else: "") & "--workspace-root=" &
        quoteShell(ws) & " " & extra).output
    proc health(extra = ""): JsonNode =
      let output = invoke(extra)
      let start = output.find('{')
      doAssert start >= 0, "health did not emit JSON: " & output
      parseJson(output[start .. ^1])
    proc row(report: JsonNode; name = "clone-integrity"): JsonNode =
      for c in report["checks"]:
        if c["name"].getStr == name: return c
      return newJNull()

    let report = health()
    require row(report, "manifest")["status"].getStr == "ok"
    let r = row(report)
    checkpoint($report)
    require r.kind != JNull
    check r["status"].getStr == "fail"
    let detail = r["detail"].getStr
    check "bt/code-pane-overflow-menu" in detail
    check lostTip in detail
    check "issues: the Code pane's file menu escapes" in detail
    check "multi-pack-index" in detail
    check lostPack.changeFileExt("idx") in detail
    check "2 remote-tracking ref(s)" in detail
    # Lost commits come first.
    check detail.find("lost commit") < detail.find("multi-pack-index")
    # The intact sibling, which has an index too, is not a finding.
    check "lib-a:" notin detail
    let remedy = r["remedy"].getStr
    check "health --fix" in remedy
    check "update-ref -d refs/heads/bt/code-pane-overflow-menu" in remedy
    check "cat-file -e " & lostTip in remedy
    # The checkout's own git remote, which the manifest's `lib-b-origin`
    # key materializes as (`gitRemoteNameFor`): the command must run there.
    check "fetch origin" in remedy

    # The text report carries the row too.
    let text = invoke(jsonMode = false)
    check "clone-integrity" in text

    let fixed = health("--fix")
    checkpoint($fixed)
    var evidence: seq[string]
    if dirExists(repo / ".git/repro-repairs"):
      for kind, path in walkDir(repo / ".git/repro-repairs"):
        if fileExists(path / "multi-pack-index"): evidence.add(path)
    check evidence.len == 1
    check code("git multi-pack-index verify", repo) == 0
    # --fix never touches a ref: the lost one is still recorded.
    check run("git for-each-ref --format='%(objectname) %(refname)'",
      repo) == refsBefore
    let after = row(fixed)
    check after["status"].getStr == "fail"
    check "bt/code-pane-overflow-menu" in after["detail"].getStr
    check "names 1 missing pack" notin after["detail"].getStr
    # The intact sibling's index was not rewritten.
    check not dirExists(intact.repo / ".git/repro-repairs")
