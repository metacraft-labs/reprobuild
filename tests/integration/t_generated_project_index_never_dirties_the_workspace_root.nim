## Writing the generated project index (`workspace-projects.md`) never leaves
## the workspace root's checkout dirty, so it can never make the pre-push gate
## refuse a push as dirty.
##
## The defect this guards: a product repository that commits `repro.lock` is
## its own workspace (manifest-optional, MO-2), so its checkout IS the
## workspace root. Every verb that regenerates the index writes it there:
## `repro sync`, which is the remedy the pre-push gate itself prints for a
## missing sibling, among them. The org root repo's tracked `.gitignore` names
## the file, but a product repo's has no reason to, so the index landed
## untracked and unignored. The gate then refused the push with
## `.: dirty ... [working tree has uncommitted changes]`, and every retry the
## same way, because nothing ever removed the file.
##
## The rule: the index is a generated, never-committed file, so writing it
## must never give `git status` anything to report. Before the index is
## written, `/workspace-projects.md` is added to the managed block in the
## root's `.git/info/exclude`; a root that TRACKS the file is not rewritten,
## and the writer names the `git rm --cached` remedy instead.
##
## Asserted, on a real git repository through the real `repro`:
##   1. MO-2 root, index absent: after `repro sync` the index exists (it is
##      still generated), `git status --porcelain` is empty (PRIMARY), git
##      reports the file ignored by `.git/info/exclude`, and
##      `repro check --mode=pre-push` passes without reporting the root dirty.
##   2. A root that tracks the index: `repro sync` leaves the committed bytes
##      alone, the tree stays clean, and stderr names the remedy.
##
## Falsifiability: drop the `ensureRootFileIgnored` call in
## `prepareGeneratedIndexDestination` (or the call to that proc) and case 1
## fails on the empty-status assertion with
## `?? workspace-projects.md`, then on the gate's `dirty` refusal. Drop the
## tracked-copy refusal and case 2 fails on the unchanged-bytes and
## clean-tree assertions.
##
## Hermetic: a temporary directory with a local bare remote; no network, no
## mocks. `git` missing is a hard failure, not a skip: a skip here would read
## as a pass.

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
  ## with HEAD published on `origin`, and a clean tree.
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

proc requireGit(): string =
  ## `git` on PATH, or a hard failure: a skip here would read as a pass.
  result = findExe("git")
  doAssert result.len > 0, "git must be on PATH for this suite"

suite "the generated project index never dirties the workspace root":
  test "an MO-2 root gets the index ignored, and the gate does not refuse it as dirty":
    let gitBin = requireGit()
    let scratch = createTempDir("repro-index-mo2-", "")
    defer: removeDir(scratch)
    let repo = publishedCommittedLockRepo(gitBin, scratch, "product")
    check not fileExists(repo / "workspace-projects.md")
    check git(gitBin, repo, "status --porcelain").output.strip() == ""

    # The verb the gate prints as the remedy for a missing sibling. Its own
    # verdict is not under test; the file it leaves behind is.
    discard run(q(reproBinary()) & " sync", workingDir = repo)

    check fileExists(repo / "workspace-projects.md")
    # PRIMARY: the regeneration left nothing for a dirty-tree check to see.
    let status = git(gitBin, repo, "status --porcelain")
    check status.code == 0
    check status.output.strip() == ""
    let ignored = git(gitBin, repo, "check-ignore -v workspace-projects.md")
    check ignored.code == 0
    check "info/exclude" in ignored.output

    let gate = run(q(reproBinary()) & " check --mode=pre-push --workspace-root=" &
      q(repo))
    # The gate's clean-tree refusal reads `<repo>: dirty — commit or stash`;
    # match that, not the bare word, which a scratch path could contain.
    check ": dirty —" notin gate.output
    check gate.code == 0
    if gate.code != 0 or ": dirty —" in gate.output:
      echo gate.output

  test "a root that tracks the index is not rewritten, and is told the remedy":
    let gitBin = requireGit()
    let scratch = createTempDir("repro-index-tracked-", "")
    defer: removeDir(scratch)
    let repo = publishedCommittedLockRepo(gitBin, scratch, "tracking")
    const committed = "a committed copy of the generated index\n"
    writeFile(repo / "workspace-projects.md", committed)
    mustGit(gitBin, repo, "add workspace-projects.md")
    mustGit(gitBin, repo, "commit -q -m track-the-index")
    mustGit(gitBin, repo, "push -q origin main")

    let sync = run(q(reproBinary()) & " sync", workingDir = repo)

    check readFile(repo / "workspace-projects.md") == committed
    check git(gitBin, repo, "status --porcelain").output.strip() == ""
    check "rm --cached workspace-projects.md" in sync.output
    if "rm --cached workspace-projects.md" notin sync.output:
      echo sync.output
