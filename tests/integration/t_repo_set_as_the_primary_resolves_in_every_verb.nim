## Workspace-Membership-Model.md — a repo-set that is enabled in a workspace
## is what used to be called a project, so EVERY verb that resolves one name
## of the workspace's membership accepts a repo-set under that name, including
## when it is the PRIMARY (the first `--projects` entry, or the recorded
## `[workspace] project`).
##
## The defect this pins: `repro branch ../x
## --projects=<repo-set>` passed the up-front `--projects` validation, whose
## lookup knows `repo-sets/`, and then failed to materialize the fork with
## exit 1 / `init_failed` ("no project or variant named …"), because
## `workspace init` resolved the primary from `projects/` and `variants/`
## only. `branch` (no `--projects`), `switch`, `workspace lock` and
## `workspace list` carried copies of the same two-rung lookup, so a workspace
## whose recorded primary is a repo-set failed in each of them the same way.
##
## Fixture (hermetic): a manifest tree with NO `projects/` directory at all.
## Its one set is `repo-sets/infra.toml`, naming two repos whose fragments
## resolve through `url-prefixes/acme.toml` (no `[[remote]]` table: a repo-set
## has none), each backed by a local bare origin.
##
## Asserted, one case per verb:
##   1. `t_branch_forks_a_repo_set_named_alone_in_projects` — `repro branch
##      <dest> --projects=infra` exits 0, branches the root and BOTH members,
##      and records `projects = ["infra"]` in the new workspace. The root and
##      both members carry the managed pre-push dispatcher: the hook
##      installer enumerated only `projects/` and `variants/`, so a repo-set
##      primary used to leave the members ungated. `repro workspace list`
##      in the fork then names both members.
##   2. `t_switch_resolves_a_recorded_repo_set_primary` — `repro switch -b`
##      in a workspace whose recorded primary is `infra` exits 0 and moves
##      both members onto the new branch.
##   3. `t_workspace_lock_resolves_a_recorded_repo_set_primary` — `repro
##      workspace lock` there (with a record store declared) exits 0 and
##      writes a record for project `infra`, under `locks/infra/`, pinning
##      both members at their checked-out commits.
##   4. `t_workspace_list_resolves_a_repo_set_primary` — `repro workspace
##      list`, with the set recorded and with it named explicitly, exits 0
##      and lists both members under project `infra`.
##   5. `t_workspace_init_materializes_a_repo_set` — `repro workspace init
##      infra` exits 0 and clones both members.
##
## Falsifiability: each case fails on a build whose per-verb resolver lacks
## the `repo-sets/` rung — the command exits 1 with "no project or variant
## named 'infra'", and no member is branched, switched, locked, listed or
## cloned. Case 1 also fails if validation and materialization disagree.
##
## Real components (NO mocks): the real `git` binary, real bare repos, the
## engine-built `build/bin/repro` as a subprocess. Local bares + `file://`
## URLs stand in for network remotes, as in every workspace integration test.
##
## Skip rule: `git` missing on PATH.

import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

const SetName = "infra"
const Members = ["lib-a", "lib-b"]

proc q(value: string): string = quoteShell(value)

proc runCmd(command: string; cwd = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = cwd)
  (code: res.exitCode, output: res.output)

proc requireGit(command: string; cwd = ""): string =
  let res = runCmd(command, cwd)
  if res.code != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.code &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc gitConfig(gitBin, repoPath: string) =
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.name \"Repo-Set Tester\"")

proc seedBareWithFiles(gitBin, scratch, barePath: string;
                       files: openArray[(string, string)]): string =
  ## A bare repo at ``barePath`` holding one commit on ``main`` with
  ## ``files``; returns that commit.
  let workPath = scratch / ("seed-" & extractFilename(barePath))
  removeDir(workPath)
  discard requireGit(q(gitBin) & " init -b main " & q(workPath))
  gitConfig(gitBin, workPath)
  for entry in files:
    let absPath = workPath / entry[0]
    createDir(absPath.splitPath.head)
    writeFile(absPath, entry[1])
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add -A")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  result = requireGit(q(gitBin) & " -C " & q(workPath) &
    " rev-parse HEAD").strip()
  removeDir(barePath)
  createDir(barePath.parentDir)
  discard requireGit(q(gitBin) & " clone --bare " & q(workPath) & " " &
    q(barePath))

proc currentBranch(gitBin, repoPath: string): string =
  let res = runCmd(q(gitBin) & " -C " & q(repoPath) &
    " symbolic-ref --short -q HEAD")
  if res.code != 0: "" else: res.output.strip()

proc urlPrefixToml(url: string): string =
  "schema = \"reprobuild.workspace.url-prefix.v1\"\n\n" &
  "[url-prefix]\nname = \"acme\"\nurl = \"" & url & "\"\n"

proc fragmentToml(name: string): string =
  ## A repo fragment in the repo-set spelling: it names its URL prefix (and
  ## the bare's directory as the suffix), never a project's `[[remote]]`.
  "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
  "[repo]\n" &
  "name = \"" & name & "\"\n" &
  "path = \"" & name & "\"\n" &
  "mainline = \"main\"\n" &
  "url_prefix = \"acme\"\n" &
  "url_suffix = \"" & name & ".git\"\n"

proc repoSetToml(): string =
  "schema = \"reprobuild.workspace.repo-set.v1\"\n\n" &
  "[repo-set]\nname = \"" & SetName & "\"\n\n" &
  "member_repos = [\"" & Members[0] & "\", \"" & Members[1] & "\"]\n"

proc manifestFiles(scratch: string): seq[(string, string)] =
  ## The manifest tree: a repo-set and its members, and NO `projects/`.
  result = @[
    ("url-prefixes/acme.toml", urlPrefixToml(fileUrl(scratch / "acme"))),
    ("repo-sets/" & SetName & ".toml", repoSetToml()),
  ]
  for name in Members:
    result.add(("repos/" & name & ".toml", fragmentToml(name)))

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    memberShas: seq[string]

proc seedMembers(gitBin: string; fx: var Fixture) =
  for name in Members:
    fx.memberShas.add(seedBareWithFiles(gitBin, fx.scratch,
      fx.scratch / "acme" / (name & ".git"),
      [("README.md", name & " fixture\n")]))

proc setupWorkspace(gitBin, slug: string): Fixture =
  ## A workspace whose root is a real clone of a root workspace repo (so a
  ## fork has an ``origin`` to clone the manifests from), with both members
  ## checked out and the repo-set recorded as its primary and only enabled
  ## set — the state a fork cut with ``--projects=infra`` records.
  result.scratch = createTempDir("repro-reposet-" & slug & "-", "")
  result.reproBin = reproBinary()
  seedMembers(gitBin, result)
  let rootBare = result.scratch / "origin-repro-workspace.git"
  discard seedBareWithFiles(gitBin, result.scratch, rootBare,
    manifestFiles(result.scratch))
  result.workspaceRoot = result.scratch / "workspace"
  discard requireGit(q(gitBin) & " clone " & q(fileUrl(rootBare)) & " " &
    q(result.workspaceRoot))
  gitConfig(gitBin, result.workspaceRoot)
  check not dirExists(result.workspaceRoot / "projects")
  for name in Members:
    discard requireGit(q(gitBin) & " clone " &
      q(fileUrl(result.scratch / "acme" / (name & ".git"))) & " " &
      q(result.workspaceRoot / name))
    gitConfig(gitBin, result.workspaceRoot / name)
  writeWorkspaceProjects(result.workspaceRoot, @[SetName])
  writeWorkspaceBranch(result.workspaceRoot, project = SetName,
    branch = "main")

proc runRepro(fx: Fixture; workspaceRoot: string;
              args: openArray[string]): CmdResult =
  var argv = @[fx.reproBin]
  for a in args: argv.add(a)
  argv.add("--workspace-root=" & workspaceRoot)
  let res = runShell(shellCommand(argv))
  checkpoint("repro " & args.join(" ") & " -> exit " & $res.code & "\n" &
    res.output)
  res

proc readReport(workspaceRoot, name: string): JsonNode =
  let path = workspaceRoot / ".repro" / "build" / "reports" /
    (name & "-report.json")
  check fileExists(path)
  if fileExists(path): parseFile(path) else: newJObject()

proc reportedRepoNames(report: JsonNode): seq[string] =
  if report.hasKey("repos"):
    for entry in report["repos"]:
      if entry.hasKey("name"):
        result.add(entry["name"].getStr())

suite "a repo-set resolves as the named project in every verb":

  test "t_branch_forks_a_repo_set_named_alone_in_projects":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "branch")
      defer: removeDirEventually(fx.scratch)
      let dest = fx.scratch / "feature-infra"

      let res = runRepro(fx, fx.workspaceRoot,
        ["branch", "--write-report", dest, "--projects=" & SetName])
      check res.code == 0
      check "init_failed" notin res.output
      check "no project or variant named" notin res.output

      # The root and BOTH members are materialized and on the branch.
      check currentBranch(gitBin, dest) == "feature-infra"
      for name in Members:
        check dirExists(dest / name / ".git")
        check currentBranch(gitBin, dest / name) == "feature-infra"


      # The fork carries its gate from the start: the root and every member
      # hold the managed pre-push dispatcher. The hook installer enumerates
      # the fork's members from its recorded primary, so a repo-set primary
      # must not leave the members ungated (single-repo mode).
      for repoDir in @[dest] & Members.mapIt(dest / it):
        let prePush = repoDir / ".git" / "hooks" / "pre-push"
        check fileExists(prePush)
        if fileExists(prePush):
          check "reprobuild hook dispatcher" in readFile(prePush)
        check fileExists(repoDir / ".git" / "hooks" / "pre-push.repro-managed")
      # The set is the new workspace's whole recorded membership.
      check readWorkspaceProjects(dest) == @[SetName]
      # The source is never edited.
      check readWorkspaceProjects(fx.workspaceRoot) == @[SetName]

      # The fork's own membership resolves too: its recorded primary is the
      # repo-set, which `workspace list` reaches through the same lookup.
      let listed = runRepro(fx, dest, ["workspace", "list", "--write-report"])
      check listed.code == 0
      let report = readReport(dest, "list")
      check report{"project"}.getStr() == SetName
      for name in Members:
        check name in reportedRepoNames(report)

  test "t_switch_resolves_a_recorded_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "switch")
      defer: removeDirEventually(fx.scratch)

      let res = runRepro(fx, fx.workspaceRoot,
        ["switch", "--write-report", "topic", "-b"])
      check res.code == 0
      check "no project or variant named" notin res.output
      for name in Members:
        check currentBranch(gitBin, fx.workspaceRoot / name) == "topic"

  test "t_workspace_lock_resolves_a_recorded_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "lock")
      defer: removeDirEventually(fx.scratch)
      # A record store checkout at its conventional location, so the lock
      # route is DECLARED and a record is written (a workspace with none is
      # public-only and records nothing; see
      # t_workspace_lock_round_trips_through_resolver.nim).
      let lockStore = fx.workspaceRoot / ".repro" / "manifests"
      createDir(lockStore)
      discard requireGit(q(gitBin) & " init -b main " & q(lockStore))
      gitConfig(gitBin, lockStore)
      writeFile(lockStore / ".gitkeep", "")
      discard requireGit(q(gitBin) & " -C " & q(lockStore) & " add -A")
      discard requireGit(q(gitBin) & " -C " & q(lockStore) &
        " commit -m \"seed lock store\"")

      let res = runRepro(fx, fx.workspaceRoot,
        ["workspace", "lock", "--write-report"])
      check res.code == 0
      check "no project or variant named" notin res.output
      let report = readReport(fx.workspaceRoot, "lock")
      check report{"project"}.getStr() == SetName
      let names = reportedRepoNames(report)
      for name in Members:
        check name in names
      # Each member is pinned at the commit its checkout holds.
      for entry in report{"repos"}.getElems():
        for idx, name in Members:
          if entry{"name"}.getStr() == name:
            check entry{"revision"}.getStr() == fx.memberShas[idx]
      # The record is filed under the repo-set's name and pins both members.
      let lockPath = report{"lockFilePath"}.getStr()
      check lockPath.len > 0 and fileExists(lockPath)
      if lockPath.len > 0 and fileExists(lockPath):
        check (DirSep & "locks" & DirSep & SetName & DirSep) in lockPath
        let parsed = readLock(lockPath)
        check parsed.lock.project == SetName
        var locked: seq[string]
        for r in parsed.repo:
          locked.add(r.name)
        for name in Members:
          check name in locked

  test "t_workspace_list_resolves_a_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "list")
      defer: removeDirEventually(fx.scratch)

      # Recorded: no positional, so the primary comes from the state file.
      let recorded = runRepro(fx, fx.workspaceRoot,
        ["workspace", "list", "--write-report"])
      check recorded.code == 0
      check "no project or variant named" notin recorded.output
      let recordedReport = readReport(fx.workspaceRoot, "list")
      check recordedReport{"project"}.getStr() == SetName
      check reportedRepoNames(recordedReport) == @Members

      # Named explicitly as the positional.
      let named = runRepro(fx, fx.workspaceRoot,
        ["workspace", "list", "--write-report", SetName])
      check named.code == 0
      let namedReport = readReport(fx.workspaceRoot, "list")
      check namedReport{"project"}.getStr() == SetName
      check reportedRepoNames(namedReport) == @Members

  test "t_workspace_init_materializes_a_repo_set":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      # The in-workspace form: the workspace root IS the manifest tree, and
      # neither member is checked out yet.
      var fx: Fixture
      fx.scratch = createTempDir("repro-reposet-init-", "")
      defer: removeDirEventually(fx.scratch)
      fx.reproBin = reproBinary()
      seedMembers(gitBin, fx)
      fx.workspaceRoot = fx.scratch / "workspace"
      for (rel, body) in manifestFiles(fx.scratch):
        createDir((fx.workspaceRoot / rel).parentDir)
        writeFile(fx.workspaceRoot / rel, body)
      check not dirExists(fx.workspaceRoot / "projects")

      let res = runRepro(fx, fx.workspaceRoot,
        ["workspace", "init", "--write-report", SetName])
      check res.code == 0
      check "no project or variant named" notin res.output
      for idx, name in Members:
        check dirExists(fx.workspaceRoot / name / ".git")
        if dirExists(fx.workspaceRoot / name / ".git"):
          check requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot / name) &
            " rev-parse HEAD").strip() == fx.memberShas[idx]
      let report = readReport(fx.workspaceRoot, "init")
      check report{"project"}.getStr() == SetName
