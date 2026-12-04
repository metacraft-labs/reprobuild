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
  ## value reads as data, never as part of a command; and bounded.
  strutils.escape(if value.len > 120: value[0 ..< 120] & "..." else: value)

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
  var r = normalizedPath(absolutePath(root))
  let p = normalizedPath(absolutePath(path))
  if r.len == 0: return false
  if r[^1] notin {DirSep, AltSep}: r.add(DirSep)
  p.len > r.len and p.startsWith(r)
