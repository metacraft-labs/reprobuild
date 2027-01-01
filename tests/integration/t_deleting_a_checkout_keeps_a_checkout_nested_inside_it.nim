## `CLI/workspace.md` § "`repro workspace disable`" — "A deleted tree never
## takes a nested checkout with it" — and `CLI/sync.md` (`--force-sync`; §
## "Automatic cloning of missing repositories", "The clone executor deletes
## only what it created").
##
## Checkout paths may nest: repo A at `app/`, repo B at `app/tools/`, and A's
## `.gitignore` lists `tools/` (the shape the sibling ignore set gives a
## parent). A then reads clean, so every work-loss probe of A passes, and B,
## which is not being removed, is never probed. Each recursive delete of A's
## tree used to take B with it, its unpushed commit and untracked file
## included, with no confirmation naming B:
##
## - `repro workspace disable P --force`, P alone declaring A, `removeDir`-ed
##   `app/`;
## - `repro workspace remove app --force` did the same;
## - `repro workspace sync --force-sync --yes` of a dirty A ran
##   `git clean -ffdx` in `app/`, whose doubled `-f` deletes a nested
##   repository;
## - a sync cloning A while `app/` held only B took `app/` for a half-cloned
##   leftover (no `.git` of its own) and deleted it before cloning.
##
## Each case builds that layout with real Git and drives the real `repro`
## binary: the defect is in what a recursive delete reaches on a real
## filesystem, so a stubbed checkout or a fake git would not exercise it (no
## mocks). Every case has a control in which B lives OUTSIDE `app/`, which
## must delete or reset A exactly as before, so a fix that simply stopped
## deleting would fail it.
##
## A directory inside A that cannot be read may hold a checkout. The cases
## named `..._an_unreadable_directory` give `app/tools/` the mode 000 and
## expect each of the three commands to refuse before it deletes or resets
## anything, and to name the directory. Their controls are the `..._control_...`
## cases of `disable`, `remove` and `--force-sync`: a tree with nothing nested
## is deleted or reset as before. The rule itself, with a directory that fails
## for the search alone, is tested in
## `libs/repro_workspace_vcs/tests/t_nested_checkouts_name_what_could_not_be_read.nim`.
##
## Every case skips (rather than fails) when `git` is absent from PATH, matching
## the convention of the sibling workspace-sync tests.

import std/[os, strutils, unittest]
when defined(posix):
  import std/posix
import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests
import declared_rename_fixture

type Layout = object
  fx: RenameFixture
  gitBin: string
  app: string         ## A's checkout.
  tools: string       ## B's checkout: nested in `app/`, or a sibling of it.
  toolsRel: string
  unpushed: string    ## The sha of B's commit no remote has.

proc newLayout(gitBin, slug: string; nested: bool;
               cloneApp = true): Layout =
  ## Project `P` declares A (`app`) and project `Q` declares B (`app/tools`,
  ## or `tools` for the control). B carries a commit no remote has and an
  ## untracked file: the work a deletion of B would destroy.
  result.gitBin = gitBin
  result.fx = newRenameFixture(gitBin, slug)
  let fx = result.fx
  discard fx.seedOrigin(gitBin, "app",
    extraFiles = [(path: ".gitignore", content: "tools/\n")])
  discard fx.seedOrigin(gitBin, "tools")
  result.toolsRel = if nested: "app/tools" else: "tools"
  fx.writeFragment("app", "app", "app")
  fx.writeFragment("tools", "tools", result.toolsRel)
  fx.writeProject(["app"], projectName = "P")
  fx.writeProject(["tools"], projectName = "Q")
  result.app = fx.workspaceRoot / "app"
  result.tools = fx.workspaceRoot / result.toolsRel
  if cloneApp:
    fx.cloneInto(gitBin, "app", result.app)
  fx.cloneInto(gitBin, "tools", result.tools)
  writeFile(result.tools / "unpushed.txt", "a commit no remote has\n")
  discard requireGit(q(gitBin) & " -C " & q(result.tools) &
    " add unpushed.txt")
  discard requireGit(q(gitBin) & " -C " & q(result.tools) &
    " commit -q -m unpushed")
  result.unpushed = requireGit(q(gitBin) & " -C " & q(result.tools) &
    " rev-parse HEAD").strip()
  writeFile(result.tools / "wip.txt", "uncommitted work\n")
  if cloneApp and nested:
    # The premise: A reads CLEAN, so no work-loss probe of A can stop the
    # deletion, while B holds work.
    check requireGit(q(gitBin) & " -C " & q(result.app) &
      " status --porcelain").strip().len == 0

proc toolsIntact(l: Layout): bool =
  ## B is still there with its unpushed commit and its untracked file.
  dirExists(l.tools / ".git") and fileExists(l.tools / "wip.txt") and
    readFile(l.tools / "wip.txt") == "uncommitted work\n" and
    run(q(l.gitBin) & " -C " & q(l.tools) & " rev-parse HEAD").output.strip() ==
      l.unpushed

proc repro(l: Layout; args: openArray[string]): CmdResult =
  var argv = @[l.fx.reproBin]
  for a in args:
    argv.add(a)
  argv.add("--workspace-root=" & l.fx.workspaceRoot)
  var env = clingoEnv()
  env.add(("REPRO_WORKSPACE_CLONES", l.fx.clonesDir))
  runShell(shellCommand(argv, env = env))

proc dirtyApp(l: Layout) =
  ## Give A something for `--force-sync` to overwrite: a tracked edit and an
  ## untracked file, both of which the reset must remove.
  writeFile(l.app / "README.md", "edited\n")
  writeFile(l.app / "junk.txt", "stray\n")

proc appWasReset(l: Layout): bool =
  readFile(l.app / "README.md") == "seed app\n" and
    not fileExists(l.app / "junk.txt")

proc cloneStagingDir(target: string): string =
  ## Where the clone executor stages a clone of `target`
  ## (`git_actions.cloneStagingPath`), spelled out here so the case compiles
  ## against a `repro` that predates it.
  target.parentDir / ("." & target.lastPathPart & ".repro-clone-staging")

template withGit(body: untyped) =
  let gitBin {.inject.} = findExe("git")
  if gitBin.len == 0:
    skip("git is not on PATH; this case uses real Git repositories")
  else:
    body

proc modesBind(): bool =
  ## Whether a file mode keeps this process out of a directory.
  when defined(posix): geteuid() != 0
  else: false

template withToolsUnreadable(l: Layout; body: untyped) =
  ## Runs `body` while `app/tools/` has the mode 000.
  setFilePermissions(l.tools, {})
  try:
    body
  finally:
    setFilePermissions(l.tools, {fpUserRead, fpUserWrite, fpUserExec})

const RightsReason = "needs POSIX file modes and an account that is not root"

suite "deleting a checkout never deletes a checkout nested inside it":

  test "t_disable_refuses_to_delete_a_tree_holding_a_surviving_checkout":
    withGit:
      let l = newLayout(gitBin, "nest-disable", nested = true)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])

      let res = l.repro(["workspace", "disable", "P", "--force"])
      checkpoint("disable output:\n" & res.output)
      # Primary assertion: B survived, its commit and its file with it.
      check l.toolsIntact()
      # The tree holding it was refused, and the refusal names B.
      check dirExists(l.app / ".git")
      check "app/tools" in res.output
      check res.code == 1
      # The project is disabled either way; only the one tree stayed.
      check readWorkspaceProjects(l.fx.workspaceRoot) == @["Q"]

  test "t_disable_control_still_deletes_a_tree_with_nothing_nested":
    withGit:
      let l = newLayout(gitBin, "nest-disable-ctl", nested = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])

      let res = l.repro(["workspace", "disable", "P", "--force"])
      checkpoint("disable output:\n" & res.output)
      check res.code == 0
      check not dirExists(l.app)
      check l.toolsIntact()

  test "t_disable_deletes_a_nested_checkout_that_is_itself_being_removed":
    ## The rule is about checkouts that STAY. P declares both A (`app`) and
    ## B (`app/tools`), so disabling P removes both, and B nested in A is no
    ## reason to keep A.
    withGit:
      let l = newLayout(gitBin, "nest-disable-both", nested = true)
      defer: removeDir(l.fx.scratch)
      l.fx.writeProject(["app", "tools"], projectName = "P")
      # Q stays enabled (an empty active set is not recorded) but declares
      # an unrelated repo instead of B, so only P declares A and B.
      l.fx.writeFragment("other", "other", "other")
      l.fx.writeProject(["other"], projectName = "Q")
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])

      let res = l.repro(["workspace", "disable", "P", "--force"])
      checkpoint("disable output:\n" & res.output)
      check res.code == 0
      check not dirExists(l.app)
      check readWorkspaceProjects(l.fx.workspaceRoot) == @["Q"]

  test "t_disable_sees_a_surviving_checkout_below_a_removed_nested_one":
    ## A at `app`, B at `app/tools` and C at `app/tools/deep`; P declares A
    ## and B, Q declares C. B is being removed, so it is no reason to keep A,
    ## but C stays, and deleting A (or B) would take C with it. The search
    ## must not stop at B because B is itself being removed.
    withGit:
      let l = newLayout(gitBin, "nest-disable-chain", nested = true)
      defer: removeDir(l.fx.scratch)
      discard l.fx.seedOrigin(gitBin, "deep")
      l.fx.writeFragment("deep", "deep", "app/tools/deep")
      l.fx.writeProject(["app", "tools"], projectName = "P")
      l.fx.writeProject(["deep"], projectName = "Q")
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])
      let deep = l.tools / "deep"
      l.fx.cloneInto(gitBin, "deep", deep)
      writeFile(deep / "wip.txt", "uncommitted work in C\n")

      let res = l.repro(["workspace", "disable", "P", "--force"])
      checkpoint("disable output:\n" & res.output)
      # Primary assertion: C survived with its untracked file.
      check dirExists(deep / ".git")
      check fileExists(deep / "wip.txt")
      check "app/tools/deep" in res.output
      check res.code == 1
      check readWorkspaceProjects(l.fx.workspaceRoot) == @["Q"]

  test "t_remove_refuses_to_delete_a_tree_holding_a_surviving_checkout":
    withGit:
      let l = newLayout(gitBin, "nest-remove", nested = true)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])

      let res = l.repro(["workspace", "remove", "app", "--force"])
      checkpoint("remove output:\n" & res.output)
      check l.toolsIntact()
      check dirExists(l.app / ".git")
      check "app/tools" in res.output
      check "refused" in res.output
      check res.code == 1
      # Refused before anything was mutated: the declaration is still there.
      check "\"app\"" in readFile(l.fx.workspaceRoot / "projects" / "P.toml")

  test "t_remove_control_still_deletes_a_tree_with_nothing_nested":
    withGit:
      let l = newLayout(gitBin, "nest-remove-ctl", nested = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])

      let res = l.repro(["workspace", "remove", "app", "--force"])
      checkpoint("remove output:\n" & res.output)
      check res.code == 0
      check not dirExists(l.app)
      check l.toolsIntact()

  test "t_force_sync_clean_never_reaches_a_nested_checkout":
    withGit:
      let l = newLayout(gitBin, "nest-force", nested = true)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
      l.dirtyApp()

      let res = l.fx.invokeSync(["--force-sync", "--yes"], projectName = "P")
      checkpoint("force-sync output:\n" & res.output)
      # Primary assertion: `git clean -ffdx` in `app/` left B alone.
      check l.toolsIntact()
      # A itself was still overwritten: the exclusion is B, not the clean.
      check res.code == 0
      check l.appWasReset()
      check l.fx.readReport().entryFor("app").field("action") == "force_reset"

  test "t_force_sync_control_resets_a_tree_with_nothing_nested":
    withGit:
      let l = newLayout(gitBin, "nest-force-ctl", nested = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
      l.dirtyApp()

      let res = l.fx.invokeSync(["--force-sync", "--yes"], projectName = "P")
      checkpoint("force-sync output:\n" & res.output)
      check res.code == 0
      check l.appWasReset()
      check l.toolsIntact()

  test "t_clone_refuses_a_target_holding_a_nested_checkout":
    ## A is declared but not checked out, and `app/` holds only B. `app/`
    ## has no `.git` of its own, which the clone executor used to take for a
    ## half-cloned leftover of A's and delete.
    withGit:
      let l = newLayout(gitBin, "nest-clone", nested = true, cloneApp = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])

      let res = l.fx.invokeSync(projectName = "P")
      checkpoint("sync output:\n" & res.output)
      check l.toolsIntact()
      check not dirExists(l.app / ".git")
      check res.code != 0
      check "occupied" in res.output
      # Nothing of the refused clone is left behind beside the target.
      check not dirExists(cloneStagingDir(l.app))

  test "t_clone_never_deletes_unversioned_files_at_its_target":
    ## The same rule without any checkout: a directory of files nobody
    ## versioned, at the path a new fragment declares.
    withGit:
      let l = newLayout(gitBin, "occupied-clone", nested = false,
        cloneApp = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
      createDir(l.app)
      writeFile(l.app / "notes.txt", "nobody versioned this\n")

      let res = l.fx.invokeSync(projectName = "P")
      checkpoint("sync output:\n" & res.output)
      check fileExists(l.app / "notes.txt")
      check readFile(l.app / "notes.txt") == "nobody versioned this\n"
      check not dirExists(l.app / ".git")
      check res.code != 0
      check "occupied" in res.output

  test "t_clone_control_clones_into_an_absent_or_empty_target":
    withGit:
      let l = newLayout(gitBin, "empty-clone", nested = false,
        cloneApp = false)
      defer: removeDir(l.fx.scratch)
      writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
      # An EMPTY directory is used, not refused.
      createDir(l.app)

      let res = l.fx.invokeSync(projectName = "P")
      checkpoint("sync output:\n" & res.output)
      check res.code == 0
      check dirExists(l.app / ".git")
      check fileExists(l.app / "README.md")
      check not dirExists(cloneStagingDir(l.app))

  test "t_disable_keeps_a_tree_with_an_unreadable_directory":
    if not modesBind():
      skip(RightsReason)
    else:
      withGit:
        let l = newLayout(gitBin, "nest-disable-000", nested = true)
        defer: removeDir(l.fx.scratch)
        writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])

        var res: CmdResult
        withToolsUnreadable(l):
          res = l.repro(["workspace", "disable", "P", "--force"])
        checkpoint("disable output:\n" & res.output)
        check l.toolsIntact()
        # A is whole: the deletion was not begun and then given up, which
        # would also exit 1 and could leave these files by chance.
        check "refusing to remove" in res.output
        check "could not be read whether" in res.output
        check "failed to remove" notin res.output
        check dirExists(l.app / ".git")
        check fileExists(l.app / "README.md")
        check l.tools in res.output
        check "Permission denied" in res.output
        check res.code == 1
        check readWorkspaceProjects(l.fx.workspaceRoot) == @["Q"]

  test "t_remove_keeps_a_tree_with_an_unreadable_directory":
    if not modesBind():
      skip(RightsReason)
    else:
      withGit:
        let l = newLayout(gitBin, "nest-remove-000", nested = true)
        defer: removeDir(l.fx.scratch)
        writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])

        var res: CmdResult
        withToolsUnreadable(l):
          res = l.repro(["workspace", "remove", "app", "--force"])
        checkpoint("remove output:\n" & res.output)
        check l.toolsIntact()
        check dirExists(l.app / ".git")
        check fileExists(l.app / "README.md")
        check l.tools in res.output
        check "Permission denied" in res.output
        check res.code == 1
        # Refused before anything was mutated: the declaration is still there.
        check "\"app\"" in readFile(l.fx.workspaceRoot / "projects" / "P.toml")

  test "t_force_sync_changes_nothing_in_a_tree_with_an_unreadable_directory":
    if not modesBind():
      skip(RightsReason)
    else:
      withGit:
        let l = newLayout(gitBin, "nest-force-000", nested = true)
        defer: removeDir(l.fx.scratch)
        writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
        l.dirtyApp()

        var res: CmdResult
        withToolsUnreadable(l):
          res = l.fx.invokeSync(["--force-sync", "--yes"], projectName = "P")
        checkpoint("force-sync output:\n" & res.output)
        check l.toolsIntact()
        # Neither the reset nor the clean has run.
        check readFile(l.app / "README.md") == "edited\n"
        check fileExists(l.app / "junk.txt")
        check l.tools in res.output
        check "Permission denied" in res.output
        check res.code != 0

  test "t_clone_refuses_a_target_that_cannot_be_listed":
    ## Mode 0300: its names cannot be listed, its files open by name.
    if not modesBind():
      skip(RightsReason)
    else:
      withGit:
        let l = newLayout(gitBin, "unlisted-clone", nested = false,
          cloneApp = false)
        defer: removeDir(l.fx.scratch)
        writeWorkspaceProjects(l.fx.workspaceRoot, @["P"])
        createDir(l.app)
        writeFile(l.app / "notes.txt", "nobody versioned this\n")

        var res: CmdResult
        setFilePermissions(l.app, {fpUserWrite, fpUserExec})
        try:
          res = l.fx.invokeSync(projectName = "P")
        finally:
          setFilePermissions(l.app, {fpUserRead, fpUserWrite, fpUserExec})
        checkpoint("sync output:\n" & res.output)
        check readFile(l.app / "notes.txt") == "nobody versioned this\n"
        check not dirExists(l.app / ".git")
        check res.code != 0
        check "occupied" in res.output
        check "could not be listed" in res.output
        check not dirExists(cloneStagingDir(l.app))

  test "t_disable_refuses_a_directory_that_cannot_be_listed":
    ## No checkout is known to be there, so no work-loss probe applies; what
    ## it holds is not known either. Without `--force` nothing changes.
    if not modesBind():
      skip(RightsReason)
    else:
      withGit:
        let l = newLayout(gitBin, "unlisted-disable", nested = false,
          cloneApp = false)
        defer: removeDir(l.fx.scratch)
        writeWorkspaceProjects(l.fx.workspaceRoot, @["P", "Q"])
        createDir(l.app)
        writeFile(l.app / "notes.txt", "nobody versioned this\n")

        var res: CmdResult
        setFilePermissions(l.app, {fpUserWrite, fpUserExec})
        try:
          res = l.repro(["workspace", "disable", "P"])
        finally:
          setFilePermissions(l.app, {fpUserRead, fpUserWrite, fpUserExec})
        checkpoint("disable output:\n" & res.output)
        check readFile(l.app / "notes.txt") == "nobody versioned this\n"
        check "could not be listed" in res.output
        check "chmod u+rwx" in res.output
        check res.code == 2
        check readWorkspaceProjects(l.fx.workspaceRoot) == @["P", "Q"]
