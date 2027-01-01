## RA-9 — `repro ws remove <repo>` destructive-command safety.
##
## Black-box: drives the compiled ``repro`` binary against a hermetic
## two-repo workspace via ``execCmdEx`` (so stdin is NON-TTY by nature).
## The core safety property is that a destructive ``remove`` of a DIRTY
## repo, run in a non-interactive context WITHOUT ``--force``, refuses
## cleanly (non-zero, naming ``--force``) and discards NOTHING — it never
## hangs waiting on a prompt that can't be answered.
##
## Sub-cases (each its own ``test_ra9_*`` block):
##
##   1. ``test_ra9_remove_dirty_non_tty_without_force_refuses_intact``
##      The core safety property: dirty repo, non-TTY, no ``--force`` →
##      exit 2, message names ``--force``, the working tree + the dirty
##      file + the project declaration are LEFT INTACT.
##   2. ``test_ra9_remove_dirty_with_force_performs_removal``
##      The same dirty repo WITH ``--force`` → the working tree is removed
##      and the include declaration is dropped from the project TOML.
##   3. ``test_ra9_remove_clean_repo_allowed_without_force``
##      A clean repo removes without a prompt (nothing to discard).
##   4. ``test_ra9_remove_dry_run_previews_per_repo_effect_no_mutation``
##      ``--dry-run`` enumerates the per-repo effect and mutates nothing.
##
##   5. ``test_ra9_remove_refuses_whatever_the_deletion_gate_names``
##      A clean working tree is not enough: an unpushed commit on a branch, a
##      commit only at a detached HEAD, one kept only by a recovery ref, a
##      stash entry, a new file that the checkout's settings hide, a linked
##      worktree with a new file, a ``.git`` that git cannot read or that is no repository, and a directory that is no
##      checkout. Each is refused with exit 2 and left whole.
##   6. ``test_ra9_remove_with_force_deletes_what_the_gate_names``
##      The same states with ``--force``.
##   7. ``test_ra9_remove_goes_on_once_the_work_is_published``
##      The control: pushed, or the stash dropped, no ``--force`` is needed.
##
##   8. ``test_ra9_remove_refuses_a_checkout_behind_a_link``
##      The checkout path, or a directory on its way, is a link to another
##      directory of the workspace: refused, also with ``--force``, and the
##      declaration stays.
##
## Skip rule: ``git`` missing on PATH (same convention as the M9–M16 and
## RA suites).

import std/[json, os, osproc, strutils, tempfiles, unittest]

import repro_test_support
import repro_test_support/reasoned_skip
import repro_workspace_manifests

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

# ---- fixtures -------------------------------------------------------------

proc seedGitOrigin(gitBin, originPath, workPath: string;
                   branch = "main") =
  discard requireGit(q(gitBin) & " init --bare -b " & branch & " " &
    q(originPath))
  discard requireGit(q(gitBin) & " init -b " & branch & " " & q(workPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " config user.name \"RA9 Tester\"")
  writeFile(workPath / "README.md", "RA9 fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(originPath))
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " push origin " & branch)

proc cloneInto(gitBin, originPath, targetPath: string) =
  discard requireGit(q(gitBin) & " clone " &
    q(fileUrl(originPath)) & " " & q(targetPath))
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(targetPath) &
    " config user.name \"RA9 Tester\"")

proc projectTomlWith2Remotes(libAUrl, libBUrl: string): string =
  "schema = \"reprobuild.workspace.project.v1\"\n\n" &
  "[project]\n" &
  "name = \"lib-a\"\n" &
  "\n" &
  "[[remote]]\nname = \"lib-a-origin\"\nfetch = \"" & libAUrl & "\"\n\n" &
  "[[remote]]\nname = \"lib-b-origin\"\nfetch = \"" & libBUrl & "\"\n\n" &
  "includes = [\n" &
  "  \"repos/lib-a.toml\",\n" &
  "  \"repos/lib-b.toml\",\n" &
  "]\n"

const libAFragmentToml = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "lib-a"
path = "lib-a"
remote = "lib-a-origin"
mainline = "main"
"""

const libBFragmentToml = """
schema = "reprobuild.workspace.repo.v2"

[repo]
name = "lib-b"
path = "lib-b"
remote = "lib-b-origin"
mainline = "main"
"""

type
  Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string
    projectFile: string
    originA: string
    originB: string

proc setupFixture(gitBin, slug: string): Fixture =
  result.scratch = createTempDir("repro-ra9-remove-" & slug & "-", "")
  result.reproBin = reproBinary()
  result.originA = result.scratch / "origin-lib-a.git"
  result.originB = result.scratch / "origin-lib-b.git"
  seedGitOrigin(gitBin, result.originA, result.scratch / "seed-lib-a")
  seedGitOrigin(gitBin, result.originB, result.scratch / "seed-lib-b")

  let workspaceRoot = result.scratch / "workspace"
  createDir(workspaceRoot)
  let manifestsRoot = workspaceRoot
  createDir(manifestsRoot / "projects")
  createDir(manifestsRoot / "repos")
  result.projectFile = manifestsRoot / "projects" / "lib-a.toml"
  writeFile(result.projectFile,
    projectTomlWith2Remotes(fileUrl(result.originA), fileUrl(result.originB)))
  writeFile(manifestsRoot / "repos" / "lib-a.toml", libAFragmentToml)
  writeFile(manifestsRoot / "repos" / "lib-b.toml", libBFragmentToml)

  # Clone both repos into the workspace.
  cloneInto(gitBin, result.originA, workspaceRoot / "lib-a")
  cloneInto(gitBin, result.originB, workspaceRoot / "lib-b")

  # Metadata-only workspace.toml so the project resolves without `init`.
  writeWorkspaceBranch(workspaceRoot, project = "lib-a", branch = "main")
  result.workspaceRoot = workspaceRoot

proc makeDirty(repoPath: string) =
  writeFile(repoPath / "uncommitted.txt", "local work that must not vanish\n")

proc invokeRemove(fx: Fixture; extra: seq[string]): tuple[code: int; output: string] =
  var parts = @[q(fx.reproBin), "ws", "remove"]
  for e in extra: parts.add(q(e))
  parts.add("--workspace-root=" & q(fx.workspaceRoot))
  runCmd(parts.join(" "))

type HeldWork = enum
  ## What a checkout can hold that its remote does not.
  hwUnpushedCommit = "1 unpushed commit(s)"
  hwDetachedCommit = "1 commit(s) reachable only from the detached HEAD"
  hwRecoveryRef = "1 commit(s) under a recovery ref and on no remote"
  hwStash = "1 stash entr(ies)"
  hwHiddenNewFile = "1 uncommitted change(s)"
  hwLinkedWorktree = " 1 uncommitted change(s)"
  hwUnreadableGit = "git cannot read its `.git`"
  hwNoRepository = "its `.git` is not a repository"
  hwNoCheckout = "not a git checkout, and not empty"

proc plant(gitBin: string; fx: Fixture; held: HeldWork): string =
  ## Bring ``lib-b`` into the state ``held``. Returns a file whose survival
  ## shows that the tree was not deleted.
  let repo = fx.workspaceRoot / "lib-b"
  proc git(args: string): string {.discardable.} =
    requireGit(q(gitBin) & " -C " & q(repo) & " " & args)
  proc commitOne() =
    writeFile(repo / "work.txt", "work that exists only here\n")
    git("add work.txt")
    git("commit -m local-only")
  result = repo / "README.md"
  case held
  of hwUnpushedCommit: commitOne()
  of hwDetachedCommit:
    git("checkout --detach")
    commitOne()
  of hwRecoveryRef:
    commitOne()
    git("update-ref refs/repro/pre-pull/main/kept HEAD")
    git("reset --hard origin/main")
  of hwStash:
    writeFile(repo / "README.md", "an edit to put away\n")
    git("stash push")
  of hwHiddenNewFile:
    git("config status.showUntrackedFiles no")
    result = repo / "work.txt"
    writeFile(result, "a new file\n")
  of hwLinkedWorktree:
    removeDir(repo)
    discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot / "lib-a") &
      " worktree add --detach " & q(repo))
    result = repo / "work.txt"
    writeFile(result, "a new file\n")
  of hwUnreadableGit:
    removeDir(repo / ".git")
    writeFile(repo / ".git", "gitdir: " & fx.scratch / "gone" & "\n")
  of hwNoRepository:
    # Git then answers for the repository around it, which ignores ``lib-b``.
    removeDir(repo / ".git")
    createDir(repo / ".git")
    discard requireGit(q(gitBin) & " init -b main " & q(fx.workspaceRoot))
    writeFile(fx.workspaceRoot / ".gitignore", "*\n")
  of hwNoCheckout: removeDir(repo / ".git")
  if held in {hwUnpushedCommit, hwDetachedCommit, hwRecoveryRef, hwStash,
              hwHiddenNewFile}:
    # The premise: the working tree itself is clean.
    check git("status --porcelain").strip().len == 0

proc projectStillIncludes(fx: Fixture; fragment: string): bool =
  readFile(fx.projectFile).contains(fragment)

# ---- the suite ------------------------------------------------------------

suite "RA-9 — repro ws remove destructive-command safety":

  test "test_ra9_remove_dirty_non_tty_without_force_refuses_intact":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "dirty-refuse")
      defer: removeDir(fx.scratch)

      let dirtyRepo = fx.workspaceRoot / "lib-b"
      makeDirty(dirtyRepo)
      check fileExists(dirtyRepo / "uncommitted.txt")

      # Non-TTY (execCmdEx), no --force, dirty target → REFUSE.
      let res = invokeRemove(fx, @["lib-b"])
      check res.code != 0
      check res.code == 2
      # The message names the opt-out flag so the operator knows the remedy.
      check res.output.contains("--force")
      # Core safety property: NOTHING discarded — the dirty working tree,
      # the dirty file, and the project declaration are all intact.
      check dirExists(dirtyRepo)
      check fileExists(dirtyRepo / "uncommitted.txt")
      check fileExists(dirtyRepo / ".git" / "config")
      check projectStillIncludes(fx, "repos/lib-b.toml")
      check projectStillIncludes(fx, "repos/lib-a.toml")

  test "test_ra9_remove_dirty_with_force_performs_removal":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "dirty-force")
      defer: removeDir(fx.scratch)

      let dirtyRepo = fx.workspaceRoot / "lib-b"
      makeDirty(dirtyRepo)
      check dirExists(dirtyRepo)

      # --force opts out of the prompt → the removal proceeds.
      let res = invokeRemove(fx, @["lib-b", "--force"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      # The working tree (and its object store under .git) is gone.
      check not dirExists(dirtyRepo)
      # The declaration was dropped from the project TOML — lib-b's include
      # is gone, lib-a's remains.
      check not projectStillIncludes(fx, "repos/lib-b.toml")
      check projectStillIncludes(fx, "repos/lib-a.toml")
      # The OTHER repo is untouched.
      check dirExists(fx.workspaceRoot / "lib-a")

  test "test_ra9_remove_clean_repo_allowed_without_force":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "clean")
      defer: removeDir(fx.scratch)

      let cleanRepo = fx.workspaceRoot / "lib-b"
      check dirExists(cleanRepo)

      # Clean tree: nothing to discard, so no --force is needed.
      let res = invokeRemove(fx, @["lib-b"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      check not dirExists(cleanRepo)
      check not projectStillIncludes(fx, "repos/lib-b.toml")
      check projectStillIncludes(fx, "repos/lib-a.toml")

  test "test_ra9_remove_refuses_whatever_the_deletion_gate_names":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      for held in HeldWork:
        let fx = setupFixture(gitBin, "gate")
        defer: removeDir(fx.scratch)
        let sign = plant(gitBin, fx, held)
        let content = readFile(sign)

        let res = invokeRemove(fx, @["lib-b"])
        checkpoint($held & ", output: " & res.output)
        check fileExists(sign)
        check fileExists(sign) and readFile(sign) == content
        check res.code == 2
        check res.output.contains("--force")
        check res.output.contains($held)
        if held == hwDetachedCommit:
          check res.output.contains("(detached at ")
        check projectStillIncludes(fx, "repos/lib-b.toml")

  test "test_ra9_remove_with_force_deletes_what_the_gate_names":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      for held in HeldWork:
        let fx = setupFixture(gitBin, "gate-force")
        defer: removeDir(fx.scratch)
        discard plant(gitBin, fx, held)

        let res = invokeRemove(fx, @["lib-b", "--force"])
        checkpoint($held & ", output: " & res.output)
        check res.code == 0
        # What is lost is named even then.
        check res.output.contains($held)
        check not dirExists(fx.workspaceRoot / "lib-b")
        check not projectStillIncludes(fx, "repos/lib-b.toml")
        check dirExists(fx.workspaceRoot / "lib-a")

  test "test_ra9_remove_goes_on_once_the_work_is_published":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      for held in [hwUnpushedCommit, hwDetachedCommit, hwRecoveryRef,
                   hwStash]:
        let fx = setupFixture(gitBin, "gate-published")
        defer: removeDir(fx.scratch)
        discard plant(gitBin, fx, held)
        let repo = fx.workspaceRoot / "lib-b"
        discard requireGit(q(gitBin) & " -C " & q(repo) & " " &
          (case held
           of hwStash: "stash drop"
           of hwRecoveryRef:
             "push origin refs/repro/pre-pull/main/kept:refs/heads/published"
           else: "push origin HEAD:refs/heads/published"))

        let res = invokeRemove(fx, @["lib-b"])
        checkpoint($held & ", output: " & res.output)
        check res.code == 0
        check not dirExists(repo)
        check not projectStillIncludes(fx, "repos/lib-b.toml")

  test "test_ra9_remove_refuses_a_checkout_behind_a_link":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      for onTheWay in [false, true]:
        let fx = setupFixture(gitBin, "link")
        defer: removeDir(fx.scratch)
        let kept = fx.workspaceRoot / "kept"
        createDir(kept)
        moveDir(fx.workspaceRoot / "lib-b", kept / "lib-b")
        if onTheWay:
          createSymlink(kept, fx.workspaceRoot / "way")
          let fragment = fx.workspaceRoot / "repos" / "lib-b.toml"
          writeFile(fragment, readFile(fragment).replace("path = \"lib-b\"",
            "path = \"way/lib-b\""))
        else:
          createSymlink(kept / "lib-b", fx.workspaceRoot / "lib-b")

        let res = invokeRemove(fx, @["lib-b", "--force"])
        checkpoint("on the way: " & $onTheWay & ", output: " & res.output)
        check fileExists(kept / "lib-b" / "README.md")
        check dirExists(kept / "lib-b" / ".git")
        check projectStillIncludes(fx, "repos/lib-b.toml")
        check res.output.contains("link")
        check res.code == 1

  test "test_ra9_remove_dry_run_previews_per_repo_effect_no_mutation":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "dry-run")
      defer: removeDir(fx.scratch)

      let target = fx.workspaceRoot / "lib-b"
      makeDirty(target)

      # --dry-run with --json: enumerate the per-repo effect, mutate nothing.
      let res = invokeRemove(fx, @["lib-b", "--dry-run", "--json"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      # The JSON report names the per-repo effect. ``execCmdEx`` merges
      # stdout+stderr, and the preview lines go to stderr BEFORE the JSON
      # object on stdout, so slice from the first ``{``.
      let braceIdx = res.output.find('{')
      check braceIdx >= 0
      let parsed = parseJson(res.output[braceIdx .. ^1])
      check parsed["repos"].len == 1
      check parsed["repos"][0]["name"].getStr() == "lib-b"
      check parsed["repos"][0]["path"].getStr() == "lib-b"
      check parsed["repos"][0]["effect"].getStr() == "would_remove"
      check parsed["repos"][0]["dirty"].getBool() == true
      check parsed["declarationChanged"].getBool() == false
      # Nothing mutated: the tree, the dirty file, and the declaration stay.
      check dirExists(target)
      check fileExists(target / "uncommitted.txt")
      check projectStillIncludes(fx, "repos/lib-b.toml")
