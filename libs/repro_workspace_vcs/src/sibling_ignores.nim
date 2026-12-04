## Workspace VCS — the per-clone sibling ignore set.
##
## A workspace root is itself a git checkout (it carries the manifests),
## and every participating repo is cloned *beside* those manifests. Left
## alone, git reports each sibling checkout as an untracked directory, so
## `git status`, `git add -A`, and every tool that reasons about a dirty
## tree has to work around a list that grows with the project set.
##
## This module maintains a marker-delimited block inside the workspace
## root's ``.git/info/exclude`` naming those siblings; see
## ``reprobuild-specs/Workspace-Sibling-Ignore-Set.md``. Five properties
## are load-bearing:
##
## 1. **Only what git is not already tracking is ignored.** Each candidate
##    is probed with ``git ls-files --error-unmatch`` and skipped when the
##    probe succeeds. A directory that later *becomes* tracked therefore
##    drops out of the set on the next regeneration instead of silently
##    vanishing from ``git status``.
## 2. **Symlinked checkouts use the no-slash form** (``/name``) and real
##    directories the trailing-slash form (``/name/``). Worktree-based and
##    shared-clone layouts materialize siblings as symlinks, and a
##    trailing slash does not match a symlink.
## 3. **The block is marker-delimited** and everything outside it is
##    preserved byte-for-byte. This is what makes "regenerate on every
##    workspace command" safe rather than destructive of hand-added
##    entries.
## 4. **Git's default header is seeded** when the file does not exist, so
##    the result reads like a normal ``info/exclude`` rather than a tool
##    artifact.
## 5. **Entries are sorted**, so regeneration is stable and produces no
##    spurious churn.
##
## The ignore set is deliberately per-clone (``.git/info/exclude``) rather
## than a tracked ``.gitignore``: which siblings exist is a property of
## *this machine's* workspace membership, not of the manifest, and a
## tracked file would churn whenever anyone enabled a different project
## set.
##
## Like ``shared_clones``, the module shells out to a caller-provided
## ``git`` binary path via ``execCmdEx`` — no new third-party dependency.
## Discovery of *declared* (possibly nested) checkout paths is NOT
## reimplemented here: callers pass the paths their existing workspace
## enumeration already resolved, which keeps this module free of manifest
## knowledge.

import std/[algorithm, os, osproc, strutils]

import git_tool

const
  SiblingIgnoreBeginMarker* = "# BEGIN managed workspace ignores"
    ## First line of the managed block. Matched exactly (after no
    ## trimming) when stripping a previous block.
  SiblingIgnoreEndMarker* = "# END managed workspace ignores"
    ## Last line of the managed block.
  SiblingIgnoreBannerLines*: array[3, string] = [
    "# This section is auto-maintained by reprobuild's workspace commands.",
    "# It names workspace sibling checkouts (manifest-managed, " &
      "worktree-based, and standalone clones).",
    "# Refresh it by rerunning `repro workspace sync` " &
      "(or enable/disable/pull/init)."]
    ## Explanatory comment lines emitted directly under the begin marker.
  GitDefaultExcludeHeader*: array[2, string] = [
    "# git ls-files --others --exclude-from=.git/info/exclude",
    "# Lines that start with '#' are comments."]
    ## Git's own seed header, written when ``info/exclude`` is absent.
  LocalSettingsIgnoreEntry* = "/repro-workspace.local.toml"
    ## The one NON-sibling entry of the block: the per-user workspace
    ## settings file (Workspace-Settings-Files.md §4). It is never committed,
    ## so it is ignored here, per clone, rather than in the tracked
    ## ``.gitignore`` — a clone that never creates the file carries no
    ## committed entry for it. It is listed whether or not the file exists
    ## (the point is to keep a future one out of ``git add -A``), under the
    ## same tracked-probe rule as every sibling: a root that tracks it by
    ## mistake does NOT ignore it, so the mistake stays visible in
    ## ``git status`` and ``repro health`` reports it with its remedy.
  GeneratedIndexIgnoreEntry* = "/workspace-projects.md"
    ## The second NON-sibling entry: the project index reprobuild generates
    ## at the workspace root (``workspace-projects.md``, which a workspace's
    ## ``AGENTS.md`` imports). It is generated and never committed, and is
    ## gitignored by the org root repo's tracked
    ## ``.gitignore``, but a workspace root is not always that repo: a
    ## product repo that commits ``repro.lock`` is its own workspace (MO-2),
    ## and its ``.gitignore`` has no reason to name a reprobuild file. There
    ## the index was written untracked and unignored, and the pre-push gate
    ## then refused every push of that repo as dirty. Listing it here, per
    ## clone, keeps the generated file out of ``git status`` wherever it is
    ## written. Same tracked-probe rule as the settings file: a root that
    ## TRACKS the index does not ignore it (the writer refuses to overwrite a
    ## tracked copy instead, so the mistake is reported, not hidden).
  RootFileIgnoreEntries*: array[2, string] =
    [LocalSettingsIgnoreEntry, GeneratedIndexIgnoreEntry]
    ## Every non-sibling root FILE the managed block lists. Files, so no
    ## trailing slash, and the walk below only considers directories, so no
    ## sibling can produce one of these entries.
  ReproStateDirIgnoreEntry* = "/.repro/"
    ## Reprobuild's per-root state directory. The full regeneration already
    ## lists it (it is an untracked top-level directory like any sibling);
    ## it is named here for the writers that file state into it BEFORE any
    ## regeneration has run: a repository that commits ``repro.lock`` is its
    ## own workspace root (MO-2), the managed commit hooks file their report
    ## there on the first commit, and the root's ``.gitignore`` has no reason
    ## to name a reprobuild directory. Left unignored, ``?? .repro/`` made the
    ## pre-push gate refuse every push of that repository as dirty.
  ReproDisposableTreeIgnoreEntry* = "/.repro/build/"
    ## The fallback for a root whose git repository TRACKS something under
    ## ``.repro/`` (the native-root layout commits its workspace marker
    ## there). Ignoring the whole directory would not hide the tracked files,
    ## but it would hide a new durable file a human means to commit beside
    ## them, so only the disposable ``build/`` tree, where reports and logs
    ## live, is ignored there.

type
  SiblingIgnoreResult* = object
    ## Outcome of one regeneration. Every caller is best-effort: the
    ## ignore set is an ergonomic convenience, so a failure to resolve the
    ## git dir or write the file must never fail the workspace command
    ## that triggered it. ``ok == false`` carries the reason in
    ## ``diagnostic``.
    ok*: bool
    excludeFile*: string
      ## Absolute path of the ``info/exclude`` that was written; empty
      ## when the git dir could not be resolved.
    entries*: seq[string]
      ## The sorted managed entries, exactly as written into the block.
    changed*: bool
      ## ``true`` when the on-disk bytes differ from what was already
      ## there. Idempotent re-runs report ``false`` and do not rewrite.
    diagnostic*: string

proc runGit(gitBin: string; args: openArray[string];
            workingDir = ""): tuple[code: int; output: string] =
  # git-merged-reader: exit status only (`ls-files --error-unmatch`)
  var cmd = quoteShell(gitBin)
  for arg in args:
    cmd.add(" ")
    cmd.add(quoteShell(arg))
  let res = execCmdEx(cmd, workingDir = workingDir,
    env = scrubbedGitRepositoryEnv())
  (code: res.exitCode, output: res.output)

proc gitTracksPath*(gitBin, workspaceRoot, relPath: string): bool =
  ## ``git ls-files --error-unmatch <path>`` exits 0 when the pathspec
  ## matches at least one tracked file — for a directory, when git tracks
  ## anything beneath it. Property (1): such a path is NOT ignored.
  runGit(gitBin, ["-C", workspaceRoot, "ls-files", "--error-unmatch",
    "--", relPath]).code == 0

proc ignoreEntryFor(relPath: string; symlinked: bool): string =
  ## Property (2). A leading ``/`` anchors the pattern at the repository
  ## root (so a sibling named ``build`` cannot also mask ``foo/build``);
  ## the trailing ``/`` restricts the match to real directories and is
  ## therefore omitted for a symlinked checkout, which git sees as a
  ## symlink entry rather than a directory.
  let normalized = relPath.strip(chars = {'/'}).replace('\\', '/')
  if symlinked: "/" & normalized
  else: "/" & normalized & "/"

proc collectSiblingIgnoreEntries*(gitBin, workspaceRoot: string;
    declaredPaths: openArray[string] = []): seq[string] =
  ## Sorted, de-duplicated managed entries for ``workspaceRoot``.
  ##
  ## Candidates are every top-level directory (or symlink-to-directory)
  ## in the workspace root, the root files reprobuild owns
  ## (``RootFileIgnoreEntries``, never directories), plus each path in
  ## ``declaredPaths`` — the
  ## repo-relative checkout paths the caller's own workspace enumeration
  ## resolved, which is how *nested* checkouts (``a/references/b``) are
  ## covered without reimplementing manifest discovery here. Paths that
  ## do not exist on disk, and paths git already tracks, are dropped.
  var seen: seq[string]
  var entries: seq[string]

  proc consider(relPath: string; symlinked: bool) =
    let key = relPath.strip(chars = {'/'})
    if key.len == 0 or key in seen:
      return
    seen.add(key)
    if gitTracksPath(gitBin, workspaceRoot, key):
      return
    entries.add(ignoreEntryFor(key, symlinked))

  for kind, path in walkDir(workspaceRoot):
    if kind notin {pcDir, pcLinkToDir}:
      continue
    consider(extractFilename(path), kind == pcLinkToDir)

  for declared in declaredPaths:
    let rel = declared.strip().replace('\\', '/').strip(chars = {'/'})
    if rel.len == 0 or rel == ".":
      continue
    let abs = workspaceRoot / rel
    if not dirExists(abs):
      # Not present (or a dangling symlink / plain file): nothing to ignore.
      continue
    consider(rel, symlinkExists(abs))

  # The root files (the local settings file, the generated project index):
  # the leading ``/`` anchors each at the root, and no trailing slash because
  # each is a file. The walk above only considers directories, so no sibling
  # can produce the same entry.
  for entry in RootFileIgnoreEntries:
    if not gitTracksPath(gitBin, workspaceRoot, entry.strip(chars = {'/'})):
      entries.add(entry)

  entries.sort()
  entries

proc renderSiblingIgnoreFile*(previous: string; hadFile: bool;
                              entries: openArray[string]): string =
  ## Pure renderer: given the previous ``info/exclude`` text (and whether
  ## the file existed at all) plus the managed entries, produce the new
  ## text.
  ##
  ## Property (3): everything outside a previously written managed block
  ## is carried through unchanged and the new block is appended at the
  ## end. Property (4): when the file did not exist, git's own header is
  ## seeded first.
  var blockLines = @[SiblingIgnoreBeginMarker]
  for line in SiblingIgnoreBannerLines:
    blockLines.add(line)
  for entry in entries:
    blockLines.add(entry)
  blockLines.add(SiblingIgnoreEndMarker)

  var remaining: seq[string] = @[]
  if hadFile:
    var skipping = false
    for line in previous.splitLines():
      if line == SiblingIgnoreBeginMarker:
        skipping = true
        continue
      if line == SiblingIgnoreEndMarker:
        skipping = false
        continue
      if not skipping:
        remaining.add(line)
    while remaining.len > 0 and remaining[^1].strip().len == 0:
      remaining.setLen(remaining.len - 1)
  else:
    for line in GitDefaultExcludeHeader:
      remaining.add(line)

  var finalLines = remaining
  if finalLines.len > 0 and finalLines[^1].strip().len != 0:
    finalLines.add("")
  finalLines.add(blockLines)
  finalLines.join("\n") & "\n"

proc managedEntriesIn*(text: string): seq[string] =
  ## The entries of the managed block already written in ``text`` (an
  ## ``info/exclude`` body): every line between the markers that is neither
  ## blank nor a comment, in file order. Empty when there is no block.
  var inside = false
  for line in text.splitLines():
    if line == SiblingIgnoreBeginMarker:
      inside = true
      continue
    if line == SiblingIgnoreEndMarker:
      inside = false
      continue
    if inside and line.strip().len > 0 and not line.startsWith("#"):
      result.add(line)

proc resolveExcludeFile(gitBin, workspaceRoot: string;
    outcome: var SiblingIgnoreResult): bool =
  ## Resolve the ``info/exclude`` git reads for ``workspaceRoot`` into
  ## ``outcome.excludeFile``. ``false`` (with ``outcome.diagnostic`` set) when
  ## there is no git binary, no such directory, or it is not a git checkout.
  ##
  ## The file lives in the COMMON git dir, not the per-worktree one: in a
  ## linked worktree (``git worktree add``) ``rev-parse --absolute-git-dir``
  ## names ``.git/worktrees/<name>``, and git never reads an ``info/exclude``
  ## there (gitrepository-layout(5): ``info/exclude`` is shared through
  ## ``$GIT_COMMON_DIR``; https://git-scm.com/docs/gitrepository-layout).
  if gitBin.len == 0:
    outcome.diagnostic = "no git binary resolved"
    return false
  if workspaceRoot.len == 0 or not dirExists(workspaceRoot):
    outcome.diagnostic = "workspace root does not exist: " & workspaceRoot
    return false
  # The path is git's stdout alone; a stderr line would otherwise lead it.
  # ``--git-common-dir`` may print a path relative to the working directory,
  # so it is resolved against the root rather than taken as given.
  let commonDir = gitRunSeparated(gitBin, ["-C", workspaceRoot, "rev-parse",
    "--git-common-dir"], scrubbedGitRepositoryEnv())
  var commonDirPath = commonDir.output.strip()
  if commonDir.code != 0 or commonDirPath.len == 0:
    outcome.diagnostic = "workspace root is not a git checkout: " &
      workspaceRoot
    return false
  if not isAbsolute(commonDirPath):
    commonDirPath = absolutePath(commonDirPath, absolutePath(workspaceRoot))
  outcome.excludeFile = normalizedPath(commonDirPath) / "info" / "exclude"
  true

proc repoRelativePrefix(gitBin, workspaceRoot: string): string =
  ## ``workspaceRoot``'s path below its repository's top level, with a
  ## trailing ``/`` (``rev-parse --show-prefix``); empty at the top level.
  ## The block's entries are anchored at the top level, so an entry for a
  ## file in a root nested below it has to carry this prefix.
  let res = gitRunSeparated(gitBin, ["-C", workspaceRoot, "rev-parse",
    "--show-prefix"], scrubbedGitRepositoryEnv())
  if res.code == 0: res.output.strip() else: ""

proc writeManagedBlock(outcome: var SiblingIgnoreResult) =
  ## Render ``outcome.entries`` into ``outcome.excludeFile``, leaving the file
  ## (and its mtime) alone when the bytes would not change.
  let excludeFile = outcome.excludeFile
  try:
    let hadFile = fileExists(excludeFile)
    let previous = if hadFile: readFile(excludeFile) else: ""
    let rendered = renderSiblingIgnoreFile(previous, hadFile, outcome.entries)
    if hadFile and previous == rendered:
      outcome.ok = true
      outcome.changed = false
      return
    createDir(parentDir(excludeFile))
    writeFile(excludeFile, rendered)
    outcome.ok = true
    outcome.changed = true
  except CatchableError as err:
    outcome.ok = false
    outcome.diagnostic = "could not update " & excludeFile & ": " & err.msg

proc refreshWorkspaceSiblingIgnores*(gitBin, workspaceRoot: string;
    declaredPaths: openArray[string] = []): SiblingIgnoreResult =
  ## Regenerate the managed block in ``<workspaceRoot>/.git/info/exclude``.
  ##
  ## Best-effort by construction: a workspace root that is not a git
  ## checkout, or an unreadable/unwritable exclude file, returns
  ## ``ok == false`` with a diagnostic rather than raising. Safe to call
  ## unconditionally from any workspace verb — the marker block makes it
  ## idempotent, and an unchanged result does not touch the file (so the
  ## mtime stays put and nothing re-triggers a watcher).
  result.ok = false
  if not resolveExcludeFile(gitBin, workspaceRoot, result):
    return
  try:
    result.entries = collectSiblingIgnoreEntries(gitBin, workspaceRoot,
      declaredPaths)
  except CatchableError as err:
    result.diagnostic = "could not update " & result.excludeFile & ": " &
      err.msg
    return
  writeManagedBlock(result)

proc ensureRootFileIgnored*(gitBin, workspaceRoot, entry: string):
    SiblingIgnoreResult =
  ## Make sure the managed block lists ``entry`` (one of
  ## ``RootFileIgnoreEntries``), adding it to the entries already written and
  ## touching nothing else.
  ##
  ## This is the narrow form for a writer that is about to create that root
  ## file. It deliberately does NOT re-walk the root the way
  ## ``refreshWorkspaceSiblingIgnores`` does: a full refresh ignores every
  ## untracked top-level directory, and a writer can run while a verb is
  ## mid-edit, after it created a new manifest directory (``repos/`` on a
  ## first ``repro ws repos add``) and before it ran ``git add`` on it. A full
  ## refresh at that moment would ignore the directory and fail the verb's
  ## own ``git add``. The next full refresh lists the siblings as before.
  ##
  ## Same tracked-probe rule as the full refresh: an entry git tracks is not
  ## added. Best-effort in the same way: ``ok == false`` with a diagnostic,
  ## never an exception.
  ##
  ## A root nested below its repository's top level gets the entry under its
  ## prefix (``/sub/workspace-projects.md``), since the block is anchored at
  ## the top level.
  ##
  ## A DIRECTORY entry (``ReproStateDirIgnoreEntry``, trailing ``/``) keeps
  ## its trailing slash, the real-directory form property (2) prescribes.
  result.ok = false
  if not resolveExcludeFile(gitBin, workspaceRoot, result):
    return
  try:
    let relPath = entry.strip(chars = {'/'})
    if gitTracksPath(gitBin, workspaceRoot, relPath):
      result.ok = true
      return
    let anchored = "/" & repoRelativePrefix(gitBin, workspaceRoot) & relPath &
      (if entry.endsWith("/"): "/" else: "")
    let previous =
      if fileExists(result.excludeFile): readFile(result.excludeFile) else: ""
    result.entries = managedEntriesIn(previous)
    if anchored in result.entries:
      result.ok = true
      return
    result.entries.add(anchored)
    result.entries.sort()
  except CatchableError as err:
    result.diagnostic = "could not update " & result.excludeFile & ": " &
      err.msg
    return
  writeManagedBlock(result)

proc ensureReproStateIgnored*(gitBin, workspaceRoot: string):
    SiblingIgnoreResult =
  ## Make sure reprobuild's own state under ``<workspaceRoot>/.repro/`` can
  ## never give ``git status`` anything to report: the narrow
  ## (``ensureRootFileIgnored``) form, for a writer about to file state
  ## there.
  ##
  ## ``/.repro/`` when git tracks nothing beneath it, which is every root
  ## but the native-root layout. Where git does track something there, the
  ## tracked files stay visible either way, so only the disposable tree
  ## (``ReproDisposableTreeIgnoreEntry``) is ignored, under the same
  ## tracked-probe rule. Best-effort like every other update of the block.
  let entry =
    if gitBin.len > 0 and dirExists(workspaceRoot) and
        gitTracksPath(gitBin, workspaceRoot, ".repro"):
      ReproDisposableTreeIgnoreEntry
    else:
      ReproStateDirIgnoreEntry
  ensureRootFileIgnored(gitBin, workspaceRoot, entry)
