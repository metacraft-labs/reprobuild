## The dependency directory of a repository, `<repo>/.repro/deps/`, and the
## links in it (Cross-Repo-Source-Consumption.md SC-AREQ2..SC-AREQ5, §5.2.1).
##
## Every repository reprobuild builds or activates holds one link per
## dependency its `repro.nim` names in `uses:` that resolves to a workspace
## project (a develop checkout) or to a lock-pinned VCS producer (its store
## realisation, `<store root>/sources/<name>/<revision>`). Anything that needs
## a dependency's files at a fixed path -- a Cargo `path` dependency, a recipe
## module import, a test, a script -- reads them through
## `.repro/deps/<name>`, so one commit of the repository builds whether the
## dependency is in develop mode, fetched into the store for it, or fetched
## into the store for a consumer that builds it as a producer.
##
## This module holds the file-system half: the names, the link shapes, the
## comparison of a directory with the links it should hold, the
## reconciliation, and the read-only marking of a store realisation. Which
## link a dependency should have is decided by the resolver in
## `repro_cli_support` (develop overrides first, then the repository's own
## lock), never here.
##
## Link shapes (SC-AREQ3):
##
## * A repository's `.repro/deps/<name>` names its target by an ABSOLUTE
##   path: a symbolic link on POSIX, a directory junction on Windows (a
##   junction needs no privilege and takes only absolute targets, which is
##   fine inside one checkout).
## * The links inside a store realisation are RELATIVE symbolic links
##   (`../../../../<dep>/<dep revision>`), so the realisation does not name
##   the host's store root. On Windows a symbolic link needs Developer Mode
##   (or the SeCreateSymbolicLinkPrivilege); when it cannot be created the
##   materialisation is refused with a diagnostic that names Developer Mode.
##   It never falls back to a copy.

import std/[algorithm, os, strutils]

import ./link_target
import ./tree_removal
import ./ambient_execution

when defined(windows):
  import std/winlean

type
  DependencyLinkError* = object of OSError
    ## A dependency link could not be made, or an entry that is not a link
    ## sits where one belongs. Never answered by deleting the entry.

  DependencyLink* = object
    ## One link a repository's `.repro/deps/` should hold.
    name*: string    ## the dependency name, one path component
    target*: string
      ## Where the link points: an absolute path for a repository link, the
      ## relative text for a store link.

  DependencyLinkFindingKind* = enum
    dlfMissing      ## the expected link is absent
    dlfStale        ## a link exists and names another target
    dlfExtra        ## a link for a dependency no longer named
    dlfNotALink     ## an entry that is not a link

  DependencyLinkFinding* = object
    kind*: DependencyLinkFindingKind
    name*: string
    link*: string      ## the path of the entry in `.repro/deps/`
    has*: string       ## the target it names now ("" when absent / no link)
    expected*: string  ## the target it should name ("" for an extra link)

const
  DependencyEnvVarPrefix* = "REPRO_DEP_"
    ## `REPRO_DEP_<NAME>`: the resolved root of a dependency, in the dev
    ## shell and in each edge's environment (§5.2.1 "The environment").
  DependencyLinksRelDir* = ".repro/deps"
    ## The dependency directory, relative to the repository root.

proc dependencyLinksDir*(repoRoot: string): string =
  ## `<repoRoot>/.repro/deps`.
  repoRoot / ".repro" / "deps"

proc dependencyEnvVarName*(name: string): string =
  ## `REPRO_DEP_<NAME>`: the name upper-cased, each non-alphanumeric
  ## character replaced by `_` (`codetracer-trace-format-nim` becomes
  ## `REPRO_DEP_CODETRACER_TRACE_FORMAT_NIM`).
  result = DependencyEnvVarPrefix
  for ch in name:
    if ch in {'a' .. 'z'}: result.add(toUpperAscii(ch))
    elif ch in {'A' .. 'Z', '0' .. '9'}: result.add(ch)
    else: result.add('_')

proc dependencyLinkNameProblem*(name: string): string =
  ## Why ``name`` cannot name an entry of `.repro/deps/`, or "": it must be a
  ## single path component, not `.` or `..`.
  if name.len == 0: return "is empty"
  if name in [".", ".."]: return "is `" & name & "`"
  for ch in name:
    if ch in {'/', '\\', '\0'} or (defined(windows) and ch == ':'):
      return "contains `" & $ch & "`, so it is not one path component"
  ""

proc isDirectoryJunction*(path: string): bool =
  ## True when ``path`` is a Windows directory junction (a mount-point
  ## reparse point). Always false elsewhere.
  when defined(windows):
    isMountPointReparse(path)
  else:
    false

proc isDependencyLinkEntry*(path: string): bool =
  ## Is the entry at ``path`` a link (a symbolic link, or a junction)?
  symlinkExists(path) or isDirectoryJunction(path)

proc normalizedTargetText(target: string): string =
  target.replace('\\', '/')

proc samePathText(a, b: string): bool =
  when defined(windows):
    cmpIgnoreCase(normalizedPath(a).replace('\\', '/'),
      normalizedPath(b).replace('\\', '/')) == 0
  else:
    normalizedPath(a) == normalizedPath(b)

proc dependencyLinkTargetText*(link: string): string =
  ## The target text of the link at ``link``, as it was written (relative
  ## for a store link). "" when it cannot be read.
  try: normalizedTargetText(readSymlinkTarget(link))
  except OSError: ""

proc resolvedDependencyRoot*(link: string): string =
  ## The directory the dependency link ``link`` names, made absolute (a
  ## relative target joins the link's own directory). "" when ``link`` is
  ## not a link.
  if not isDependencyLinkEntry(link):
    return ""
  try: resolvedSymlinkTarget(link)
  except OSError: ""

proc createRepositoryDependencyLink*(link, target: string) =
  ## A repository's `.repro/deps/<name>`: an absolute symbolic link on POSIX,
  ## a directory junction on Windows (`mklink /J`, the precedent of the
  ## home-profile and Scoop installers: it needs no privilege).
  if not target.isAbsolute:
    raise newException(DependencyLinkError, "dependency link " & link &
      ": a repository link names its target by an absolute path, not " &
      target)
  when defined(windows):
    let made = uncontrolledExecCmdEx("cmd /c mklink /J " & quoteShell(link) &
      " " & quoteShell(target))
    if made.exitCode != 0 or not isDirectoryJunction(link):
      raise newException(DependencyLinkError, "cannot create the " &
        "directory junction " & link & " -> " & target & ": " &
        made.output.strip())
  else:
    try:
      createSymlink(target, link)
    except OSError as err:
      raise newException(DependencyLinkError, "cannot create the " &
        "dependency link " & link & " -> " & target & ": " & err.msg)

proc createStoreDependencyLink*(link, relativeTarget: string) =
  ## A link inside a store realisation: a RELATIVE symbolic link on every OS.
  ## On Windows creating one needs Developer Mode; without it this refuses
  ## with a diagnostic that says so, and nothing is created in its place.
  if relativeTarget.isAbsolute:
    raise newException(DependencyLinkError, "dependency link " & link &
      ": a store link names its target relatively, not " & relativeTarget)
  when defined(windows):
    # Not ``std/os.createSymlink``: on Windows it fixes the link's kind (file
    # or directory) by testing the target against the CURRENT directory,
    # which is wrong for every relative target, and a directory reached
    # through a file symbolic link cannot be entered. The kind is the
    # target's, resolved from the link's own directory, as
    # ``repro_local_store``'s ``recreateSymlink`` does.
    const symbolicLinkFlagDirectory = 1'i32
    const symbolicLinkFlagAllowUnprivilegedCreate = 2'i32
    let native = relativeTarget.replace('/', '\\')
    let toDirectory = dirExists(parentDir(link) / native)
    let flag = symbolicLinkFlagAllowUnprivilegedCreate or
      (if toDirectory: symbolicLinkFlagDirectory else: 0'i32)
    var wTarget = newWideCString(native)
    var wLink = newWideCString(link)
    try:
      if createSymbolicLinkW(wLink, wTarget, flag) == 0:
        raiseOSError(osLastError(), link & " -> " & relativeTarget)
    except OSError as err:
      raise newException(DependencyLinkError, "cannot create the symbolic " &
        "link " & link & " -> " & relativeTarget & " inside the store: " &
        err.msg & ". A store realisation links its dependencies with " &
        "relative symbolic links, and Windows creates those without " &
        "elevation only with Developer Mode enabled (Settings > System > " &
        "For developers > Developer Mode). Enable Developer Mode and run " &
        "the command again; reprobuild never copies a dependency into the " &
        "store instead")
  else:
    try:
      createSymlink(relativeTarget, link)
    except OSError as err:
      raise newException(DependencyLinkError, "cannot create the " &
        "dependency link " & link & " -> " & relativeTarget & ": " & err.msg)

proc removeDependencyLink*(link: string) =
  ## Unlink ``link`` without following it. Only ever called on an entry
  ## `isDependencyLinkEntry` accepted.
  removePathNoFollow(link)

proc linkMatches(link, expected: string; relative: bool): bool =
  if relative:
    dependencyLinkTargetText(link) == normalizedTargetText(expected)
  else:
    let has = resolvedDependencyRoot(link)
    has.len > 0 and samePathText(has, expected)

proc inspectDependencyLinks*(repoRoot: string;
                             expected: openArray[DependencyLink];
                             relative = false): seq[DependencyLinkFinding] =
  ## Compare ``<repoRoot>/.repro/deps/`` with ``expected``: every missing,
  ## stale and extra link, and every entry that is not a link. Reads only.
  ## ``relative`` compares the link text (a store realisation); otherwise
  ## the resolved absolute target (a repository).
  let dir = dependencyLinksDir(repoRoot)
  var named: seq[string]
  for want in expected:
    named.add(want.name)
    let link = dir / want.name
    if isDependencyLinkEntry(link):
      if not linkMatches(link, want.target, relative):
        result.add(DependencyLinkFinding(kind: dlfStale, name: want.name,
          link: link,
          has: (if relative: dependencyLinkTargetText(link)
                else: resolvedDependencyRoot(link)),
          expected: want.target))
    elif fileExists(link) or dirExists(link):
      result.add(DependencyLinkFinding(kind: dlfNotALink, name: want.name,
        link: link, expected: want.target))
    else:
      result.add(DependencyLinkFinding(kind: dlfMissing, name: want.name,
        link: link, expected: want.target))
  if dirExists(dir):
    var entries: seq[string]
    for kind, entry in walkDir(dir):
      entries.add(entry)
    entries.sort()
    for entry in entries:
      let name = extractFilename(entry)
      if name in named:
        continue
      if isDependencyLinkEntry(entry):
        result.add(DependencyLinkFinding(kind: dlfExtra, name: name,
          link: entry,
          has: (if relative: dependencyLinkTargetText(entry)
                else: resolvedDependencyRoot(entry))))
      else:
        result.add(DependencyLinkFinding(kind: dlfNotALink, name: name,
          link: entry))

proc describeFinding*(finding: DependencyLinkFinding;
                      repoRoot = ""): string =
  ## One line naming the link, the target it has and the target expected.
  let shown =
    if repoRoot.len > 0:
      DependencyLinksRelDir & "/" & finding.name
    else: finding.link
  case finding.kind
  of dlfMissing:
    shown & " is missing; expected " & finding.expected
  of dlfStale:
    shown & " points at " & finding.has & "; expected " & finding.expected
  of dlfExtra:
    shown & " points at " & finding.has &
      " but names no dependency of the recipe"
  of dlfNotALink:
    shown & " is not a link (" & finding.link &
      "); only links reprobuild made belong in " & DependencyLinksRelDir

proc reconcileDependencyLinks*(repoRoot: string;
                               expected: openArray[DependencyLink];
                               relative = false):
    seq[DependencyLinkFinding] =
  ## Bring ``<repoRoot>/.repro/deps/`` to exactly ``expected``: create a
  ## missing link, replace a stale one, remove a link for a dependency no
  ## longer named. An entry that is not a link is refused with a
  ## ``DependencyLinkError`` naming it, and never deleted. Returns what was
  ## changed. ``relative`` makes store links (``createStoreDependencyLink``),
  ## otherwise repository links.
  for want in expected:
    let problem = dependencyLinkNameProblem(want.name)
    if problem.len > 0:
      raise newException(DependencyLinkError, "dependency name \"" &
        want.name & "\" " & problem & ", so it cannot name an entry of " &
        dependencyLinksDir(repoRoot))
  let findings = inspectDependencyLinks(repoRoot, expected, relative)
  for finding in findings:
    if finding.kind == dlfNotALink:
      raise newException(DependencyLinkError, "refusing to replace " &
        finding.link & ": it is not a link, and " & DependencyLinksRelDir &
        " holds only links reprobuild made. Move it out of the way; " &
        "nothing was changed")
  if findings.len == 0:
    return
  createDir(dependencyLinksDir(repoRoot))
  for finding in findings:
    case finding.kind
    of dlfExtra:
      removeDependencyLink(finding.link)
    of dlfStale, dlfMissing:
      if finding.kind == dlfStale:
        removeDependencyLink(finding.link)
      if relative:
        createStoreDependencyLink(finding.link, finding.expected)
      else:
        createRepositoryDependencyLink(finding.link, finding.expected)
    of dlfNotALink:
      discard
  findings

proc dependencyRootFromLinks*(startDir, name: string;
                              maxLevels = 16): string =
  ## The root of dependency ``name`` for code under ``startDir``: the target
  ## of `.repro/deps/<name>` in ``startDir`` or the nearest ancestor that
  ## holds one (a recipe may sit below its repository root). "" when none
  ## does. The search ends at the repository root (the first directory that
  ## holds `.git`): a link is the resolution of ITS repository's develop
  ## overrides and lock, so an enclosing repository's link (a workspace root
  ## holding the repository) never answers for it.
  if dependencyLinkNameProblem(name).len > 0 or startDir.len == 0:
    return ""
  # Only a relative directory asks for the current one: a recipe's
  # compile-time evaluation (the Nim VM) cannot.
  var dir = if startDir.isAbsolute: startDir else: absolutePath(startDir)
  for _ in 0 ..< maxLevels:
    let link = dependencyLinksDir(dir) / name
    if isDependencyLinkEntry(link):
      let root = resolvedDependencyRoot(link)
      if root.len > 0:
        return normalizedPath(root)
    if dirExists(dir / ".git") or fileExists(dir / ".git"):
      break
    let parent = parentDir(dir)
    if parent.len == 0 or parent == dir:
      break
    dir = parent
  ""

proc setTreeWritable(root: string; writable: bool) =
  ## Add or remove write permission on ``root`` and every entry below it,
  ## never following a link (a link's own mode is meaningless, and following
  ## one would change a tree that is not ours).
  proc apply(path: string; isDir: bool) =
    var perms = getFilePermissions(path)
    if writable:
      perms.incl(fpUserWrite)
    else:
      perms.excl({fpUserWrite, fpGroupWrite, fpOthersWrite})
    when defined(windows):
      # Windows maps the write bits to FILE_ATTRIBUTE_READONLY, which on a
      # directory does not stop writes inside it: only files are marked.
      if not isDir:
        setFilePermissions(path, perms)
    else:
      setFilePermissions(path, perms)
  if symlinkExists(root) or isDirectoryJunction(root):
    return
  if fileExists(root):
    apply(root, false)
    return
  if not dirExists(root):
    return
  # A directory must be writable before its entries can be changed, and is
  # made read-only only after them.
  if writable:
    apply(root, true)
  for kind, entry in walkDir(root):
    case kind
    of pcDir: setTreeWritable(entry, writable)
    of pcFile: apply(entry, false)
    of pcLinkToDir, pcLinkToFile: discard
  if not writable:
    apply(root, true)

proc makeTreeReadOnly*(root: string) =
  ## Mark a store realisation read-only: every file and directory loses its
  ## write permission (on Windows, every file gets the read-only attribute).
  setTreeWritable(root, false)

proc makeTreeWritable*(root: string) =
  ## Undo ``makeTreeReadOnly`` so the tree can be removed.
  setTreeWritable(root, true)

proc dependencyEnvFromLinks*(repoRoot: string): seq[(string, string)] =
  ## ``REPRO_DEP_<NAME>=<resolved root>`` for each link in
  ## ``<repoRoot>/.repro/deps/``, sorted by variable name. Reads only.
  let dir = dependencyLinksDir(repoRoot)
  if not dirExists(dir):
    return
  for kind, entry in walkDir(dir):
    if not isDependencyLinkEntry(entry):
      continue
    let root = resolvedDependencyRoot(entry)
    if root.len > 0:
      result.add((dependencyEnvVarName(extractFilename(entry)),
        normalizedPath(root)))
  result.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
