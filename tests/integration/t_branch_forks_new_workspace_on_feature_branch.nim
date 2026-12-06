## M27 — ``repro branch <name> <path>`` FORKS the workspace onto a
## new feature branch in a fresh directory.
##
## The optional second positional is the whole mode switch: with it, the
## command materializes a NEW workspace at ``<path>`` and starts ``<branch>``
## there while leaving the current workspace untouched. Existing source
## checkouts are cut from their committed HEADs — including local-only commits;
## a source checkout that is absent is materialized only in the target under
## its declared checkout rules and branched from that exact target HEAD. See
## ``reprobuild-specs/CLI/branch.md`` §"Fork form" and the M27 milestone in
## ``reprobuild-specs/Workspace-Management.milestones.org``.
##
## Sub-cases:
##
##   1. ``test_m27_fork_materializes_new_workspace_on_branch`` — happy path.
##      Exit 0, ``mode = "fork"``; every member repo AND the workspace root
##      repo land on the branch; metadata records the branch +
##      ``feature_started``; the SOURCE workspace is provably unchanged
##      (still on its old branch, no new branch, no ``.repro`` churn).
##   2. ``test_m27_fork_cuts_from_local_only_commit`` — a commit that exists
##      ONLY in the source checkout (never pushed) is the branch point in the
##      fork. Falsifies "the fork just clones the remote tip". Requires the
##      F0.3 ``--unpublished=carry`` opt-in, since the default is now to refuse
##      rather than to manufacture a workspace that cannot push; the refusal
##      and the other two policies are gated in
##      ``t_branch_unpublished_source_head.nim``.
##   3. ``test_m27_fork_leaves_uncommitted_work_behind_by_default`` — a dirty
##      source is NOT refused (unlike the in-place form) and its uncommitted
##      changes do NOT appear in the fork.
##   4. ``test_m27_fork_include_changes_copies_uncommitted_work`` — with
##      ``--include-changes`` both a tracked modification and an untracked new
##      file are copied into the fork, and the SOURCE still has them (copy,
##      never move).
##   5. ``test_m27_fork_refuses_non_empty_destination`` — exit 2, and the
##      pre-existing file in the destination is left byte-identical.
##   6. ``test_m27_fork_refuses_cwd_or_ancestor_destination`` — exit 2; the
##      run directory is not turned into a workspace.
##   7. ``test_m27_fork_refuses_when_branch_exists_on_remote`` — exit 2 with
##      the ``init`` + ``checkout`` remedy named; nothing is materialized.
##   8. ``test_m27_fork_rerun_is_idempotent`` — re-running the identical
##      command against the finished fork converges (exit 0) rather than
##      colliding, per the resumable/no-rollback contract.
##   9. ``test_m27_workspace_branch_alias_forks_identically`` — the namespaced
##      spelling ``repro workspace branch <name> <path>`` is the SAME command.
##  10. ``test_m27_include_changes_requires_the_fork_form`` — the flag is a
##      usage error in place (nothing to copy into).
##  11. ``t_workspace_new_derives_branch_from_basename`` — the namespaced
##      ``workspace new`` spelling derives the branch when no override is set.
##  12. ``t_branch_refuses_destination_inside_workspace`` — a nested target
##      is refused with both the switch-in-place and sibling-workspace remedies.
##  13. ``t_workspace_new_existing_branch_checks_out`` — the adoption form
##      checks out a branch present on every remote and rejects one absent
##      everywhere.
##  14. ``t_workspace_new_requires_a_destination_path`` — unlike the
##      no-argument show form, the ``new`` verb requires a target path.
##  15. ``t_branch_fork_materializes_repo_missing_from_source`` — an absent
##      source checkout is cloned only in the target under the ordinary
##      declared checkout rules, then branched at that exact target baseline;
##      the source stays absent and the report records distinct provenance.
##  16. ``t_branch_fork_rejects_invalid_declared_baseline`` — the same
##      target-only path fails when the manifest-declared branch is absent;
##      it does not fall back to the remote's default branch or repair source.
##      Target init had materialized the root and another member, but no
##      branch exists anywhere, so the run removes what it created; the text
##      summary says so, never a preflight refusal claiming that nothing was
##      created and never "left in place". The report goes to the SOURCE.
##  17. ``t_branch_fork_json_abort_leaves_no_destination`` — the incident
##      itself (``--json``, no ``--write-report``, run inside the source):
##      exit 1, the destination does not exist afterwards, stdout carries
##      ``destinationState = "removed"``, ``branch-failure-report.json`` is in
##      the SOURCE workspace, and the source is otherwise untouched.
##  18. ``t_branch_fork_abort_removes_parent_directories_it_created`` — a
##      destination whose parents were missing (``a/b/fork``) is removed from
##      the topmost directory the run created (``a``).
##  19. ``t_branch_fork_abort_empties_a_pre_existing_empty_destination`` — an
##      empty destination directory is emptied and kept.
##  20. ``t_branch_fork_abort_rerun_finds_no_leftover`` — a second identical
##      run finds nothing at the destination and fails the same way, writing
##      nothing there.
##  21. ``t_branch_fork_abort_keeps_a_pre_existing_partial_fork`` — a
##      destination that already held a fork of this workspace is never
##      removed: ``destinationState = "kept"``, the ``rm -rf`` remedy names it,
##      and the report goes to the source rather than into the kept tree.
##  22. ``t_branch_fork_abort_never_removes_what_its_root_clone_did_not_make``
##      — a destination spelled ``missing/../occupied`` looks absent before
##      the run, but resolves to an operator directory with content once the
##      root clone creates ``missing``. The clone refuses it, and the run must
##      not remove it: only a root clone that succeeded makes the tree the
##      run's.
##  23. ``t_branch_fork_materializes_member_only_the_source_root_head_declares``
##      — the source root is on a pushed branch that is not ``origin/HEAD``,
##      and only that branch declares lib-c, which the source never checked
##      out. The fork materializes lib-c from the manifests at the source
##      root's HEAD and branches it.
##  24. ``t_branch_fork_skips_a_source_member_its_committed_manifests_omit``
##      — lib-c is declared only by an uncommitted edit of the source root;
##      the committed manifests the new workspace is cut from omit it. The
##      fork succeeds, reports lib-c ``not_materialized`` with the reason and
##      the ``repro ws enable`` remedy, and never probes the missing checkout.
##  25. ``t_branch_fork_materializes_member_a_local_only_root_commit_declares``
##      — as case 23, but the commit declaring lib-c exists only in the source
##      root (never pushed). The new root fetches it from the source root,
##      materializes lib-c from it, and cuts its branch there.
##
## Real components (NO mocks): the real ``git`` binary, real bare repos on the
## real filesystem, and the real engine-built ``build/bin/repro`` spawned as a
## subprocess. The only substitution is local bare repos + ``file://`` URLs
## standing in for network remotes, which keeps the test hermetic (no network)
## — the same convention every workspace integration test uses.
##
## Falsifiability:
##   - If the fork cut from the remote tip instead of the source HEAD, case 2
##     fails (the local-only commit would be absent).
##   - If the workspace ROOT repo were left unbranched, case 1's root-branch
##     assertion fails.
##   - If the source workspace were mutated (switched/stashed), case 1's
##     source-untouched assertions and case 4's source-still-dirty assertion
##     fail.
##   - If ``--include-changes`` were a no-op, case 4 fails; if it leaked by
##     default, case 3 fails.
##   - If the destination guards regressed, cases 5/6 would materialize a
##     workspace and their "untouched" assertions fail; case 12 independently
##     covers the nested-destination diagnostic and remedies.
##   - If branch derivation, adoption, or verb-specific path validation drift,
##     cases 11, 13, and 14 fail at their branch/exit/diagnostic assertions.
##   - If an absent source checkout were still treated as a failed probe, case
##     15 exits before creating the target. If it silently used a guessed
##     remote/default revision, the asserted target SHA/provenance fails.
##   - If target init read the manifests at ``origin/HEAD`` rather than at
##     the source root's HEAD, case 23 never clones lib-c and fails with
##     ``probe_failed``; if a member nothing materialized were still probed,
##     case 24 exits 1 with the ``cannot change to`` probe failure. If the
##     new root could only reach commits its origin has, case 25 fails with
##     ``root_checkout_failed``.
##   - If target materialization silently fell back from an invalid declared
##     branch to remote HEAD, case 16 would produce a lib-b checkout and pass
##     the branch stage instead of failing materialization.
##   - If an abort that created no branch left its materialization behind,
##     cases 16-20 find the destination (or its created parents) on disk; if
##     the cleanup reached a destination that pre-existed with content, case
##     21 finds its root clone gone, and case 22 finds the operator's file
##     gone. If the failure report were written into
##     the destination, cases 16, 17 and 21 find it missing from the source.
##
## Skip rule: ``git`` missing on PATH (same convention as M9–M16).

import std/[json, options, os, osproc, strutils, tempfiles, unittest]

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

# Test-Fixtures-In-Build-Graph M1: ``repro`` is a build-graph artifact
# (``reprobuild.apps.repro`` → ``build/bin/repro``, built by ``just bootstrap``
# / the apps collection before tests run). Assert it exists and use it instead
# of recompiling ``apps/repro/repro.nim`` at test runtime.
proc reproBinary(): string =
  requireBinary(repoRoot() / "build" / "bin" / addFileExt("repro", ExeExt),
    "reprobuild.apps.repro")

proc gitConfig(gitBin, repoPath: string) =
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.email tester@example.invalid")
  discard requireGit(q(gitBin) & " -C " & q(repoPath) &
    " config user.name \"M27 Tester\"")

proc seedGitOrigin(gitBin, originPath, workPath: string;
                   branch = "main"): string =
  ## Bare origin + a seeded working clone pushed to it. Returns the HEAD SHA.
  discard requireGit(q(gitBin) & " init --bare -b " & branch & " " &
    q(originPath))
  discard requireGit(q(gitBin) & " init -b " & branch & " " & q(workPath))
  gitConfig(gitBin, workPath)
  writeFile(workPath / "README.md", "M27 fixture\n")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " add README.md")
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " commit -m fixture")
  discard requireGit(q(gitBin) & " -C " & q(workPath) &
    " remote add origin " & q(fileUrl(originPath)))
  discard requireGit(q(gitBin) & " -C " & q(workPath) & " push origin " & branch)
  result = requireGit(q(gitBin) & " -C " & q(workPath) &
    " rev-parse HEAD").strip()

proc seedBareWithFiles(gitBin, scratch, barePath: string;
                       files: openArray[(string, string)]) =
  ## Build a bare repo whose tip carries the given files (used for the ROOT
  ## workspace repo, which must carry the membership manifests).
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
  removeDir(barePath)
  discard requireGit(q(gitBin) & " clone --bare " & q(workPath) & " " &
    q(barePath))

proc currentBranch(gitBin, repoPath: string): string =
  let res = runCmd(q(gitBin) & " -C " & q(repoPath) &
    " symbolic-ref --short -q HEAD")
  if res.code != 0: "" else: res.output.strip()

proc headSha(gitBin, repoPath: string): string =
  requireGit(q(gitBin) & " -C " & q(repoPath) & " rev-parse HEAD").strip()

proc localBranchExists(gitBin, repoPath, branch: string): bool =
  runCmd(q(gitBin) & " -C " & q(repoPath) &
    " rev-parse --verify --quiet refs/heads/" & branch).code == 0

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
  M27Fixture = object
    scratch: string
    reproBin: string
    workspaceRoot: string      ## the SOURCE workspace (a clone of rootBare)
    rootBare: string
    libAOrigin: string
    libBOrigin: string

proc setupFixture(gitBin, slug: string): M27Fixture =
  ## A source workspace that is a real clone of a root workspace repo, so the
  ## fork has an ``origin`` to clone from — the shape `repro workspace init`
  ## produces and the shape the fork form requires.
  result.scratch = createTempDir("repro-m27-fork-" & slug & "-", "")
  result.reproBin = reproBinary()

  result.libAOrigin = result.scratch / "origin-lib-a.git"
  result.libBOrigin = result.scratch / "origin-lib-b.git"
  discard seedGitOrigin(gitBin, result.libAOrigin,
    result.scratch / "seed-lib-a")
  discard seedGitOrigin(gitBin, result.libBOrigin,
    result.scratch / "seed-lib-b")

  # The ROOT workspace repo carries the membership manifests at its top level
  # (the native layout: projects/ + repos/ at the workspace root).
  result.rootBare = result.scratch / "origin-repro-workspace.git"
  seedBareWithFiles(gitBin, result.scratch, result.rootBare, [
    ("projects/lib-a.toml", projectTomlWith2Remotes(
      fileUrl(result.libAOrigin), fileUrl(result.libBOrigin))),
    ("repos/lib-a.toml", libAFragmentToml),
    ("repos/lib-b.toml", libBFragmentToml),
  ])

  # Materialize the SOURCE workspace: clone the root repo, then the members.
  result.workspaceRoot = result.scratch / "source-workspace"
  discard requireGit(q(gitBin) & " clone " & q(fileUrl(result.rootBare)) &
    " " & q(result.workspaceRoot))
  gitConfig(gitBin, result.workspaceRoot)
  for (name, origin) in [("lib-a", result.libAOrigin),
                         ("lib-b", result.libBOrigin)]:
    discard requireGit(q(gitBin) & " clone " & q(fileUrl(origin)) & " " &
      q(result.workspaceRoot / name))
    gitConfig(gitBin, result.workspaceRoot / name)
  writeWorkspaceBranch(result.workspaceRoot, project = "lib-a", branch = "main")

proc declareLibC(gitBin: string; fx: M27Fixture): string =
  ## Seed a third member's origin and declare it in the SOURCE root's working
  ## tree (project include + remote + fragment), without committing. Returns
  ## the origin's HEAD — the declared baseline. The source gets no lib-c
  ## checkout: the shape of a workspace enabled before the repo joined.
  let libCOrigin = fx.scratch / "origin-lib-c.git"
  result = seedGitOrigin(gitBin, libCOrigin, fx.scratch / "seed-lib-c")
  let projectPath = fx.workspaceRoot / "projects" / "lib-a.toml"
  writeFile(projectPath, readFile(projectPath).replace(
    "includes = [\n",
    "[[remote]]\nname = \"lib-c-origin\"\nfetch = \"" &
      fileUrl(libCOrigin) & "\"\n\nincludes = [\n  \"repos/lib-c.toml\",\n"))
  writeFile(fx.workspaceRoot / "repos" / "lib-c.toml",
    libBFragmentToml.replace("lib-b", "lib-c"))

proc invokeFork(fx: M27Fixture; branch, path: string;
                extra: seq[string] = @[]; cwd = ""): CmdResult =
  # WV-6 — the positional is the destination PATH and the branch name comes
  # from `--branch=` (the fixtures name their branches independently of the
  # directory, which is exactly what the flag is for).
  var argv = @[fx.reproBin, "branch", "--write-report", path,
               "--branch=" & branch,
               "--workspace-root=" & fx.workspaceRoot]
  for e in extra:
    argv.add(e)
  if cwd.len > 0:
    runShell(shellCommand(argv), cwd = cwd)
  else:
    runShell(shellCommand(argv))

proc readForkReport(root: string): JsonNode =
  ## The ``--write-report`` record under ``root``. A missing file fails the
  ## check and yields an EMPTY object rather than raising, so a case that reads
  ## it with ``{}`` keeps reporting its remaining assertions — the report
  ## landing in the wrong workspace is itself one of the defects under test.
  let reportPath = root / ".repro" / "build" / "reports" / "branch-report.json"
  check fileExists(reportPath)
  if fileExists(reportPath): parseFile(reportPath) else: newJObject()

proc entryByPath(report: JsonNode; path: string): JsonNode =
  for entry in report["repos"]:
    if entry["path"].getStr() == path:
      return entry
  newJNull()

proc declareUnavailableLibB(gitBin: string; fx: M27Fixture) =
  ## The incident shape: publish a root-manifest revision that declares a lib-b
  ## branch its (readable) remote does not advertise, and remove lib-b from the
  ## source. lib-b then resolves only in the TARGET, where target init cannot
  ## clone it — after the root and lib-a are already materialized, and before
  ## the branch pass has created a branch anywhere.
  writeFile(fx.workspaceRoot / "repos" / "lib-b.toml",
    libBFragmentToml.replace("mainline = \"main\"",
      "mainline = \"missing-declared\""))
  discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
    " add repos/lib-b.toml")
  discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
    " commit -m \"declare unavailable fixture branch\"")
  discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
    " push origin main")
  removeDir(fx.workspaceRoot / "lib-b")

proc invokeForkJson(fx: M27Fixture; branch, path: string): CmdSplitResult =
  ## The incident's own invocation: `--json` with no `--write-report`, run
  ## from inside the source workspace. stdout is kept apart from stderr so it
  ## parses as the JSON report.
  runShellSplit(shellCommand(@[fx.reproBin, "branch", "--json", path,
    "--branch=" & branch, "--workspace-root=" & fx.workspaceRoot]),
    cwd = fx.workspaceRoot)

proc sourceSnapshot(gitBin: string; fx: M27Fixture): seq[string] =
  ## Branch + HEAD of every source checkout, and its local branch list: what a
  ## fork must never change in the workspace it was cut from.
  for rel in [".", "lib-a"]:
    let path = fx.workspaceRoot / rel
    result.add(rel & " " & currentBranch(gitBin, path) & " " &
      headSha(gitBin, path))
    result.add(requireGit(q(gitBin) & " -C " & q(path) &
      " for-each-ref " & q("--format=%(refname)") & " refs/heads").strip())

suite "M27/WV-6 — repro branch <path> forks a new workspace":

  test "test_m27_fork_materializes_new_workspace_on_branch":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "happy")
      defer: removeDirEventually(fx.scratch)

      let srcShaA = headSha(gitBin, fx.workspaceRoot / "lib-a")
      let srcShaB = headSha(gitBin, fx.workspaceRoot / "lib-b")
      let forkPath = fx.scratch / "feature-workspace"

      let res = invokeFork(fx, "feature-x", forkPath)
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      # The new workspace exists with both members checked out ON the branch,
      # at exactly the source's committed HEADs.
      check dirExists(forkPath / ".git")
      for (name, sha) in [("lib-a", srcShaA), ("lib-b", srcShaB)]:
        check dirExists(forkPath / name / ".git")
        check currentBranch(gitBin, forkPath / name) == "feature-x"
        check headSha(gitBin, forkPath / name) == sha

      # The workspace ROOT repo is branched too (membership edits on a feature
      # branch stay on the feature branch).
      check currentBranch(gitBin, forkPath) == "feature-x"

      # Metadata in the NEW workspace records branch + feature mark.
      let recorded = readWorkspaceBranch(forkPath)
      check recorded.isSome
      check recorded.get() == "feature-x"
      check readWorkspaceFeatureStarted(forkPath)

      # The fork carries its project set AND its gate from the start: every
      # member repo and the root hold the managed pre-push dispatcher, so the
      # first push from the new workspace is gated (issue 2026-11-13). Read
      # back from disk, not from the report.
      check fileExists(forkPath / ".repro" / "workspace-state.toml")
      for repoDir in [forkPath, forkPath / "lib-a", forkPath / "lib-b"]:
        let prePush = repoDir / ".git" / "hooks" / "pre-push"
        check fileExists(prePush)
        if fileExists(prePush):
          check "reprobuild hook dispatcher" in readFile(prePush)
        check fileExists(repoDir / ".git" / "hooks" / "pre-push.repro-managed")

      # Report shape.
      let report = readForkReport(forkPath)
      check report["exitCode"].getInt() == 0
      check report["form"].getStr() == "fork"
      check report["branch"].getStr() == "feature-x"
      check report["sourceWorkspaceRoot"].getStr() == fx.workspaceRoot
      check report["workspaceRoot"].getStr() == forkPath
      check entryByPath(report, "lib-a")["outcome"].getStr() == "branched"
      check entryByPath(report, "lib-a")["baselineSource"].getStr() ==
        "source_head"
      check entryByPath(report, ".")["outcome"].getStr() == "branched"

      # The SOURCE workspace is untouched: still on main, no feature branch,
      # and its recorded metadata is unchanged.
      check currentBranch(gitBin, fx.workspaceRoot / "lib-a") == "main"
      check currentBranch(gitBin, fx.workspaceRoot / "lib-b") == "main"
      check not localBranchExists(gitBin, fx.workspaceRoot / "lib-a",
        "feature-x")
      check not localBranchExists(gitBin, fx.workspaceRoot, "feature-x")
      let srcRecorded = readWorkspaceBranch(fx.workspaceRoot)
      check srcRecorded.isSome
      check srcRecorded.get() == "main"

      # The operator is pointed at the new directory + the readiness check.
      check res.output.contains(forkPath)
      check res.output.contains("repro health")

  test "test_m27_fork_cuts_from_local_only_commit":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "localonly")
      defer: removeDirEventually(fx.scratch)

      # A commit that exists ONLY in the source checkout — never pushed, so a
      # fresh clone of the origin cannot possibly have it.
      let libA = fx.workspaceRoot / "lib-a"
      writeFile(libA / "local-only.txt", "unpublished work\n")
      discard requireGit(q(gitBin) & " -C " & q(libA) & " add local-only.txt")
      discard requireGit(q(gitBin) & " -C " & q(libA) &
        " commit -m \"local only\"")
      let localSha = headSha(gitBin, libA)

      let forkPath = fx.scratch / "feature-workspace"
      # F0.3: carrying an unpublished commit is now an EXPLICIT choice — the
      # default refuses, because a workspace forked at an unpublished HEAD
      # cannot push (see ``t_branch_unpublished_source_head.nim``). What this
      # case still asserts is unchanged and is the reason it exists: when the
      # commit IS carried, the branch point is the source HEAD and not the
      # remote tip.
      let res = invokeFork(fx, "feature-local", forkPath,
        @["--unpublished=carry"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      # The fork branched AT the unpublished commit and carries its content.
      check headSha(gitBin, forkPath / "lib-a") == localSha
      check fileExists(forkPath / "lib-a" / "local-only.txt")
      check currentBranch(gitBin, forkPath / "lib-a") == "feature-local"

  test "test_m27_fork_leaves_uncommitted_work_behind_by_default":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "dirty")
      defer: removeDirEventually(fx.scratch)

      let libA = fx.workspaceRoot / "lib-a"
      writeFile(libA / "README.md", "M27 fixture\nUNCOMMITTED EDIT\n")
      writeFile(libA / "scratch-note.txt", "untracked\n")

      let forkPath = fx.scratch / "feature-workspace"
      let res = invokeFork(fx, "feature-clean", forkPath)
      if res.code != 0:
        checkpoint("output: " & res.output)
      # A dirty source is NOT a refusal in the fork form.
      check res.code == 0

      # ...but its uncommitted work did not travel.
      check not readFile(forkPath / "lib-a" / "README.md").contains(
        "UNCOMMITTED EDIT")
      check not fileExists(forkPath / "lib-a" / "scratch-note.txt")
      # The source keeps it.
      check readFile(libA / "README.md").contains("UNCOMMITTED EDIT")
      check fileExists(libA / "scratch-note.txt")

  test "test_m27_fork_include_changes_copies_uncommitted_work":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "carry")
      defer: removeDirEventually(fx.scratch)

      let libA = fx.workspaceRoot / "lib-a"
      writeFile(libA / "README.md", "M27 fixture\nCARRIED EDIT\n")
      writeFile(libA / "new-feature.txt", "brand new file\n")

      let forkPath = fx.scratch / "feature-workspace"
      let res = invokeFork(fx, "feature-carry", forkPath,
        extra = @["--include-changes"])
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      # Tracked modification AND untracked new file both landed.
      check readFile(forkPath / "lib-a" / "README.md").contains("CARRIED EDIT")
      check fileExists(forkPath / "lib-a" / "new-feature.txt")
      check readFile(forkPath / "lib-a" / "new-feature.txt") ==
        "brand new file\n"

      # Copy, never move: the SOURCE still has its changes.
      check readFile(libA / "README.md").contains("CARRIED EDIT")
      check fileExists(libA / "new-feature.txt")

      let report = readForkReport(forkPath)
      check report["includeChanges"].getBool()
      check entryByPath(report, "lib-a")["outcome"].getStr() ==
        "branched_with_changes"
      # The clean repo is plain ``branched``.
      check entryByPath(report, "lib-b")["outcome"].getStr() == "branched"

  test "test_m27_fork_refuses_non_empty_destination":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "nonempty")
      defer: removeDirEventually(fx.scratch)

      let forkPath = fx.scratch / "occupied"
      createDir(forkPath)
      writeFile(forkPath / "keep.txt", "pre-existing\n")

      let res = invokeFork(fx, "feature-x", forkPath)
      check res.code == 2

      # Nothing was materialized into it and the existing file is intact.
      check readFile(forkPath / "keep.txt") == "pre-existing\n"
      check not dirExists(forkPath / ".git")
      check not dirExists(forkPath / "lib-a")

      # The refusal is reported against the SOURCE workspace (the destination
      # must not be conjured into existence just to hold a report).
      let report = readForkReport(fx.workspaceRoot)
      check report["exitCode"].getInt() == 2
      check report["repos"][0]["outcome"].getStr() == "destination_refused"

  test "test_m27_fork_refuses_cwd_or_ancestor_destination":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "ancestor")
      defer: removeDirEventually(fx.scratch)

      let runDir = fx.scratch / "run-here"
      createDir(runDir)

      # Destination IS the current directory → the upward-walk trap guard.
      let res = invokeFork(fx, "feature-x", runDir, cwd = runDir)
      check res.code == 2
      check not dirExists(runDir / ".repro")
      check not dirExists(runDir / "lib-a")

  test "test_m27_fork_refuses_when_branch_exists_on_remote":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "remotebranch")
      defer: removeDirEventually(fx.scratch)

      # Publish the branch on lib-a's origin: `start` means START, so the
      # command must refuse rather than silently adopt it.
      let libA = fx.workspaceRoot / "lib-a"
      discard requireGit(q(gitBin) & " -C " & q(libA) &
        " push origin main:refs/heads/feature-taken")

      let forkPath = fx.scratch / "feature-workspace"
      let res = invokeFork(fx, "feature-taken", forkPath)
      check res.code == 2
      check not dirExists(forkPath)

      let report = readForkReport(fx.workspaceRoot)
      check report["exitCode"].getInt() == 2
      let entry = entryByPath(report, "lib-a")
      check entry["outcome"].getStr() == "branch_exists_on_remote"
      # The remedy names the flag that adopts the existing branch instead.
      check entry["diagnostic"].getStr().contains("--existing-branch")

  test "test_m27_fork_rerun_is_idempotent":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "rerun")
      defer: removeDirEventually(fx.scratch)

      let forkPath = fx.scratch / "feature-workspace"
      let first = invokeFork(fx, "feature-again", forkPath)
      if first.code != 0:
        checkpoint("first: " & first.output)
      check first.code == 0
      let shaAfterFirst = headSha(gitBin, forkPath / "lib-a")

      # Re-running the identical command converges instead of colliding: the
      # branch is already at the requested SHA everywhere.
      let second = invokeFork(fx, "feature-again", forkPath)
      if second.code != 0:
        checkpoint("second: " & second.output)
      check second.code == 0
      check headSha(gitBin, forkPath / "lib-a") == shaAfterFirst
      check currentBranch(gitBin, forkPath / "lib-a") == "feature-again"

  test "test_m27_workspace_branch_alias_forks_identically":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "alias")
      defer: removeDirEventually(fx.scratch)

      let srcSha = headSha(gitBin, fx.workspaceRoot / "lib-a")
      let forkPath = fx.scratch / "feature-workspace"
      # The namespaced spelling must behave exactly like the top-level verb.
      let res = runShell(shellCommand(@[
        fx.reproBin, "workspace", "new", "--write-report", forkPath,
        "--branch=feature-alias",
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      check currentBranch(gitBin, forkPath / "lib-a") == "feature-alias"
      check headSha(gitBin, forkPath / "lib-a") == srcSha
      check currentBranch(gitBin, forkPath) == "feature-alias"
      check readForkReport(forkPath)["form"].getStr() == "fork"

  test "test_m27_include_changes_requires_the_fork_form":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "usage")
      defer: removeDirEventually(fx.scratch)

      # No <path> → the read-only show form, where there is nothing to copy
      # INTO and no destination for the other fork-only flags either.
      let res = runShell(shellCommand(@[
        fx.reproBin, "branch", "--write-report",
        "--include-changes",
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      check res.code != 0
      check res.output.contains("--include-changes")

  test "t_workspace_new_derives_branch_from_basename":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "basename")
      defer: removeDirEventually(fx.scratch)

      # WV-6 — the single positional is a PATH and the branch name comes from
      # its basename, so the directory name and the branch name stop being two
      # things to keep in sync.
      let forkPath = fx.scratch / "fix-flaky-tests"
      let res = runShell(shellCommand(@[
        fx.reproBin, "workspace", "new", "--write-report", forkPath,
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      check currentBranch(gitBin, forkPath / "lib-a") == "fix-flaky-tests"
      check currentBranch(gitBin, forkPath) == "fix-flaky-tests"

  test "t_branch_refuses_destination_inside_workspace":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "nested")
      defer: removeDirEventually(fx.scratch)

      # A bare single-segment argument names a destination INSIDE the current
      # workspace. Nesting a workspace inside a workspace is always wrong, and
      # this is the argument most likely to be typed by accident, so it fails
      # loudly and names both plausible intents.
      # Run from INSIDE the workspace, which is where an operator typing a
      # bare name actually stands. A relative destination resolves against the
      # current directory, like every other path argument.
      let res = runShell(shellCommand(@[
        fx.reproBin, "branch", "my-feature",
        "--workspace-root=" & fx.workspaceRoot,
      ]), cwd = fx.workspaceRoot)
      check res.code == 2
      check res.output.contains("repro switch -b my-feature")
      check res.output.contains("repro branch ../my-feature")
      check not dirExists(fx.workspaceRoot / "my-feature")

      # Canonical identity, not lexical spelling, defines containment. This
      # catches both a general symlink alias and macOS's /var -> /private/var
      # cwd alias while the child destination itself does not exist yet.
      when not defined(windows):
        let workspaceAlias = fx.scratch / "source-workspace-alias"
        createSymlink(fx.workspaceRoot, workspaceAlias)
        defer:
          if symlinkExists(workspaceAlias):
            removeFile(workspaceAlias)
        let aliased = runShell(shellCommand(@[
          fx.reproBin, "branch", workspaceAlias / "aliased-feature",
          "--workspace-root=" & fx.workspaceRoot,
        ]))
        check aliased.code == 2
        check aliased.output.contains("inside the current workspace")
        check not dirExists(fx.workspaceRoot / "aliased-feature")

      # Refuse the inverse overlap too. Running outside the source workspace
      # proves this is source/destination safety, not merely the cwd guard in
      # the materializer or the later generic non-empty collision check.
      let enclosing = runShell(shellCommand(@[
        fx.reproBin, "branch", fx.scratch,
        "--branch=parent-destination",
        "--workspace-root=" & fx.workspaceRoot,
      ]), cwd = repoRoot())
      check enclosing.code == 2
      check enclosing.output.contains("contains the current workspace")
      check currentBranch(gitBin, fx.workspaceRoot) == "main"
      check not localBranchExists(gitBin, fx.workspaceRoot,
        "parent-destination")

  test "t_workspace_new_existing_branch_checks_out":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "adopt")
      defer: removeDirEventually(fx.scratch)

      # Publish a branch on every member repo's origin — somebody else's
      # feature, which `--existing-branch` adopts into a second directory
      # instead of refusing as a collision.
      for name in ["lib-a", "lib-b"]:
        let src = fx.workspaceRoot / name
        discard requireGit(q(gitBin) & " -C " & q(src) &
          " checkout -b review-me")
        discard requireGit(q(gitBin) & " -C " & q(src) &
          " push -u origin review-me")
        discard requireGit(q(gitBin) & " -C " & q(src) & " checkout main")

      let forkPath = fx.scratch / "review-me"
      let res = runShell(shellCommand(@[
        fx.reproBin, "branch", "--write-report", forkPath, "--existing-branch",
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0
      check currentBranch(gitBin, forkPath / "lib-a") == "review-me"
      check currentBranch(gitBin, forkPath / "lib-b") == "review-me"
      # The adopted fork is a workspace like any other: it carries the state
      # file, or `hooks ensure --vcs` and the pre-push gate treat it as a
      # single repo (issue 2026-11-13).
      check fileExists(forkPath / ".repro" / "workspace-state.toml")

      # The mirror-image refusal: a branch that exists nowhere cannot be
      # adopted, so neither flag can silently do the other's job.
      let missing = runShell(shellCommand(@[
        fx.reproBin, "branch", "--write-report",
        fx.scratch / "never-existed", "--existing-branch",
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      check missing.code == 2
      check missing.output.contains("--existing-branch")

  test "t_workspace_new_requires_a_destination_path":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "needspath")
      defer: removeDirEventually(fx.scratch)

      # `new` exists to PRODUCE a workspace. The no-argument show form belongs
      # to `repro branch` alone — a `new` that quietly answered a question
      # instead of creating anything is the surprise the verb split removes.
      let res = runShell(shellCommand(@[
        fx.reproBin, "workspace", "new",
        "--workspace-root=" & fx.workspaceRoot,
      ]))
      check res.code != 0
      check res.output.contains("requires the destination <path>")
      # ...and the diagnostic names the verb the operator actually typed.
      check res.output.contains("repro workspace new ../my-feature")
      check res.output.contains("repro branch")

  test "t_branch_fork_materializes_repo_missing_from_source":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip()
    else:
      let fx = setupFixture(gitBin, "missing-source")
      defer: removeDirEventually(fx.scratch)

      let declaredBaseline = headSha(gitBin, fx.workspaceRoot / "lib-b")
      removeDir(fx.workspaceRoot / "lib-b")
      check not dirExists(fx.workspaceRoot / "lib-b")

      let forkPath = fx.scratch / "missing-source-fork"
      let res = invokeFork(fx, "feature-from-declaration", forkPath)
      if res.code != 0:
        checkpoint("output: " & res.output)
      check res.code == 0

      # Target init materialized lib-b under its declared main checkout rule,
      # and the feature branch was cut at that exact observed target HEAD.
      check dirExists(forkPath / "lib-b" / ".git")
      check currentBranch(gitBin, forkPath / "lib-b") ==
        "feature-from-declaration"
      check headSha(gitBin, forkPath / "lib-b") == declaredBaseline

      # The source is an input, never a repair target.
      check not dirExists(fx.workspaceRoot / "lib-b")

      let report = readForkReport(forkPath)
      let missingEntry = entryByPath(report, "lib-b")
      check missingEntry["outcome"].getStr() ==
        "branched_from_declared_baseline"
      check missingEntry["baselineSource"].getStr() == "declared_checkout"
      check missingEntry["headSha"].getStr() == declaredBaseline
      check entryByPath(report, "lib-a")["baselineSource"].getStr() ==
        "source_head"

  test "t_branch_fork_rejects_invalid_declared_baseline":
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "invalid-declared-baseline")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)

      let forkPath = fx.scratch / "invalid-declared-fork"
      let res = invokeFork(fx, "feature-no-fallback", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 1

      # A fallback to the remote's default `main` would leave a valid checkout
      # and proceed to cut `feature-no-fallback`, exiting 0. The source stays
      # absent: it is an input, never a repair target.
      check not dirExists(fx.workspaceRoot / "lib-b")

      # Target init materialized the root and lib-a before lib-b failed, but
      # no branch was created anywhere, so the run removed what it made. The
      # summary says exactly that: neither "nothing had been created" (the
      # pre-flight refusal wording, false here) nor "left in place; re-run"
      # (false once the tree is gone).
      check not dirExists(forkPath)
      check res.output.contains("no branch 'feature-no-fallback' was created")
      check res.output.contains(forkPath & " was removed")
      check not res.output.contains("workspace branch: ABORTED")
      check not res.output.contains("nothing had been created")
      check not res.output.contains("left in place")

      # The report was written to the SOURCE workspace, not the destination.
      let report = readForkReport(fx.workspaceRoot)
      check report{"exitCode"}.getInt() == 1
      let repos = report{"repos"}.getElems()
      check repos.len == 1
      if repos.len == 1:
        check repos[0]{"outcome"}.getStr() == "clone_failed"
      check report{"destination"}.getStr() == forkPath
      check report{"destinationState"}.getStr() == "removed"
      check not report.hasKey("destinationRemedy")

  test "t_branch_fork_json_abort_leaves_no_destination":
    # The incident: `repro branch --json <dest>` aborted with no branch created
    # and left a root clone at <dest>, carrying the run's failure report and
    # prompt cache. Driven exactly as the incident was: `--json`, no
    # `--write-report`, run from inside the source workspace.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "json-abort")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)
      let before = sourceSnapshot(gitBin, fx)

      let forkPath = fx.scratch / "manager"
      let res = invokeForkJson(fx, "agent-upgrades", forkPath)
      checkpoint("stdout: " & res.stdout & "\nstderr: " & res.stderr)
      check res.code == 1
      check not dirExists(forkPath)
      check not fileExists(forkPath)

      let doc = parseJson(res.stdout)
      check doc{"form"}.getStr() == "fork"
      check doc{"exitCode"}.getInt() == 1
      check doc{"destination"}.getStr() == forkPath
      check doc{"destinationState"}.getStr() == "removed"
      check not doc.hasKey("destinationRemedy")
      for entry in doc{"repos"}.getElems():
        check not entry["outcome"].getStr().startsWith("branched")

      # The failure report is the operator's only post-mortem; it lands where
      # the command was run.
      let failurePath = fx.workspaceRoot / ".repro" / "build" / "reports" /
        "branch-failure-report.json"
      check fileExists(failurePath)
      if fileExists(failurePath):
        let failure = parseFile(failurePath)
        check failure{"exitCode"}.getInt() == 1
        check failure{"report", "destinationState"}.getStr() == "removed"

      # Apart from that report the source is untouched: no new branch, no
      # moved HEAD, lib-b still absent.
      check sourceSnapshot(gitBin, fx) == before
      check not localBranchExists(gitBin, fx.workspaceRoot, "agent-upgrades")
      check not localBranchExists(gitBin, fx.workspaceRoot / "lib-a",
        "agent-upgrades")
      check not dirExists(fx.workspaceRoot / "lib-b")

  test "t_branch_fork_abort_removes_parent_directories_it_created":
    # `git clone` creates missing parents of its destination, so the run owns
    # those too: removing only the leaf would leave `scratch/a/b` behind.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "abort-parents")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)

      let forkPath = fx.scratch / "a" / "b" / "fork"
      check not dirExists(fx.scratch / "a")
      let res = invokeFork(fx, "feature-parents", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 1
      check not dirExists(fx.scratch / "a")
      # The scratch directory that already existed is not the run's to remove.
      check dirExists(fx.scratch)
      check dirExists(fx.workspaceRoot / ".git")
      let report = readForkReport(fx.workspaceRoot)
      check report{"destinationState"}.getStr() == "removed"

  test "t_branch_fork_abort_empties_a_pre_existing_empty_destination":
    # An empty directory the operator made is theirs: the run removes what it
    # put inside and keeps the directory itself.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "abort-empty-dest")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)

      let forkPath = fx.scratch / "prepared"
      createDir(forkPath)
      let res = invokeFork(fx, "feature-empty", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 1
      check dirExists(forkPath)
      var leftovers: seq[string]
      if dirExists(forkPath):
        for kind, path in walkDir(forkPath):
          leftovers.add(path)
      check leftovers.len == 0
      let report = readForkReport(fx.workspaceRoot)
      check report{"destinationState"}.getStr() == "removed"
      check report{"destination"}.getStr() == forkPath

  test "t_branch_fork_abort_rerun_finds_no_leftover":
    # Before the fix the first run's leftover made the second run a "resume":
    # it was taken for a fork under way and the second report was written into
    # it. Now each run starts from the same empty destination and fails the
    # same way, writing nothing there.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "abort-rerun")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)

      let forkPath = fx.scratch / "rerun-fork"
      var outcomes: seq[string]
      for attempt in 1 .. 2:
        let res = invokeForkJson(fx, "feature-rerun", forkPath)
        checkpoint("attempt " & $attempt & " stdout: " & res.stdout &
          "\nstderr: " & res.stderr)
        check res.code == 1
        check not dirExists(forkPath)
        let doc = parseJson(res.stdout)
        check doc{"destinationState"}.getStr() == "removed"
        var line = ""
        for entry in doc{"repos"}.getElems():
          line.add(entry["path"].getStr() & "=" & entry["outcome"].getStr() &
            ";")
        outcomes.add(line)
      check outcomes.len == 2
      if outcomes.len == 2:
        check outcomes[0] == outcomes[1]
      check not dirExists(forkPath / ".repro")

  test "t_branch_fork_abort_keeps_a_pre_existing_partial_fork":
    # A destination that already held a fork of this workspace when the run
    # started is the resumable case: it was not made by this run, so it is
    # never removed. The report names it and says how to remove it, and goes
    # to the SOURCE workspace rather than into the kept tree.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "abort-keep-partial")
      defer: removeDirEventually(fx.scratch)
      declareUnavailableLibB(gitBin, fx)

      let forkPath = fx.scratch / "partial-fork"
      discard requireGit(q(gitBin) & " clone " & q(fileUrl(fx.rootBare)) &
        " " & q(forkPath))
      let rootShaBefore = headSha(gitBin, forkPath)

      let res = invokeFork(fx, "feature-keep", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 1
      check dirExists(forkPath / ".git")
      check headSha(gitBin, forkPath) == rootShaBefore
      check res.output.contains(forkPath)
      check res.output.contains("rm -rf")
      check res.output.contains("re-run the same command")

      check not fileExists(forkPath / ".repro" / "build" / "reports" /
        "branch-report.json")
      check not fileExists(forkPath / ".repro" / "build" / "reports" /
        "branch-failure-report.json")
      check fileExists(fx.workspaceRoot / ".repro" / "build" / "reports" /
        "branch-failure-report.json")
      let report = readForkReport(fx.workspaceRoot)
      check report{"exitCode"}.getInt() == 1
      check report{"destination"}.getStr() == forkPath
      check report{"destinationState"}.getStr() == "kept"
      check report{"destinationRemedy"}.getStr() == "rm -rf " & forkPath

  test "t_branch_fork_abort_never_removes_what_its_root_clone_did_not_make":
    # Whether the destination is the run's cannot be decided from a look at
    # the path before the clone alone. `missing/../occupied` does not resolve
    # while `missing` is absent, so it looks free; `git clone` then creates
    # `missing`, finds `occupied` (the operator's, with content) and refuses.
    # A run that removed "the destination it created" at that point would
    # delete the operator's directory. Only a root clone that succeeded makes
    # the tree the run's.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "abort-unresolved-dest")
      defer: removeDirEventually(fx.scratch)

      let occupied = fx.scratch / "occupied"
      createDir(occupied)
      writeFile(occupied / "precious.txt", "operator content\n")
      # Spelled out rather than joined with `/`, which would normalize the
      # `..` away and hand the run the plain, occupied path (a refusal).
      let forkPath = fx.scratch & DirSep & "missing" & DirSep & ".." &
        DirSep & "occupied"
      check not dirExists(fx.scratch / "missing")
      check not dirExists(forkPath)

      let res = invokeFork(fx, "feature-unresolved", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 1
      check fileExists(occupied / "precious.txt")
      if fileExists(occupied / "precious.txt"):
        check readFile(occupied / "precious.txt") == "operator content\n"

      let report = readForkReport(fx.workspaceRoot)
      check report{"exitCode"}.getInt() == 1
      let repos = report{"repos"}.getElems()
      check repos.len == 1
      if repos.len == 1:
        check repos[0]{"outcome"}.getStr() == "root_clone_failed"
      # The run did not make what is there and was not resuming it, so it
      # neither claims to have removed it nor offers an `rm -rf` for it.
      check report{"destinationState"}.getStr() == ""
      check not report.hasKey("destinationRemedy")
      check not res.output.contains("rm -rf")

  test "t_branch_fork_materializes_member_only_the_source_root_head_declares":
    # The source root is on a branch that is not its origin's default
    # (agent-harbor's root is on `agents`, its `origin/HEAD` is `dev`), and a
    # member joined the project on that branch after the source was enabled,
    # so the source has no checkout of it. The
    # fork must materialize the member from the manifests at the source
    # root's HEAD, which is where it cuts the root's branch, not from those at
    # `origin/HEAD`, which do not declare it.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "member-on-root-branch")
      defer: removeDirEventually(fx.scratch)

      let declaredBaseline = declareLibC(gitBin, fx)
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " checkout -q -b agents")
      # Only the manifests: the member checkouts inside the root are not part
      # of it.
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " add projects repos")
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " commit -q -m \"lib-c joins the project\"")
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " push -q -u origin agents")
      let sourceRootHead = headSha(gitBin, fx.workspaceRoot)
      # The precondition the incident had: origin/HEAD does not declare lib-c.
      let defaultProject = requireGit(q(gitBin) & " -C " & q(fx.rootBare) &
        " show HEAD:projects/lib-a.toml")
      check "lib-c" notin defaultProject
      check not dirExists(fx.workspaceRoot / "lib-c")

      let forkPath = fx.scratch / "member-on-root-branch-fork"
      let res = invokeFork(fx, "feature-new-member", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 0
      check not res.output.contains("probe_failed")

      check dirExists(forkPath / "lib-c" / ".git")
      check currentBranch(gitBin, forkPath / "lib-c") == "feature-new-member"
      check headSha(gitBin, forkPath / "lib-c") == declaredBaseline
      check currentBranch(gitBin, forkPath) == "feature-new-member"
      check headSha(gitBin, forkPath) == sourceRootHead
      # The source is an input, never a repair target.
      check not dirExists(fx.workspaceRoot / "lib-c")
      check currentBranch(gitBin, fx.workspaceRoot) == "agents"

      let report = readForkReport(forkPath)
      let entry = entryByPath(report, "lib-c")
      check entry{"outcome"}.getStr() == "branched_from_declared_baseline"
      check entry{"baselineSource"}.getStr() == "declared_checkout"
      check entry{"headSha"}.getStr() == declaredBaseline

  test "t_branch_fork_skips_a_source_member_its_committed_manifests_omit":
    # The membership names lib-c only through an UNCOMMITTED edit of the
    # source root, and the source has no lib-c checkout. The new workspace is
    # cut from the root's committed HEAD, whose manifests do not declare
    # lib-c, so nothing can materialize it: the fork skips it and says why,
    # naming `repro ws enable`. It never probes a checkout that does not
    # exist (`git rev-parse` in a missing directory) and never asks for a
    # re-run that would fail the same way.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "member-uncommitted")
      defer: removeDirEventually(fx.scratch)

      discard declareLibC(gitBin, fx)
      let sourceRootHead = headSha(gitBin, fx.workspaceRoot)

      let forkPath = fx.scratch / "member-uncommitted-fork"
      let res = invokeFork(fx, "feature-skip-member", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 0
      check not res.output.contains("probe_failed")
      check not res.output.contains("cannot change to")
      check not res.output.contains("re-run")

      check not dirExists(forkPath / "lib-c")
      check not dirExists(fx.workspaceRoot / "lib-c")
      check currentBranch(gitBin, forkPath) == "feature-skip-member"
      check headSha(gitBin, forkPath) == sourceRootHead
      for name in ["lib-a", "lib-b"]:
        check currentBranch(gitBin, forkPath / name) == "feature-skip-member"

      let report = readForkReport(forkPath)
      check report{"exitCode"}.getInt() == 0
      let entry = entryByPath(report, "lib-c")
      check entry{"outcome"}.getStr() == "not_materialized"
      let diagnostic = entry{"diagnostic"}.getStr()
      check diagnostic.contains("no checkout in the source workspace")
      check diagnostic.contains(sourceRootHead[0 ..< 8])
      check diagnostic.contains("repro ws enable lib-a")
      check res.output.contains("1 not materialized")

  test "t_branch_fork_materializes_member_a_local_only_root_commit_declares":
    # Case 23 with the membership commit never pushed: the source root's HEAD
    # is on no branch of its origin, so the new root, cloned from that origin,
    # has to fetch the commit from the source root before it can read the
    # manifests there.
    let gitBin = findExe("git")
    if gitBin.len == 0:
      skip("git is not on PATH")
    else:
      let fx = setupFixture(gitBin, "member-local-root-commit")
      defer: removeDirEventually(fx.scratch)

      let declaredBaseline = declareLibC(gitBin, fx)
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " add projects repos")
      discard requireGit(q(gitBin) & " -C " & q(fx.workspaceRoot) &
        " commit -q -m \"lib-c joins the project\"")
      let sourceRootHead = headSha(gitBin, fx.workspaceRoot)
      # The precondition: origin has no such commit.
      let onOrigin = execCmdEx(q(gitBin) & " -C " & q(fx.rootBare) &
        " cat-file -e " & sourceRootHead & "^{commit}")
      check onOrigin.exitCode != 0

      let forkPath = fx.scratch / "member-local-root-commit-fork"
      let res = invokeFork(fx, "feature-local-root", forkPath)
      checkpoint("output: " & res.output)
      check res.code == 0
      check not res.output.contains("root_checkout_failed")
      check not res.output.contains("probe_failed")

      check currentBranch(gitBin, forkPath) == "feature-local-root"
      check headSha(gitBin, forkPath) == sourceRootHead
      check dirExists(forkPath / "lib-c" / ".git")
      check currentBranch(gitBin, forkPath / "lib-c") == "feature-local-root"
      check headSha(gitBin, forkPath / "lib-c") == declaredBaseline
      check not dirExists(fx.workspaceRoot / "lib-c")
