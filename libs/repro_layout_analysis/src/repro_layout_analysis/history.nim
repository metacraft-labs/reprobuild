## repro_layout_analysis/history — what git says about a repository's past.
##
## ``spec/Build-Layout-Analysis-And-Search.md`` § History: "Git history is the
## most complete record of the past: every commit's changed files are known
## for as far back as the repository goes." T5 (churn) and T6 (replay) read
## it through this module, and every envelope's ``measured_against`` and
## ``scope.repo`` come from here.
##
## Commits are read along the FIRST-PARENT chain, newest first, and a merge
## commit's files are its change against its first parent
## (``--diff-merges=first-parent``): that is what the mainline build saw
## change when the merge landed. Renames are reported under the new path
## (``--no-renames`` would split them into a delete and an add, which is also
## what a build sees, so that is what is used).

import std/[os, osproc, strutils]

import repro_core/[ambient_execution, process_streams]

import ./envelope

type
  CommitChange* = object
    sha*: string
    date*: string
      ## Committer date, ISO 8601 strict (``%cI``).
    files*: seq[string]
      ## Repo-relative, forward slashes, as git prints them.

  GitError* = object of CatchableError

proc runGit*(repoRoot: string; args: openArray[string]): string =
  ## ``git -C <repoRoot> <args>``; raises ``GitError`` naming the command and
  ## its stderr on a non-zero exit. No shell is involved.
  var argv = @["-C", repoRoot]
  for a in args: argv.add a
  # The user's own git, outside any build action: the layout tools read the
  # repository's history for an analysis, and no action's identity or output
  # depends on which git answers (docs/ambient-execution-linter.md, "When a
  # hatch is the right answer").
  let p = uncontrolledStartProcess("git", args = argv,
    options = {poUsePath})
  result = drainStream(p.outputStream)
  let err = drainStream(p.errorStream)
  let code = p.waitForExit()
  p.close()
  if code != 0:
    raise newException(GitError, "git " & argv.join(" ") & " failed (exit " &
      $code & "): " & err.strip())

proc isGitCheckout*(repoRoot: string): bool =
  try:
    runGit(repoRoot, ["rev-parse", "--is-inside-work-tree"]).strip() == "true"
  except GitError, OSError:
    false

proc gitTopLevel*(repoRoot: string): string =
  runGit(repoRoot, ["rev-parse", "--show-toplevel"]).strip()

proc measuredAgainst*(repoRoot: string): MeasuredAgainst =
  ## The checked-out commit and whether the tree differs from it (tracked
  ## files only: an untracked build directory is not a different tree).
  result.commit = runGit(repoRoot, ["rev-parse", "HEAD"]).strip()
  result.dirty = runGit(repoRoot,
    ["status", "--porcelain", "--untracked-files=no"]).strip().len > 0

proc repoName*(repoRoot: string): string =
  extractFilename(gitTopLevel(repoRoot).replace('\\', '/').strip(
    leading = false, chars = {'/'}))

proc parseHistory*(log: string): seq[CommitChange] =
  ## Parse ``git log --format=@@%H%x09%cI --name-only`` output.
  var cur = -1
  for raw in log.splitLines:
    let line = raw.strip(leading = false)
    if line.startsWith("@@"):
      let tab = line.find('\t')
      var c = CommitChange()
      if tab > 0:
        c.sha = line[2 ..< tab]
        c.date = line[tab + 1 .. ^1]
      else:
        c.sha = line[2 .. ^1]
      result.add c
      cur = result.high
    elif line.len > 0 and cur >= 0:
      if line notin result[cur].files:
        result[cur].files.add line.replace('\\', '/')

proc readHistory*(repoRoot: string; commits: int;
                  revision = "HEAD"): seq[CommitChange] =
  ## The last ``commits`` first-parent commits up to ``revision``, newest
  ## first, each with the files it changed. Fewer when the history is
  ## shorter.
  if commits <= 0: return
  parseHistory(runGit(repoRoot, ["log", "-n" & $commits, "--first-parent",
    "--diff-merges=first-parent", "--no-renames", "--name-only",
    "--format=@@%H%x09%cI", revision]))

proc windowOf*(history: openArray[CommitChange]): HistoryWindow =
  ## The envelope's ``window`` for ``history`` (newest first): dates are the
  ## day part of the oldest and newest commit dates.
  if history.len == 0: return
  result.commits = history.len
  result.toDate = history[0].date[0 ..< min(10, history[0].date.len)]
  result.fromDate = history[^1].date[0 ..< min(10, history[^1].date.len)]

proc trackedFiles*(repoRoot: string; pathspecs: openArray[string] = []):
    seq[string] =
  ## ``git ls-files`` (repo-relative, forward slashes), optionally limited to
  ## ``pathspecs``.
  var args = @["ls-files", "-z"]
  if pathspecs.len > 0:
    args.add "--"
    for p in pathspecs: args.add p
  for f in runGit(repoRoot, args).split('\0'):
    if f.len > 0: result.add f.replace('\\', '/')
