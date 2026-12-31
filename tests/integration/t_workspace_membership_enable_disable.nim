## WV-1 / WV-2 — the MEMBERSHIP axis: `repro workspace enable` / `disable`,
## and the `repro ws` namespace alias.
##
## Membership is "which projects are active in THIS workspace" — a local,
## private, reversible fact recorded in `.repro/workspace.toml`. It is a
## different axis from DEFINITION (which projects exist at all), which is
## `projects`/`repos` `add`/`remove` and is covered by
## `t_workspace_definition_projects_repos`. See CLI/workspace.md §"The Two
## Axes".
##
## Fixture (hermetic, local `git init --bare` upstreams): projects `alpha`
## (repos `shared`, `alpha-only`) and `beta` (repos `shared`, `beta-only`).
## `shared` is included by BOTH, which is what makes the "disable removes only
## what is unique" rule observable at all.
##
## Asserted:
##   1. `repro ws enable beta` is the same command as
##      `repro workspace enable beta` — the alias is resolved before routing.
##   2. `disable beta` drops membership, removes `beta-only`, and LEAVES
##      `shared` (still declared by the enabled `alpha`) and `alpha-only`.
##   3. `disable` refuses (exit 2) when a checkout it would remove carries
##      commits no remote has — and refuses BEFORE removing anything, so the
##      membership record and every working tree are untouched.
##   4. `--keep-checkouts` records the membership change and leaves the tree.
##   5. `enable` of an UNDEFINED project is refused (exit 2) and names the
##      definition verbs; membership is unchanged.
##   6. Disabling the LAST enabled project records the empty active set
##      (Workspace-Manifests.md §"Active Project Set": `projects = []`, no
##      `project`, every other field kept), which the listing and
##      `workspace status`
##      read as "no project", and `enable` adds the first project back.
##   7. Control for 6: disabling the PRIMARY of two projects records the
##      remaining one as primary (CLI/workspace.md §"repro workspace disable").
##
## No mocks: every git operation runs against real local repositories, and the
## CLI under test is the engine-built `build/bin/repro`.

import std/[json, options, os, osproc, strutils, tempfiles, unittest]
import repro_test_support/reasoned_skip

import repro_test_support
import repro_workspace_manifests

proc q(value: string): string = quoteShell(value)

proc requireGit(command: string): string =
  let res = execCmdEx(command)
  if res.exitCode != 0:
    checkpoint("command failed: " & command & "\nexit=" & $res.exitCode &
      "\n" & res.output)
    quit 1
  res.output

proc repoRoot(): string =
  result = currentSourcePath().parentDir.parentDir.parentDir

proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc seedOrigin(gitBin, originPath, workPath: string) =
  discard requireGit(q(gitBin) & " init --bare -b main " & q(originPath))
  discard requireGit(q(gitBin) & " init -b main " & q(workPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.name \"WV Tester\"")
  writeFile(workPath / "README.md", "membership fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(originPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " push origin main")

proc remoteBlock(name, url: string): string =
  "[[remote]]\nname = \"" & name & "\"\nfetch = \"" & url & "\"\n\n"

proc repoFragment(name, remote: string): string =
  "schema = \"reprobuild.workspace.repo.v2\"\n\n" &
  "[repo]\n" &
  "name = \"" & name & "\"\n" &
  "path = \"" & name & "\"\n" &
  "remote = \"" & remote & "\"\n" &
  "mainline = \"main\"\n"

proc projectFile(name, remotes: string; includes: openArray[string]): string =
  var body = "schema = \"reprobuild.workspace.project.v1\"\n\n" &
    "[project]\nname = \"" & name & "\"\n" &
    "\n" & remotes & "includes = [\n"
  for inc in includes:
    body.add("  \"" & inc & "\",\n")
  body.add("]\n")
  body

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    gitBin: string

proc setupFixture(gitBin, slug: string): Fixture =
  result.scratch = createTempDir("repro-wv2-" & slug & "-", "")
  result.reproBin = reproBinary()
  result.gitBin = gitBin
  let workspaceRoot = result.scratch / "workspace"
  createDir(workspaceRoot / "projects")
  createDir(workspaceRoot / "repos")

  var remotes = ""
  for name in ["shared", "alpha-only", "beta-only"]:
    let origin = result.scratch / ("origin-" & name & ".git")
    seedOrigin(gitBin, origin, result.scratch / ("seed-" & name))
    remotes.add(remoteBlock(name & "-origin", fileUrl(origin)))
    writeFile(workspaceRoot / "repos" / (name & ".toml"),
      repoFragment(name, name & "-origin"))

  writeFile(workspaceRoot / "projects" / "alpha.toml",
    projectFile("alpha", remotes,
      ["repos/shared.toml", "repos/alpha-only.toml"]))
  writeFile(workspaceRoot / "projects" / "beta.toml",
    projectFile("beta", remotes,
      ["repos/shared.toml", "repos/beta-only.toml"]))

  writeWorkspaceProjects(workspaceRoot, @["alpha"])
  for name in ["shared", "alpha-only"]:
    discard requireGit(q(gitBin) & " clone " &
      q(fileUrl(result.scratch / ("origin-" & name & ".git"))) & " " &
      q(workspaceRoot / name))
  result.workspaceRoot = workspaceRoot

proc runRepro(fx: Fixture; args: openArray[string]): CmdResult =
  var argv = @[fx.reproBin]
  for a in args: argv.add(a)
  argv.add("--workspace-root=" & fx.workspaceRoot)
  runShell(shellCommand(argv))

proc activeSet(fx: Fixture): seq[string] =
  let listed = runRepro(fx, ["workspace", "projects", "list", "--enabled"])
  for line in listed.output.splitLines():
    let t = line.strip()
    if t.len > 0:
      result.add(t.split('\t')[0])

suite "WV-1/WV-2 — workspace membership (enable / disable / ws alias)":

  test "t_workspace_ws_alias_dispatches":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "alias")
      defer: removeDir(fx.scratch)

      # The alias is resolved once, before subcommand routing, so it is the
      # SAME command rather than a second surface that could drift.
      let viaAlias = runRepro(fx, ["ws", "enable", "beta"])
      if viaAlias.code != 0:
        checkpoint("output: " & viaAlias.output)
      check viaAlias.code == 0
      check activeSet(fx) == @["alpha", "beta"]
      check dirExists(fx.workspaceRoot / "beta-only" / ".git")

      # `ws` in a NON-leading position stays an ordinary argument.
      let listed = runRepro(fx, ["workspace", "projects", "list"])
      check listed.code == 0

  test "t_workspace_disable_keeps_shared_repos":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "shared")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["workspace", "enable", "beta"]).code == 0
      check dirExists(fx.workspaceRoot / "beta-only" / ".git")

      let res = runRepro(fx, ["workspace", "disable", "beta"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      check activeSet(fx) == @["alpha"]

      # Unique to beta → removed. Declared by the still-enabled alpha → kept.
      check not dirExists(fx.workspaceRoot / "beta-only")
      check dirExists(fx.workspaceRoot / "shared" / ".git")
      check dirExists(fx.workspaceRoot / "alpha-only" / ".git")

  test "t_workspace_disable_refuses_unpushed_work":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "unpushed")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["workspace", "enable", "beta"]).code == 0
      let betaOnly = fx.workspaceRoot / "beta-only"

      # A commit that exists in this checkout and nowhere else. Deleting the
      # tree would destroy it, so the whole command must refuse.
      writeFile(betaOnly / "local.txt", "work that exists only here\n")
      discard requireGit(q(gitBin) & " -C " & q(betaOnly) &
        " config user.email tester@example.invalid")
      discard requireGit(q(gitBin) & " -C " & q(betaOnly) &
        " config user.name \"WV Tester\"")
      discard requireGit(q(gitBin) & " -C " & q(betaOnly) & " add local.txt")
      discard requireGit(q(gitBin) & " -C " & q(betaOnly) &
        " commit -m local-only")

      let refused = runRepro(fx, ["workspace", "disable", "beta"])
      check refused.code == 2
      check refused.output.contains("beta-only")
      check refused.output.contains("unpushed")
      # Refused BEFORE anything moved: membership AND the tree are intact.
      check activeSet(fx) == @["alpha", "beta"]
      check dirExists(betaOnly / ".git")
      check fileExists(betaOnly / "local.txt")

      # `--keep-checkouts` is the documented way out: drop membership, keep
      # every working tree exactly where it is.
      let kept = runRepro(fx, ["workspace", "disable", "beta",
        "--keep-checkouts"])
      if kept.code != 0:
        checkpoint("output: " & kept.output)
      check kept.code == 0
      check activeSet(fx) == @["alpha"]
      check fileExists(betaOnly / "local.txt")

  test "t_workspace_disable_refuses_a_commit_only_at_a_detached_head":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "detached")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["workspace", "enable", "beta"]).code == 0
      let betaOnly = fx.workspaceRoot / "beta-only"
      let git = q(gitBin) & " -C " & q(betaOnly) &
        " -c user.email=tester@example.invalid -c user.name=Tester "
      discard requireGit(git & "checkout --detach")
      writeFile(betaOnly / "local.txt", "work that exists only here\n")
      discard requireGit(git & "add local.txt")
      discard requireGit(git & "commit -m local-only")

      let refused = runRepro(fx, ["workspace", "disable", "beta"])
      checkpoint("output: " & refused.output)
      check refused.code == 2
      check refused.output.contains("detached HEAD")
      check activeSet(fx) == @["alpha", "beta"]
      check fileExists(betaOnly / "local.txt")

      # Control: published, the same checkout goes without `--force`. Only
      # when it is still there: the helper ends the whole program on an error.
      if dirExists(betaOnly):
        discard requireGit(git & "push origin HEAD:refs/heads/published")
        check runRepro(fx, ["workspace", "disable", "beta"]).code == 0
        check not dirExists(betaOnly)

  test "t_workspace_disable_keeps_a_checkout_behind_a_link":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "link")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["workspace", "enable", "beta"]).code == 0
      let kept = fx.workspaceRoot / "kept"
      moveDir(fx.workspaceRoot / "beta-only", kept)
      createSymlink(kept, fx.workspaceRoot / "beta-only")

      let res = runRepro(fx, ["workspace", "disable", "beta", "--force"])
      checkpoint("output: " & res.output)
      check dirExists(kept / ".git")
      check res.output.contains("link")
      check res.code == 1
      check activeSet(fx) == @["alpha"]

  test "t_workspace_enable_refuses_undefined_project":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "undefined")
      defer: removeDir(fx.scratch)

      # Enabling is not how a repo-set comes into existence — recording
      # membership no manifest layer can resolve breaks every later command.
      let refused = runRepro(fx, ["workspace", "enable", "nosuchproject"])
      check refused.code == 2
      check refused.output.contains("nosuchproject")
      # The verb the refusal points at is the DEFINITION one, now named for
      # the thing it defines (Workspace-Membership-Model.md retires "project").
      check refused.output.contains("sets add")
      check activeSet(fx) == @["alpha"]

  test "t_workspace_disable_last_project_records_the_empty_set":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH; the fixture needs real local repositories")
    else:
      let fx = setupFixture(gitBin, "lastproject")
      defer: removeDir(fx.scratch)
      # The empty set must keep the state file's other fields, so record one.
      writeWorkspaceBranch(fx.workspaceRoot, "alpha", "main")
      let statePath = workspaceStatePath(fx.workspaceRoot)

      let res = runRepro(fx, ["workspace", "disable", "alpha"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      # The serialized empty set: `projects = []` and no `project` key.
      let text = readFile(statePath)
      checkpoint("state file:\n" & text)
      var lines: seq[string]
      for line in text.splitLines():
        lines.add(line.strip())
      check "projects = []" in lines
      for line in lines:
        check not line.startsWith("project ")
        check not line.startsWith("project=")
      check "branch = \"main\"" in lines
      # The strict reader accepts the shape and reads it as no project.
      let local = readWorkspaceLocal(statePath)
      check local.workspace.project == ""
      check local.workspace.projects.len == 0
      check local.workspace.branch == some("main")
      check readWorkspaceProjects(fx.workspaceRoot).len == 0
      # Both checkouts were unique to alpha and clean, so they are gone.
      check not dirExists(fx.workspaceRoot / "shared")
      check not dirExists(fx.workspaceRoot / "alpha-only")

      let listed = runRepro(fx,
        ["workspace", "projects", "list", "--enabled", "--json"])
      if listed.code != 0:
        checkpoint("list output: " & listed.output)
      check listed.code == 0
      if listed.code == 0:
        let doc = parseJson(listed.output)
        check doc["primary"].getStr() == ""
        check doc["sets"].len == 0

      # `repro status` in the issue's wording is `repro workspace status`:
      # the engine has no top-level `status` verb.
      let status = runRepro(fx, ["workspace", "status"])
      if status.code != 0:
        checkpoint("status output: " & status.output)
      check status.code == 0
      check "workspace-state.toml" notin status.output

      # Only `enable` adds a project back. The writer's canonical single-project
      # form omits `projects` (Workspace-Manifests.md lets a reader treat a
      # lone `project` as `[project]`), so the set is asserted through the
      # reader and the key, not through a byte layout.
      let enabled = runRepro(fx, ["workspace", "enable", "alpha"])
      if enabled.code != 0:
        checkpoint("enable output: " & enabled.output)
      check enabled.code == 0
      let back = readWorkspaceLocal(statePath)
      check back.workspace.project == "alpha"
      check back.workspace.projects.len == 0 or
        back.workspace.projects == @["alpha"]
      check back.workspace.branch == some("main")
      check readWorkspaceProjects(fx.workspaceRoot) == @["alpha"]
      check "projects = []" notin readFile(statePath)
      check activeSet(fx) == @["alpha"]

  test "t_workspace_disable_primary_promotes_the_next_project":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH; the fixture needs real local repositories")
    else:
      let fx = setupFixture(gitBin, "primary")
      defer: removeDir(fx.scratch)

      check runRepro(fx, ["workspace", "enable", "beta"]).code == 0
      check activeSet(fx) == @["alpha", "beta"]

      let res = runRepro(fx, ["workspace", "disable", "alpha"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      let local = readWorkspaceLocal(workspaceStatePath(fx.workspaceRoot))
      check local.workspace.project == "beta"
      check readWorkspaceProjects(fx.workspaceRoot) == @["beta"]
      check activeSet(fx) == @["beta"]
      # `shared` is still declared by beta; only alpha's own tree goes.
      check dirExists(fx.workspaceRoot / "shared" / ".git")
      check not dirExists(fx.workspaceRoot / "alpha-only")
