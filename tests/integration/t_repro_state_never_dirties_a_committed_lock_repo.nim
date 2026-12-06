## Reprobuild's own state under `<root>/.repro/` never leaves a committed-lock
## repository's checkout dirty, so it can never make the pre-push gate refuse
## a push as dirty.
##
## The defect this guards: a repository that commits `repro.lock` and nothing
## else of a workspace is its own workspace root (manifest-optional, MO-2). In
## a fresh one, after `repro hooks ensure --vcs .`, the first `git commit` ran
## the managed `post-commit` hook, which filed its report under
## `.repro/build/reports/post-commit-lock.log`. The repository's `.gitignore`
## has no reason to name `.repro/`, and the managed block in
## `.git/info/exclude` that lists it is written only by the workspace verbs,
## none of which had run. So `git status` showed `?? .repro/`, and `git push`
## ran the gate, which refused `.: dirty — commit or stash changes in .`.
## Every retry failed the same way, because every commit filed the report
## again.
##
## The rule: whatever files reprobuild state under `<root>/.repro/` first
## makes sure it is ignored there (`/.repro/` added to the managed block), and
## the gate and `repro sync` settle that ignore before they judge the root's
## cleanliness, so a checkout an older build already dirtied is not wedged.
##
## Asserted, on a real git repository with a real bare remote, through the
## real `repro` and real git hooks:
##   1. The issue's sequence: `hooks ensure --vcs .`, `git commit` (the hook
##      files its report), then `git status --porcelain` is empty (PRIMARY),
##      the report exists and git reports it ignored by `.git/info/exclude`,
##      and `git push` (which runs the gate through the managed `pre-push`
##      hook) succeeds and lands the commit on the remote.
##   2. A checkout an older build already dirtied (an untracked
##      `.repro/build/reports/` log and no managed block):
##      `repro check --mode=pre-push` passes without reporting the root dirty
##      and leaves `git status` empty.
##   3. The same field state under `repro sync`: the root is not classified
##      `case=dirty`.
##
## Falsifiability: drop the `ensureReproStateIgnoredBestEffort` call in
## `commitHookReportDir` and case 1 fails on the empty-status assertion with
## `?? .repro/`, then on the push. Drop the call in `executeCheckPrePush` and
## case 2 fails with the gate's `dirty` refusal; drop the one in
## `executeWorkspaceSync` and case 3 fails with `case=dirty`.
##
## Hermetic: a temporary directory with local bare remotes; no network, no
## mocks. `git` missing is a hard failure, not a skip: a skip would read as a
## pass.

import std/[os, osproc, strutils, tempfiles, unittest]

import repro_test_support

proc reproBinary(): string =
  requireBinary(currentSourcePath().parentDir.parentDir.parentDir / "build" /
    "bin" / addFileExt("repro", ExeExt), "reprobuild.apps.repro")

proc q(value: string): string = quoteShell(value)

proc run(command: string; workingDir = ""): tuple[code: int; output: string] =
  let res = execCmdEx(command, workingDir = workingDir)
  (code: res.exitCode, output: res.output)

proc git(gitBin, repo, rest: string): tuple[code: int; output: string] =
  run(q(gitBin) & " -C " & q(repo) & " " & rest)

proc mustGit(gitBin, repo, rest: string) =
  let res = git(gitBin, repo, rest)
  doAssert res.code == 0, "git " & rest & " failed:\n" & res.output

const solverInputs = """
package app
versions: 0.1.0
depends: nim >=2.2.0 <3.0.0

package nim
versions: 2.2.0
"""
  ## The smallest recipe `repro lock refresh` turns into a committed
  ## `repro.lock`, the MO-2 marker that makes the repo its own workspace.

proc publishedCommittedLockRepo(gitBin, scratch, name: string): string =
  ## A repository that is its own workspace root (it commits `repro.lock`),
  ## with HEAD published on `origin`, a clean tree, and no `.repro/` and no
  ## managed `info/exclude` block yet: no workspace verb has run in it.
  let remote = scratch / (name & "-remote.git")
  mustGit(gitBin, "", "init -q --bare " & q(remote))
  result = scratch / name
  mustGit(gitBin, "", "init -q -b main " & q(result))
  mustGit(gitBin, result, "config user.email t@example.invalid")
  mustGit(gitBin, result, "config user.name Tester")
  writeFile(result / "README.md", "fixture\n")
  mustGit(gitBin, result, "add README.md")
  mustGit(gitBin, result, "commit -q -m seed")
  writeFile(result / "repro.solver", solverInputs)
  let lock = run(q(reproBinary()) & " lock refresh " & q(result))
  doAssert lock.code == 0, "repro lock refresh failed:\n" & lock.output
  doAssert fileExists(result / "repro.lock")
  mustGit(gitBin, result, "add repro.solver repro.lock")
  mustGit(gitBin, result, "commit -q -m lock")
  mustGit(gitBin, result, "remote add origin " & q(remote))
  mustGit(gitBin, result, "push -q -u origin main")
  doAssert not dirExists(result / ".repro"),
    "fixture precondition: nothing has filed state yet"

proc dirtyByAnOlderBuild(gitBin, repo: string) =
  ## The field state: an untracked report under `.repro/` and no managed
  ## block naming it, exactly what an engine without the fix left behind.
  createDir(repo / ".repro" / "build" / "reports")
  writeFile(repo / ".repro" / "build" / "reports" / "post-commit-lock.log",
    "no-lock-failed: left by an older build\n")
  let status = git(gitBin, repo, "status --porcelain")
  doAssert status.output.strip() == "?? .repro/",
    "fixture precondition: the field state is dirty:\n" & status.output

proc requireGit(): string =
  ## `git` on PATH, or a hard failure: a skip here would read as a pass.
  result = findExe("git")
  doAssert result.len > 0, "git must be on PATH for this suite"

suite "reprobuild state never dirties a committed-lock repository":
  test "the managed hooks' report is ignored, and the push the gate checks goes through":
    let gitBin = requireGit()
    let scratch = createTempDir("repro-state-hooks-", "")
    defer: removeDir(scratch)
    let repo = publishedCommittedLockRepo(gitBin, scratch, "product")
    let ensure = run(q(reproBinary()) & " hooks ensure --vcs .",
      workingDir = repo)
    check ensure.code == 0
    if ensure.code != 0: echo ensure.output

    writeFile(repo / "README.md", "fixture\nsecond line\n")
    let commit = git(gitBin, repo, "commit -q -a -m second")
    check commit.code == 0
    # The hook really ran and really filed its report (the precondition of
    # the defect), so an empty status below is not an absent writer.
    let log = repo / ".repro" / "build" / "reports" / "post-commit-lock.log"
    check fileExists(log)
    if not fileExists(log): echo commit.output

    # PRIMARY: the report left nothing for a dirty-tree check to see.
    let status = git(gitBin, repo, "status --porcelain")
    check status.code == 0
    check status.output.strip() == ""
    let ignored = git(gitBin, repo,
      "check-ignore -v .repro/build/reports/post-commit-lock.log")
    check ignored.code == 0
    check "info/exclude" in ignored.output

    # The push runs the gate through the managed pre-push hook.
    let push = git(gitBin, repo, "push origin main")
    # The gate's clean-tree refusal reads `<repo>: dirty — commit or stash`;
    # match that, not the bare word, which a scratch path could contain.
    check ": dirty —" notin push.output
    check push.code == 0
    if push.code != 0 or ": dirty —" in push.output: echo push.output
    let local = git(gitBin, repo, "rev-parse HEAD").output.strip()
    let remote = git(gitBin, repo, "rev-parse origin/main").output.strip()
    check local.len > 0
    check remote == local

  test "the gate settles the ignore for a checkout an older build dirtied":
    let gitBin = requireGit()
    let scratch = createTempDir("repro-state-gate-", "")
    defer: removeDir(scratch)
    let repo = publishedCommittedLockRepo(gitBin, scratch, "dirtied")
    dirtyByAnOlderBuild(gitBin, repo)

    let gate = run(q(reproBinary()) & " check --mode=pre-push --workspace-root=" &
      q(repo))
    check ": dirty —" notin gate.output
    check gate.code == 0
    if gate.code != 0 or ": dirty —" in gate.output: echo gate.output
    check git(gitBin, repo, "status --porcelain").output.strip() == ""

  test "sync does not classify the root dirty over reprobuild's own state":
    let gitBin = requireGit()
    let scratch = createTempDir("repro-state-sync-", "")
    defer: removeDir(scratch)
    let repo = publishedCommittedLockRepo(gitBin, scratch, "syncing")
    dirtyByAnOlderBuild(gitBin, repo)

    # Its overall verdict is not under test; how it classified the root is.
    let sync = run(q(reproBinary()) & " sync", workingDir = repo)
    # Sync really reached the classification of the root; without this the
    # next assertion would also pass for a sync that stopped before it.
    check "workspace sync: . case=" in sync.output
    check "case=dirty" notin sync.output
    if "case=dirty" in sync.output: echo sync.output
    check git(gitBin, repo, "status --porcelain").output.strip() == ""
