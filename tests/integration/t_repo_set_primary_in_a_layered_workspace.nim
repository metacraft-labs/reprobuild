## A repo-set as the primary in a workspace that composes `[[manifest]]`
## layers: every verb routes the name the same way.
##
## The routing rule (`routesToLayerComposer`, project_set.nim): a workspace
## that declares manifest layers resolves a name through the layer composer,
## except a name the ROOT defines only as a variant or a repo-set, which
## resolves from the root. The composer composes projects only. `--projects`
## validation (`resolveWorkspaceProjectByName`) and the sync scope applied that
## rule. The `workspace init` / `branch` / `switch` / `workspace lock` /
## `workspace list` resolvers and the shared membership ladder sent every name
## to the composer. So in a layered workspace `repro branch
## --projects=<root repo-set>` passed validation and then failed to
## materialize the fork ("no manifest layer declares project"), and `switch` /
## `ws lock` / `ws list` failed the same way where the recorded primary is a
## repo-set.
##
## Fixture (hermetic): the root workspace repo carries `repo-sets/infra.toml`
## (members `lib-a`, `lib-b`, through `url-prefixes/acme.toml`) and NO
## `projects/` directory. Its committed `repro-workspace.toml` declares one
## `local_path = "../layer"` layer, so a fork cut beside the source composes
## the same layer. The layer carries `repo-sets/lonly.toml` (member `lib-c`),
## which the root does not define.
##
## Asserted:
##   (a) a repo-set defined in the ROOT works:
##     1. `t_layered_branch_forks_a_root_repo_set` — `branch <dest>
##        --projects=infra` exits 0, with no `init_failed` and no PS-6
##        `fork-branch target is not a git working tree`. The root and both
##        members are on the branch and `projects = ["infra"]` is recorded.
##        The root and both members carry the managed pre-push dispatcher
##        (the hook installer routes the recorded primary by the same rule).
##        The repos the branch pass reports, the source's `workspace list
##        infra` and the fork's own `workspace list` are the SAME list.
##     2. `t_layered_switch_resolves_a_root_repo_set_primary` — `switch -b`.
##     3. `t_layered_workspace_lock_resolves_a_root_repo_set_primary` — a
##        record under `locks/infra/` pinning both members.
##     4. `t_layered_workspace_list_resolves_a_root_repo_set_primary` —
##        recorded and named.
##   (b) a repo-set defined ONLY in a non-root layer is refused by every verb,
##       consistently, before anything changes:
##     5. `t_layered_branch_refuses_a_layer_only_repo_set_up_front` — exit 2,
##        outcome `projects_unresolved`, no `init_failed`, nothing created.
##     6. `t_layered_verbs_refuse_a_layer_only_repo_set_primary` — `switch
##        -b`, `workspace lock`, `workspace list` and `workspace init` exit
##        non-zero with no `init_failed`, and no member leaves `main`.
##
## Falsifiability: (a) fails on a build whose per-verb resolvers send a root
## repo-set to the composer (each command exits 1 with "no manifest layer
## declares project 'infra'"). (b) records the agreement that already holds:
## no rung of any resolver defines a repo-set across layers, so the composer
## refuses it, and branch refuses it in validation, before init.
##
## Real components (NO mocks): the real `git` binary, real bare repos, the
## engine-built `build/bin/repro` as a subprocess. Local bares + `file://`
## URLs stand in for network remotes.
##
## Skip rule: `git` missing on PATH.

import std/[json, os, osproc, sequtils, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

const RootSet = "infra"
const RootMembers = ["lib-a", "lib-b"]
const LayerSet = "lonly"
const LayerMember = "lib-c"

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
    " config user.name \"Layered Repo-Set Tester\"")

proc writeFiles(dir: string; files: openArray[(string, string)]) =
  for entry in files:
    let absPath = dir / entry[0]
    createDir(absPath.splitPath.head)
    writeFile(absPath, entry[1])

proc seedBareWithFiles(gitBin, scratch, barePath: string;
                       files: openArray[(string, string)]): string =
  ## A bare repo at ``barePath`` holding one commit on ``main`` with
  ## ``files``; returns that commit.
  let workPath = scratch / ("seed-" & extractFilename(barePath))
  removeDir(workPath)
  discard requireGit(q(gitBin) & " init -b main " & q(workPath))
  gitConfig(gitBin, workPath)
  writeFiles(workPath, files)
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
  "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
  "[repo]\n" &
  "name = \"" & name & "\"\n" &
  "path = \"" & name & "\"\n" &
  "mainline = \"main\"\n" &
  "url_prefix = \"acme\"\n" &
  "url_suffix = \"" & name & ".git\"\n"

proc repoSetToml(name: string; members: openArray[string]): string =
  result = "schema = \"reprobuild.workspace.repo-set.v1\"\n\n" &
    "[repo-set]\nname = \"" & name & "\"\n\nmember_repos = ["
  for i, m in members:
    if i > 0: result.add(", ")
    result.add("\"" & m & "\"")
  result.add("]\n")

const LayerSettings = "schema = \"reprobuild.workspace.settings.v1\"\n\n" &
  "[[manifest]]\nlocal_path = \"../layer\"\nvisibility = \"public\"\n"

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    memberShas: seq[string]

proc setupWorkspace(gitBin, slug, recordedSet: string): Fixture =
  ## The source workspace: a clone of the root workspace repo (so a fork has
  ## an ``origin``), the root set's members checked out, and ``recordedSet``
  ## recorded as the primary and only enabled set. The layer sits at
  ## ``<scratch>/layer``, which ``../layer`` names from the source and from a
  ## fork cut beside it alike.
  result.scratch = createTempDir("repro-layered-reposet-" & slug & "-", "")
  result.reproBin = reproBinary()
  let acme = fileUrl(result.scratch / "acme")
  for name in RootMembers:
    result.memberShas.add(seedBareWithFiles(gitBin, result.scratch,
      result.scratch / "acme" / (name & ".git"),
      [("README.md", name & " fixture\n")]))
  discard seedBareWithFiles(gitBin, result.scratch,
    result.scratch / "acme" / (LayerMember & ".git"),
    [("README.md", LayerMember & " fixture\n")])

  # The non-root layer: a plain directory carrying a repo-set the root lacks.
  writeFiles(result.scratch / "layer", [
    ("url-prefixes/acme.toml", urlPrefixToml(acme)),
    ("repos/" & LayerMember & ".toml", fragmentToml(LayerMember)),
    ("repo-sets/" & LayerSet & ".toml", repoSetToml(LayerSet, [LayerMember])),
  ])

  let rootBare = result.scratch / "origin-repro-workspace.git"
  var rootFiles = @[
    ("repro-workspace.toml", LayerSettings),
    ("url-prefixes/acme.toml", urlPrefixToml(acme)),
    ("repo-sets/" & RootSet & ".toml", repoSetToml(RootSet, RootMembers)),
  ]
  for name in RootMembers:
    rootFiles.add(("repos/" & name & ".toml", fragmentToml(name)))
  discard seedBareWithFiles(gitBin, result.scratch, rootBare, rootFiles)

  result.workspaceRoot = result.scratch / "workspace"
  discard requireGit(q(gitBin) & " clone " & q(fileUrl(rootBare)) & " " &
    q(result.workspaceRoot))
  gitConfig(gitBin, result.workspaceRoot)
  check not dirExists(result.workspaceRoot / "projects")
  check not fileExists(result.workspaceRoot / "repo-sets" /
    (LayerSet & ".toml"))
  for name in RootMembers:
    discard requireGit(q(gitBin) & " clone " &
      q(fileUrl(result.scratch / "acme" / (name & ".git"))) & " " &
      q(result.workspaceRoot / name))
    gitConfig(gitBin, result.workspaceRoot / name)
  writeWorkspaceProjects(result.workspaceRoot, @[recordedSet])
  writeWorkspaceBranch(result.workspaceRoot, project = recordedSet,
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
      if entry.hasKey("name") and entry{"path"}.getStr() != ".":
        result.add(entry["name"].getStr())

proc listNames(fx: Fixture; workspaceRoot: string;
               extra: openArray[string] = []): seq[string] =
  var args = @["workspace", "list", "--write-report"]
  for e in extra: args.add(e)
  let res = runRepro(fx, workspaceRoot, args)
  check res.code == 0
  reportedRepoNames(readReport(workspaceRoot, "list"))

proc noResolutionFailure(output: string) =
  check "init_failed" notin output
  check "no manifest layer declares project" notin output
  check "no project or variant named" notin output
  check "fork-branch target is not a git working tree" notin output

suite "a repo-set primary in a workspace with manifest layers":

  test "t_layered_branch_forks_a_root_repo_set":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "branch", RootSet)
      defer: removeDirEventually(fx.scratch)
      let dest = fx.scratch / "feature-infra"

      let res = runRepro(fx, fx.workspaceRoot,
        ["branch", "--write-report", dest, "--projects=" & RootSet])
      check res.code == 0
      noResolutionFailure(res.output)

      check currentBranch(gitBin, dest) == "feature-infra"
      for name in RootMembers:
        check dirExists(dest / name / ".git")
        check currentBranch(gitBin, dest / name) == "feature-infra"
      check not dirExists(dest / LayerMember)
      check readWorkspaceProjects(dest) == @[RootSet]

      # The fork carries its gate from the start: the root and every member
      # hold the managed pre-push dispatcher. The hook installer enumerates
      # the fork's members from its recorded primary, so a repo-set primary
      # must not leave the members ungated (single-repo mode).
      for repoDir in @[dest] & RootMembers.mapIt(dest / it):
        let prePush = repoDir / ".git" / "hooks" / "pre-push"
        check fileExists(prePush)
        if fileExists(prePush):
          check "reprobuild hook dispatcher" in readFile(prePush)
        check fileExists(repoDir / ".git" / "hooks" / "pre-push.repro-managed")

      # The source's membership, the branch pass and the fork's membership
      # are one list: the PS-6 failure was these disagreeing.
      let branched = reportedRepoNames(readReport(dest, "branch"))
      let sourceListed = listNames(fx, fx.workspaceRoot, [RootSet])
      let forkListed = listNames(fx, dest)
      check sourceListed == @RootMembers
      check forkListed == @RootMembers
      for name in RootMembers:
        check name in branched
      check branched.len == RootMembers.len

  test "t_layered_switch_resolves_a_root_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "switch", RootSet)
      defer: removeDirEventually(fx.scratch)

      let res = runRepro(fx, fx.workspaceRoot,
        ["switch", "--write-report", "topic", "-b"])
      check res.code == 0
      noResolutionFailure(res.output)
      for name in RootMembers:
        check currentBranch(gitBin, fx.workspaceRoot / name) == "topic"

  test "t_layered_workspace_lock_resolves_a_root_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "lock", RootSet)
      defer: removeDirEventually(fx.scratch)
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
      noResolutionFailure(res.output)
      let report = readReport(fx.workspaceRoot, "lock")
      check report{"project"}.getStr() == RootSet
      for entry in report{"repos"}.getElems():
        for idx, name in RootMembers:
          if entry{"name"}.getStr() == name:
            check entry{"revision"}.getStr() == fx.memberShas[idx]
      let names = reportedRepoNames(report)
      for name in RootMembers:
        check name in names
      let lockPath = report{"lockFilePath"}.getStr()
      check lockPath.len > 0 and fileExists(lockPath)
      if lockPath.len > 0 and fileExists(lockPath):
        check (DirSep & "locks" & DirSep & RootSet & DirSep) in lockPath
        check readLock(lockPath).lock.project == RootSet

  test "t_layered_workspace_list_resolves_a_root_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "list", RootSet)
      defer: removeDirEventually(fx.scratch)

      check listNames(fx, fx.workspaceRoot) == @RootMembers
      check readReport(fx.workspaceRoot, "list"){"project"}.getStr() ==
        RootSet
      check listNames(fx, fx.workspaceRoot, [RootSet]) == @RootMembers

  test "t_layered_branch_refuses_a_layer_only_repo_set_up_front":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "branch-layer-only", RootSet)
      defer: removeDirEventually(fx.scratch)
      let dest = fx.scratch / "feature-lonly"

      let res = runRepro(fx, fx.workspaceRoot,
        ["branch", "--write-report", dest, "--projects=" & LayerSet])
      check res.code == 2
      check "projects_unresolved" in res.output
      check "init_failed" notin res.output
      # Refused before anything was created.
      check not dirExists(dest)
      check readWorkspaceProjects(fx.workspaceRoot) == @[RootSet]

  test "t_layered_verbs_refuse_a_layer_only_repo_set_primary":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git not on PATH; this case needs real repositories")
    else:
      let fx = setupWorkspace(gitBin, "verbs-layer-only", LayerSet)
      defer: removeDirEventually(fx.scratch)

      for args in [@["switch", "--write-report", "topic", "-b"],
                   @["workspace", "lock", "--write-report"],
                   @["workspace", "list", "--write-report"],
                   @["workspace", "list", "--write-report", LayerSet],
                   @["workspace", "init", "--write-report", LayerSet]]:
        let res = runRepro(fx, fx.workspaceRoot, args)
        check res.code != 0
        check "init_failed" notin res.output
        check LayerSet in res.output
      # Nothing moved: every member is still on `main`, and the layer's
      # member was never cloned.
      for name in RootMembers:
        check currentBranch(gitBin, fx.workspaceRoot / name) == "main"
      check not dirExists(fx.workspaceRoot / LayerMember)
