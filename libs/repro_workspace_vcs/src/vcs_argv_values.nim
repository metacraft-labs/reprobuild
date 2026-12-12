## Values from committed content that reach a VCS command line.
##
## A `repro.lock`, a `flake.lock` and the workspace manifests (`repos/*.toml`,
## `projects/*`, `repo-sets/*`, url prefixes) are committed files, so a
## teammate's commit or a pull request chooses the urls, refs, branches and
## revisions they record. Those values are handed to `git clone`, `git fetch`,
## `git ls-remote` and the like, and a value that begins with `-` is read by
## git as an option. Some options run a command (`--upload-pack=<cmd>`,
## `--config=core.sshCommand=<cmd>`), and git reads options after positional
## arguments too, so the position of a value does not make it safe.
##
## The rule every caller follows: refuse such a value before any subprocess
## sees it, show it only escaped and quoted as data, and still mark the end of
## the options (`--end-of-options`, git >= 2.24) and refuse the `ext::`
## transport on the commands that take it. The refusal is the defence; the
## marker holds the line for a caller that forgets to ask.
##
## Shared by `repro_workspace_vcs` (the workspace-VCS executors, the shared
## clone pool) and `repro_cli_support` (`repro lock update`, and the commands
## that run git themselves), so every site asks the same question.

import std/[os, strutils]

import repro_core/path_identity
from repro_core/paths import extendedPath
import repro_core/url_redaction

const GitNoExtTransport* = ["-c", "protocol.ext.allow=never"]
  ## Global options for a git command that contacts a remote named by
  ## committed content: never over `ext::`, which runs a command of the url's
  ## choosing. git refuses `ext::` by default, but a user's configuration can
  ## allow it, and the url is not the user's.

proc gitOptionShaped*(value: string): bool =
  ## A url, ref, branch, remote name or revision that git (or hg, or nix)
  ## would read as an option: it begins with `-`. No valid value of any of
  ## them does: git refuses a ref name or a remote name that begins with `-`
  ## (`git check-ref-format`), a commit id is hex, and a url names a scheme, a
  ## host or a path. Leading whitespace is skipped first, because some callers
  ## strip a value before it reaches argv.
  value.strip(leading = true, trailing = false).startsWith("-")

proc argvValueShown*(value: string): string =
  ## A committed value quoted in a refusal: escaped and double-quoted, so a
  ## control character in a hostile file never reaches the terminal and the
  ## value reads as data, never as part of a command; and bounded. A url's
  ## credentials are redacted first (``redactUrlUserinfo``), before the bound
  ## can cut the url inside its ``userinfo`` and leave the rest unrecognised.
  let shown = redactUrlUserinfo(value)
  strutils.escape(if shown.len > 120: shown[0 ..< 120] & "..." else: shown)

# ---- committed values that name a path -------------------------------------
#
# The same values also build directories that are created and deleted: a
# lock-pinned producer is materialized at `<cache>/<dependency name>/<revision>`
# and that directory is removed and recreated. Nim's `/` folds a `..`
# segment, so a name or a revision of `../../x` names a directory outside the
# cache, and the recovery `removeDir` deletes it. A value that becomes a path
# component is therefore held to the shape of one, a revision to an exact
# object id, and every delete is checked against the root it must stay in.

proc pathComponentRejection*(value: string): string =
  ## Why ``value`` cannot be ONE path component taken from committed content
  ## (a dependency name a cache is keyed on), or "" when it can: not empty,
  ## no separator (`/`, `\`), no `..`, no control character (NUL, newline),
  ## and not beginning with `.` or `-`.
  if value.len == 0:
    return "is empty"
  for ch in value:
    if ch.ord < 0x20 or ch.ord == 0x7f:
      return "contains a control character"
  if '/' in value or '\\' in value:
    return "contains a path separator"
  if ".." in value:
    return "contains '..'"
  if value[0] in {'.', '-'}:
    return "begins with '" & value[0] & "'"
  ""

proc isExactObjectId*(value: string): bool =
  ## A full git object id: 40 (SHA-1) or 64 (SHA-256) hex digits, so it is
  ## safe as a path component and as a git argument alike.
  value.len in [40, 64] and value.allCharsInSet(HexDigits)

proc strictlyInside*(path, root: string): bool =
  ## Whether ``path`` lies strictly beneath ``root``, comparing normalized
  ## absolute paths (never ``root`` itself). Lexical: the callers build
  ## ``path`` from ``root`` and validated components, and this is the check
  ## in front of the delete that holds even if a component check is missed.
  ## It does not see a symbolic link; a delete asks
  ## ``containedPathRejection`` (or goes through ``removeContainedPath``).
  var r = normalizedPath(absolutePath(root))
  let p = normalizedPath(absolutePath(path))
  if r.len == 0: return false
  if r[^1] notin {DirSep, AltSep}: r.add(DirSep)
  p.len > r.len and p.startsWith(r)

# ---- symbolic links below a containment root -------------------------------
#
# ``strictlyInside`` compares spellings. A committed tree can also carry a
# symbolic link: `repos/evil -> ../../outside` (or `repos` itself as a link)
# made `repos/evil/x.toml` lexically inside `repos/` while the file it names
# is outside the repository, and `sets remove --prune-orphan-repos` deleted
# it. A link at `.repro/cross-repo-producers/<name>` did the same to the
# producer cache's "start clean" `removeDir`. So a delete steered by committed
# content asks two more questions: is any directory between the trusted anchor
# and the target a link, and does the target, resolved by the filesystem, still
# lie inside the resolved root.

proc containedPathRejection*(path, root: string; anchor = "";
                             act = "a delete"): string =
  ## Why ``path`` may not be created or deleted as something beneath
  ## ``root``, or "" when it may.
  ##
  ## ``act`` names the operation in the refusal of a link ("a delete beneath
  ## <root> never goes through one"); "" leaves that clause to a caller that
  ## states its own.
  ##
  ## ``anchor`` (default ``root``) is the directory the caller trusts: the
  ## workspace or the manifest repository it was pointed at. Links in its own
  ## spelling, and above it, are the operator's. Everything below it comes
  ## from content (a committed tree, a cache a run filled), so every
  ## directory from the anchor down to the parent of ``path`` -- ``root``
  ## itself included, when it lies below the anchor -- must be a real
  ## directory, never a symbolic link or a junction. The first component that
  ## does not exist ends the walk: nothing below it exists either.
  ##
  ## The leaf may be a link: ``removeContainedPath`` removes the link itself
  ## and never follows it.
  ##
  ## Then the filesystem is asked: the deepest existing ancestor of the
  ## parent is resolved (``resolveCanonicalPath``: `realpath(3)`, or the
  ## final path of the handle on Windows) and the target must still lie
  ## strictly inside the resolved root. A resolution failure is a refusal.
  let anchorPath = normalizedPath(absolutePath(if anchor.len > 0: anchor else: root))
  let rootPath = normalizedPath(absolutePath(root))
  let target = normalizedPath(absolutePath(path))
  if not strictlyInside(target, rootPath):
    return "it is not beneath " & rootPath
  if rootPath != anchorPath and not strictlyInside(rootPath, anchorPath):
    return "its root " & rootPath & " is not beneath " & anchorPath
  let below = relativePath(parentDir(target), anchorPath)
  var cur = anchorPath
  if below != ".":
    for component in below.split({DirSep, AltSep}):
      if component.len == 0 or component == ".":
        continue
      if component == "..":
        return "its path leaves " & anchorPath
      cur = cur / component
      if symlinkExists(extendedPath(cur)):
        return cur & " is a symbolic link (or junction)" &
          (if act.len > 0:
             "; " & act & " beneath " & rootPath & " never goes through one"
           else: "")
      if not dirExists(extendedPath(cur)):
        break
  let resolvedRoot = resolveCanonicalPath(rootPath)
  if resolvedRoot.status == prsFailed:
    return "its root cannot be resolved: " & resolvedRoot.reason
  let resolvedParent = resolveCanonicalPath(parentDir(target))
  if resolvedParent.status == prsFailed:
    return "its directory cannot be resolved: " & resolvedParent.reason
  let resolved = resolvedParent.path / lastPathPart(target)
  if not strictlyInside(resolved, resolvedRoot.path):
    return "it resolves to " & resolved & ", which is not beneath " &
      resolvedRoot.path
  ""

proc removeContainedPath*(path, root: string; anchor = "") =
  ## Delete the file, link or directory tree at ``path``, which must pass
  ## ``containedPathRejection`` -- asked here, right in front of the delete,
  ## of the very string that is deleted, so no caller re-derives the path
  ## between the check and the delete. Raises ``OSError`` starting with
  ## `REFUSED:` and removes nothing otherwise.
  ##
  ## A link at ``path`` is removed itself (`unlink`), never followed: a
  ## directory ``removeDir`` would open through the link and empty its
  ## target. Inside a real directory ``removeDir`` unlinks the links it meets
  ## and does not descend them. On Windows a directory link or junction is
  ## refused instead of removed: ``removeFile`` cannot remove one and
  ## ``removeDir`` would empty its target first.
  ##
  ## What remains open is a race with another process that swaps a checked
  ## directory for a link between this check and the delete; closing it
  ## needs a descriptor-relative walk (`openat`/`unlinkat` with
  ## `O_NOFOLLOW`). The paths here are steered by committed content, which
  ## does not change while the command runs.
  let why = containedPathRejection(path, root, anchor)
  if why.len > 0:
    raise newException(OSError, "REFUSED: not removing " & path & ": " &
      why & "; nothing was removed")
  let p = extendedPath(path)
  if symlinkExists(p):
    when defined(windows):
      if dirExists(p):
        raise newException(OSError, "REFUSED: not removing " & path &
          ": it is a directory link or junction; remove it yourself " &
          "(rmdir, not del /s); nothing was removed")
    removeFile(p)
  elif dirExists(p):
    removeDir(p)
  elif fileExists(p):
    removeFile(p)
