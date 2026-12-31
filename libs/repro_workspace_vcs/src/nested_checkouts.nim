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
##
## A directory that cannot be opened or read to its end, and an entry the
## system will not describe, are reported as unread. Whether a checkout is
## nested there is then unknown, and the deletion is refused.

import std/[os, sequtils, strutils]
when defined(posix):
  import std/posix

import repro_core/directory_listing
import repro_core/git_separated
import repro_core/remedy_words
import git_tool

export directory_listing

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

type
  UnreadPath* = object
    ## A path inside the tree about which nothing is known.
    path*: string
    reason*: string
    closed*: string
      ## The directory whose rights keep this account out: `path` or one
      ## above it. Empty when the reason is another one.
    vanished*: bool
      ## `path` was listed and then was not there.

  NestedCheckouts* = object
    found*: seq[string]
      ## The checkouts and linked worktrees inside the tree, relative to it.
    unread*: seq[UnreadPath]
      ## What could not be read. While this is not empty `found` may lack a
      ## checkout, so nothing may be deleted on its word.

const WalksOfAChangingTree = 3
  ## How often the tree is read at most when a directory about to be read has
  ## gone, as a running build's temporary directories do.

proc treeIsAbsent(tree: string): bool =
  ## Whether there is no directory at `tree`. On POSIX one whose parent
  ## cannot be searched is not called absent; Windows' answer is taken as it
  ## comes.
  if dirExists(tree):
    return false
  when defined(posix):
    var st: Stat
    if stat(tree.cstring, st) == 0:
      return true
    errno in [ENOENT, ENOTDIR]
  else:
    true

proc closedDirectory(tree, path: string): string =
  ## The topmost directory from `tree` down to `path` that this account may
  ## not list and search, or "" when there is none.
  when defined(posix):
    var at = path
    while true:
      if access(at.cstring, R_OK or X_OK) != 0 and errno == EACCES:
        result = at
      if at == tree or at.parentDir.len < tree.len:
        break
      at = at.parentDir

proc unreadPath(tree, path, reason: string; code: OSErrorCode): UnreadPath =
  result = UnreadPath(path: path, reason: reason.splitLines()[0].strip())
  when defined(posix):
    if cint(code) == EACCES:
      result.closed = closedDirectory(tree, path)
    # ENOTDIR: a file has taken the directory's place.
    result.vanished = cint(code) in [ENOENT, ENOTDIR]

proc walkForCheckouts(gitBin, tree: string; list: DirectoryLister):
    NestedCheckouts =
  ## One pass of `nestedCheckoutsWithin`.
  # Each pending entry is a directory to list and the repository whose index
  # decides whether a nested checkout under it is that repository's submodule.
  var pending = @[(dir: tree, owner: tree)]
  while pending.len > 0:
    let (dir, outer) = pending.pop()
    var owner = outer
    var entries: seq[ListedEntry]
    try:
      entries = list(dir)
    except OSError as err:
      result.unread.add(unreadPath(tree, dir, err.msg,
        OSErrorCode(err.errorCode)))
      continue
    if dir != owner and entries.anyIt(it.name == ".git"):
      # Seen here and not by `hasGitEntry` below: the names in a directory
      # can be listed without the right to ask about them.
      if not isGitlinkOf(gitBin, owner, relSlash(dir, owner)):
        result.found.add(relSlash(dir, tree))
        continue
      owner = dir
    for entry in entries:
      let path = dir / entry.name
      if entry.name == ".git":
        continue
      case entry.kind
      of leOther:
        # Files, and links of either kind: a link is never followed.
        continue
      of leUnknown:
        result.unread.add(unreadPath(tree, path, entry.reason, entry.code))
        continue
      of leDirectory:
        discard
      if hasGitEntry(path):
        if isGitlinkOf(gitBin, owner, relSlash(path, owner)):
          pending.add((dir: path, owner: path))
        else:
          result.found.add(relSlash(path, tree))
        continue
      pending.add((dir: path, owner: owner))

proc nestedCheckoutsWithin*(gitBin, tree: string;
                            list: DirectoryLister = listDirectory):
    NestedCheckouts =
  ## The checkouts and linked worktrees inside `tree`, other than `tree`
  ## itself and its own submodules, as paths relative to `tree` with `/`
  ## separators, outermost only; and every path inside `tree` that could not
  ## be read. Both are empty when `tree` does not exist.
  ##
  ## A caller deletes only when `unread` is empty: "could not look" is not
  ## "nothing there". The result is an object for that reason, so no caller
  ## takes the list without meeting the other half.
  ##
  ## `gitBin` (an absolute path) answers the submodule question; with an
  ## empty `gitBin` every nested checkout is reported, submodules included.
  ## `list` is a parameter so that a test can make one directory fail.
  let root = normalizedPath(tree)
  if treeIsAbsent(root):
    return
  for _ in 1 .. WalksOfAChangingTree:
    result = walkForCheckouts(gitBin, root, list)
    # A directory that has gone may have been moved to a place already read.
    if not result.unread.anyIt(it.vanished):
      return

proc unreadPathsRefusal*(unread: openArray[UnreadPath]; again: string;
                         note = ""): string =
  ## What to say about `NestedCheckouts.unread`: up to `MostNamed` paths with
  ## their reasons, how many more there are, then what to do. It completes
  ## "... because ". `again` completes "Remedy: <do this>, then " and is the
  ## caller's, because the same command does not always do; so is `note`, a
  ## remark that stands before the remedy.
  const MostNamed = 5
  var named: seq[string]
  for i in 0 ..< min(unread.len, MostNamed):
    named.add(remedyPathWord(unread[i].path) & " (" & unread[i].reason & ")")
  result = "it could not be read whether a checkout is nested in " &
    named.join(", ")
  if unread.len > MostNamed:
    result.add(" and " & $(unread.len - MostNamed) & " more")
  if note.len > 0:
    result.add(" (" & note & ")")
  result.add(". Remedy: ")
  var closed: seq[string]
  var other = false
  var vanished = false
  for path in unread:
    if path.closed.len > 0:
      if path.closed notin closed:
        closed.add(path.closed)
    elif path.vanished:
      vanished = true
    else:
      other = true
  var steps: seq[string]
  if closed.len > 0:
    steps.add("make " & (if closed.len > 1: "each closed directory" else:
      "the closed directory") & " readable as the account that owns it " &
      "(" & (if closed.len > 1: "for example " else: "") & "`chmod u+rwx " &
      remedyPathWord(closed[0]) & "`)")
  if vanished:
    steps.add("stop what is writing to the tree")
  if other:
    steps.add("remove the cause named above")
  result.add(steps.join(", ") & ", then " & again)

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
