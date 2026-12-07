## Nested checkouts: the checkouts a recursive delete of a working tree would
## take with it.
##
## Checkout paths may nest (`CLI/workspace.md` § "`repro workspace repos`",
## `--path`): repo A at `app/` and repo B at `app/tools/`, with A ignoring
## `tools/` (the sibling ignore set does exactly that for a parent). A then
## reads clean, so every work-loss probe of A passes, while B is a different
## repository with work of its own. Every recursive delete of A's tree —
## `removeDir` in `workspace disable` / `workspace remove`, and `git clean
## -ffdx` in `sync --force-sync` (the doubled `-f` is what lets git remove a
## nested repository) — deletes B, its uncommitted files and its unpushed
## commits, and no confirmation names it.
##
## `CLI/workspace.md` § "`repro workspace disable`" ("A deleted tree never
## takes a nested checkout with it") states the rule this module serves:
## before such a deletion the command lists the checkouts and linked worktrees
## whose path lies inside the tree. The list comes from the DISK, not from the
## manifests: a checkout declared by a disabled project, a develop override, a
## linked worktree or a repository somebody cloned by hand are all as much at
## risk as one the active project declares, and no manifest names all of them.
##
## A nested directory with a `.git` entry of either kind (`hasGitEntry`) is a
## checkout, except a SUBMODULE of the tree it sits in: a gitlink the tree
## records at that path (index mode `160000`) is part of that tree, and
## deleting the tree is meant to delete it. The walk descends into such a
## submodule and keeps looking, judged against the submodule's own index.
## https://git-scm.com/docs/gitrepository-layout,
## https://git-scm.com/docs/git-ls-files ("--stage" shows the mode).
##
## The walk never follows a symbolic link or junction (what lies behind one is
## not inside the tree, and `removeDir` unlinks rather than follows it) and
## never enters a `.git` directory. It stops at a nested checkout: what lies
## further down belongs to that checkout, and the nested checkout already
## blocks the deletion or is excluded from it.

import std/[os, strutils]

import repro_core/git_separated
import git_tool

proc isGitlinkOf(gitBin, repo, rel: string): bool =
  ## Whether `repo`'s index records `rel` as a gitlink (a submodule). A query
  ## that fails answers false, so an unreadable index makes the nested
  ## directory count as a separate checkout: the failure direction is a
  ## refusal (or a kept directory), never a deletion.
  if gitBin.len == 0:
    return false
  let res = gitRunSeparated(gitBin,
    ["-C", repo, "ls-files", "--stage", "--", rel],
    scrubbedGitRepositoryEnv(), exactStdout = true)
  if res.code != 0:
    return false
  for line in res.output.splitLines():
    # `<mode> <object> <stage>\t<path>`; the pathspec can also match entries
    # BELOW `rel` when `rel` is a plain directory, so the path is compared.
    let tab = line.find('\t')
    if tab < 0:
      continue
    if line.startsWith("160000 ") and line[tab + 1 .. ^1] == rel:
      return true
  false

proc relSlash(path, base: string): string =
  relativePath(path, base).replace('\\', '/')

proc nestedCheckoutsWithin*(gitBin, tree: string): seq[string] =
  ## The checkouts and linked worktrees inside `tree`, other than `tree`
  ## itself and its own submodules, as paths relative to `tree` with `/`
  ## separators, outermost only. Empty when `tree` does not exist.
  ##
  ## `gitBin` (an absolute path) answers the submodule question; with an
  ## empty `gitBin` every nested checkout is reported, submodules included.
  if not dirExists(tree):
    return @[]
  # Each pending entry is a directory to list and the repository whose index
  # decides whether a nested checkout under it is that repository's submodule.
  var pending = @[(dir: tree, owner: tree)]
  while pending.len > 0:
    let (dir, owner) = pending.pop()
    for kind, path in walkDir(dir, relative = false, checkDir = false):
      if kind != pcDir:
        # Files, and links of either kind: a link is never followed.
        continue
      if path.lastPathPart == ".git":
        continue
      if hasGitEntry(path):
        let rel = relSlash(path, owner)
        if isGitlinkOf(gitBin, owner, rel):
          pending.add((dir: path, owner: path))
        else:
          result.add(relSlash(path, tree))
        continue
      pending.add((dir: path, owner: owner))

proc gitCleanExcludePattern*(rel: string): string =
  ## A `git clean -e` pattern matching exactly the directory `rel` (relative to
  ## the repository root, `/` separators). Anchored with a leading `/` so it
  ## matches that one path, which also keeps a leading `!` or `#` literal;
  ## glob metacharacters and a trailing space are escaped with a backslash, as
  ## gitignore patterns allow. https://git-scm.com/docs/gitignore#_pattern_format
  result = "/"
  for ch in rel:
    if ch in {'*', '?', '[', ']', '\\', ' '}:
      result.add('\\')
    result.add(ch)
  result.add('/')
