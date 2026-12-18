## repro_core/workspace_siblings.nim
##
## WHERE IS THE WORKSPACE SIBLING NAMED ``<name>``? -- the one answer every
## part of reprobuild gives when a recipe names another project of its
## workspace by its bare name:
##
##   * a recipe's declared packages (the nested ``uses: "<name>"`` form), whose
##     root and ``src`` go on every compile of the recipe
##     (``declaredPackageRoots`` in ``repro_interface_artifacts``, and the
##     ``internal resolve-package`` verb a recipe's macro expansion calls);
##   * the workspace-producer import, which imports a sibling project's
##     ``repro.nim`` for a ``uses:`` selector at macro expansion
##     (``workspaceProducerLocation`` in the project DSL);
##   * the command line's ``<pkg>:<target>`` selector (``findSiblingProjectFile``
##     in ``repro_cli_support``).
##
## Each of them used to walk the directories with its own loop, and the loops
## had drifted: the package resolver probed only the direct sibling
## ``../<name>``, while the other two walked up the ancestors. A recipe deep in
## its repository (``reproos/repro/workflows.nim``) then had its producer
## imported from the workspace root while the package declaration of the same
## name put nothing on its compile path. They now all call
## ``nearestWorkspaceSibling``.
##
## The rule: starting at the directory that holds the naming file, probe
## ``<ancestor>/<name>`` for each PROPER ancestor, nearest first, at most
## ``MaxWorkspaceSiblingDepth`` levels; the first that is a directory is the
## sibling. The first probe is the direct-sibling convention
## (``../<name>`` beside the repository); walking further up finds a project
## checked out at the workspace root from a file several directories below
## it. A closer directory of that name always shadows a farther one, and a
## directory that is found is the answer even when it holds no project file:
## one name resolves to one directory for every caller, and a caller that
## needs a ``repro.nim`` there reports its absence rather than walking past
## it to a different checkout.
##
## The walk never leaves the WORKSPACE. When an ancestor of the naming file
## (the file's own directory included) is a workspace root -- it carries
## ``repro-workspace.toml`` or ``.repro/workspace-state.toml``, or one of
## their retired names (``workspace_root.nim``) -- the last probe is
## ``<workspace root>/<name>``: a directory above the workspace root is
## outside it, so a checkout kept there (``~/foo`` beside ``~/ws-x/``) is
## never a sibling of a recipe inside ``~/ws-x``, however its name matches.
## Without the bound a build's result depended on whatever happened to be
## checked out in the home directory: an unrelated recipe found there was
## folded into the solve and its version ranges conflicted with the
## workspace's committed lock. A recipe with no workspace root above
## it (a standalone clone kept beside its siblings) keeps the unbounded walk:
## there is no workspace for a directory to be outside of.
##
## PURE: file- and directory-existence checks and nothing else. No daemon, no lock, no
## process. It runs inside the compiler's VM during a recipe's macro
## expansion as well as in the engine, so it must stay callable from both.

import std/[os, strutils, tables]
from ./paths import extendedPath
from ./workspace_root import SettingsFileName, RetiredSettingsFileName,
  StateFileName, RetiredStateFileName

const MaxWorkspaceSiblingDepth* = 16
  ## How many ancestors the walk probes. Bounds the walk on a pathological
  ## path; a real workspace is a handful of levels deep.

type WorkspaceSibling* = tuple
  ## A resolved sibling: ``dir`` is the sibling's directory and
  ## ``workspaceRoot`` the ancestor it was found under (the directory that
  ## holds the naming project and the sibling side by side). Both are empty
  ## when nothing resolved.
  workspaceRoot, dir: string

proc isWorkspaceSiblingName*(name: string): bool =
  ## Whether ``name`` can name a sibling at all: non-empty, one path component
  ## (no ``/``, ``\`` or ``:``), and not ``.`` or ``..``. A name that fails
  ## this never reaches the file system.
  if name.len == 0 or name == "." or name == "..":
    return false
  for ch in name:
    if ch == '/' or ch == '\\' or ch == ':':
      return false
  true

proc siblingDirExists(path: string): bool =
  when nimvm:
    dirExists(path)
  else:
    dirExists(extendedPath(path))

proc siblingMarkerExists(path: string): bool =
  when nimvm:
    fileExists(path)
  else:
    fileExists(extendedPath(path))

const WorkspaceRootMarkerFiles = [
  SettingsFileName, RetiredSettingsFileName,
  ".repro" / StateFileName, ".repro" / RetiredStateFileName]
  ## The files that make a directory a workspace root for the walk's bound:
  ## the settings file and the state file, current and retired names, as
  ## ``workspace_root.discoverWorkspaceRoot`` reads them (its manifest-checkout
  ## and committed-lock tiers are not bounds here: a committed ``repro.lock``
  ## marks every member repository, which would forbid the direct-sibling
  ## convention altogether).

proc siblingWalkBoundary*(anchorDir: string): string =
  ## The directory the sibling walk from ``anchorDir`` may not probe above:
  ## the workspace root that encloses it, or empty when none does: the
  ## nearest of ``anchorDir`` and its ancestors carrying a marker file
  ## (``WorkspaceRootMarkerFiles``). ``$REPRO_WORKSPACE_CONFIG`` is NOT
  ## consulted, unlike ``discoverWorkspaceRoot``: this answer is computed
  ## both by the engine and inside a recipe compile's VM, whose environments
  ## differ, and the two must bound the walk identically. The boundary is a
  ## directory on the walk's own ``parentDir`` chain, so the walk recognises
  ## it by string equality whatever the spelling of ``anchorDir``. A marked directory inside another
  ## directory's ``.repro/`` (a manifest-layer checkout) is that workspace's
  ## state, never a root of its own, and the walk passes it.
  if anchorDir.len == 0:
    return ""
  var dir = anchorDir
  for _ in 0 ..< 64:
    var marked = false
    for marker in WorkspaceRootMarkerFiles:
      if siblingMarkerExists(dir / marker):
        marked = true
        break
    let insideState = (DirSep & ".repro" & DirSep) in (dir & $DirSep) or
      "/.repro/" in (dir.replace('\\', '/') & "/")
    if marked and not insideState:
      return dir
    let parent = dir.parentDir
    if parent.len == 0 or parent == dir:
      return ""
    dir = parent
  ""

proc nearestWorkspaceSibling*(anchorDir, name: string): WorkspaceSibling =
  ## The sibling ``name`` of the project whose naming file sits in
  ## ``anchorDir``, by the rule in the module documentation. ``anchorDir`` is
  ## used as given (pass an absolute directory: a relative one is walked only
  ## as far as its own components reach). Empty when ``name`` is not a
  ## sibling name or no ancestor holds a directory of that name, and when
  ## the only one is above the enclosing workspace root.
  if anchorDir.len == 0 or not isWorkspaceSiblingName(name):
    return
  # The last ancestor the walk may probe beside: the workspace root, when
  # there is one. Empty means no bound.
  let boundary = siblingWalkBoundary(anchorDir)
  var dir = anchorDir
  for _ in 0 ..< MaxWorkspaceSiblingDepth:
    if boundary.len > 0 and dir == boundary:
      return
    let parent = dir.parentDir
    if parent.len == 0 or parent == dir:
      return
    let candidate = parent / name
    if siblingDirExists(candidate):
      return (workspaceRoot: parent, dir: candidate)
    dir = parent

# ---------------------------------------------------------------------------
# Another checkout of the same repository.
#
# A sibling's ``uses:`` that names the project being solved or compiled is a
# BACK-EDGE of a cycle. Discovery runs from the SIBLING's directory, so it
# lands on whatever directory of that name sits beside the sibling -- and when
# the root is a linked worktree or a second clone, that is another checkout of
# the root's own repository, at another revision. Reading its recipe makes a
# solve (or a provider compile) of revision X take revision Y's constraints:
# UNSAT when X raised a floor Y caps, a wrong lock otherwise. Both the engine's lock fold and the
# DSL's compile-time producer import ask ``isAnotherCheckoutOf`` and resolve
# such a directory to the root instead, so the two cannot disagree.
#
# Like the walk above it reads files only (``.git``, ``commondir``, the
# repository ``config``) and starts no ``git``: it runs in the compiler's VM.
# ---------------------------------------------------------------------------

proc siblingFileExists(path: string): bool =
  when nimvm:
    fileExists(path)
  else:
    fileExists(extendedPath(path))

proc siblingReadFile(path: string): string =
  when nimvm:
    readFile(path)
  else:
    readFile(extendedPath(path))

proc checkoutTopOf*(dir: string): string =
  ## The top of the git checkout that contains ``dir`` (``dir`` itself or its
  ## nearest ancestor holding a ``.git`` directory or file), or empty.
  var cursor = normalizedPath(dir)
  for _ in 0 ..< 64:
    if cursor.len == 0:
      return ""
    let marker = cursor / ".git"
    if siblingDirExists(marker) or siblingFileExists(marker):
      return cursor
    let parent = cursor.parentDir
    if parent.len == 0 or parent == cursor:
      return ""
    cursor = parent
  ""

proc commonGitDirOf*(top: string): string =
  ## The COMMON git directory of the checkout whose top is ``top``: its own
  ## ``.git`` directory, or, for a linked worktree (``.git`` is a file naming
  ## ``gitdir: <repo>/.git/worktrees/<name>``), the directory that worktree
  ## directory's ``commondir`` names. Empty when it cannot be read.
  let marker = top / ".git"
  if siblingDirExists(marker):
    return normalizedPath(marker)
  if not siblingFileExists(marker):
    return ""
  var gitDir = ""
  for line in siblingReadFile(marker).splitLines():
    let stripped = line.strip()
    if stripped.startsWith("gitdir:"):
      gitDir = stripped["gitdir:".len .. ^1].strip()
      break
  if gitDir.len == 0:
    return ""
  if not gitDir.isAbsolute:
    gitDir = top / gitDir
  gitDir = normalizedPath(gitDir)
  let commonFile = gitDir / "commondir"
  if siblingFileExists(commonFile):
    var common = siblingReadFile(commonFile).strip()
    if common.len > 0:
      if not common.isAbsolute:
        common = gitDir / common
      return normalizedPath(common)
  gitDir

proc remoteIdentityOf*(url: string): string =
  ## A comparable spelling of the repository a remote URL names, or empty
  ## when the URL cannot name one repository independently of where it is
  ## read. ``https://h/o/r.git``, ``ssh://git@h/o/r`` and ``git@h:o/r`` are
  ## one repository: the scheme and the userinfo are dropped, an scp-like
  ## ``host:path`` is folded to ``host/path``, the host is lower-cased, and a
  ## trailing ``/`` or ``.git`` is dropped. A port is kept, so
  ## ``ssh://h:22/o/r`` is not matched to ``h:o/r``; a false "different" only
  ## leaves the old resolution in place, while a false "same" would resolve
  ## a different repository to the root.
  ##
  ## The scp-like form is git's rule (https://git-scm.com/docs/git-clone#_git_urls):
  ## a colon before the first slash, and not a Windows drive letter. An
  ## absolute local path (or ``file://`` URL) is kept as a path. A RELATIVE
  ## local path is empty: git reads it against the repository that holds it,
  ## so the same text in two repositories names two different ones.
  proc withoutRepoSuffix(text: string): string =
    result = text
    while result.endsWith("/"):
      result.setLen(result.len - 1)
    if result.toLowerAscii().endsWith(".git"):
      result.setLen(result.len - ".git".len)
  var value = url.strip()
  if value.len >= 2 and value[0] == '"' and value[^1] == '"':
    value = value[1 ..< value.len - 1].strip()
  if value.len == 0:
    return ""
  let scheme = value.find("://")
  let colon = value.find(':')
  let slash = value.find('/')
  let driveLetter = colon == 1 and value[0] in {'a'..'z', 'A'..'Z'}
  if scheme >= 0:
    # ``file:///srv/r.git`` leaves an absolute path, handled below as one.
    value = value[scheme + 3 .. ^1]
  elif colon > 0 and (slash < 0 or colon < slash) and not driveLetter:
    # scp-like ``[user@]host:path``.
    value = value[0 ..< colon] & "/" & value[colon + 1 .. ^1]
  elif value.startsWith("/") or value.startsWith("\\") or driveLetter:
    return withoutRepoSuffix(value.replace('\\', '/'))
  else:
    return ""
  if value.startsWith("/"):
    return withoutRepoSuffix(value)
  # ``[userinfo@]host[:port]/path``: drop the userinfo, lower-case the host.
  let hostEnd = block:
    let s = value.find('/')
    if s >= 0: s else: value.len
  let at = if hostEnd > 0: value.rfind('@', 0, hostEnd - 1) else: -1
  if at >= 0:
    value = value[at + 1 .. ^1]
  let hostLen = block:
    let s = value.find('/')
    if s >= 0: s else: value.len
  withoutRepoSuffix(value[0 ..< hostLen].toLowerAscii() & value[hostLen .. ^1])

proc readRemoteIdentities(commonDir: string): seq[string] =
  ## ``remoteIdentitiesOf``, read from the file every time.
  let config = commonDir / "config"
  if not siblingFileExists(config):
    return @[]
  var inRemote = false
  for raw in siblingReadFile(config).splitLines():
    let line = raw.strip()
    if line.startsWith("["):
      # Section names are case-insensitive in git's config syntax
      # (https://git-scm.com/docs/git-config#_syntax).
      inRemote = line.toLowerAscii().startsWith("[remote ")
      continue
    if inRemote:
      let eq = line.find('=')
      if eq > 0 and line[0 ..< eq].strip().toLowerAscii() == "url":
        let identity = remoteIdentityOf(line[eq + 1 .. ^1])
        if identity.len > 0 and identity notin result:
          result.add(identity)

var vmRemoteIdentities {.compileTime.}: Table[string, seq[string]]
  ## The answers ``remoteIdentitiesOf`` has given in this compile, by the
  ## common git directory it was asked about. Compile time only.

proc remoteIdentitiesOf*(commonDir: string): seq[string] =
  ## The identities (``remoteIdentityOf``) of every remote URL the
  ## repository's ``config`` declares. Every remote, not only ``origin``: a
  ## fork-based checkout names its canonical remote after the upstream.
  ##
  ## In the compiler's VM each directory's answer is read once per compile
  ## and kept. A recipe's ``uses:`` entries are resolved inside one
  ## ``package`` expansion, which the VM runs under a fixed loop budget
  ## (``--maxLoopIterationsVM``, 10 million by default), and the DSL asks
  ## ``isAnotherCheckoutOf`` for every sibling it resolves, so the ROOT's
  ## config was parsed again for each of them: with codetracer's 4.5 KB
  ## config (37 submodule sections) and its 35 workspace siblings that was
  ## where the budget ran out. A repository's config does not change during
  ## a compile, so the kept answer is the one a fresh read would give. The
  ## engine (outside the VM) reads the file every time, as it always did: a
  ## long-lived process can see a config change.
  when nimvm:
    if commonDir in vmRemoteIdentities:
      return vmRemoteIdentities[commonDir]
    result = readRemoteIdentities(commonDir)
    vmRemoteIdentities[commonDir] = result
  else:
    # `result =`, not a trailing expression: the `when nimvm` branch above
    # is a statement, and a value left at the end of this branch is
    # dropped without a diagnostic.
    result = readRemoteIdentities(commonDir)

proc isAnotherCheckoutOf*(candidate, root: string): bool =
  ## Whether ``candidate`` is a DIFFERENT checkout of the repository the
  ## project at ``root`` belongs to, holding the project at the same path
  ## within it: a linked worktree that shares ``root``'s common git directory,
  ## or a clone with a remote that names the same repository. Both are
  ## directories (a project's directory, not a recipe file); pass absolute
  ## paths.
  ##
  ## A directory that only carries the root's NAME and is a different
  ## repository is not one, and neither is a different project kept elsewhere
  ## in the same repository.
  if candidate.len == 0 or root.len == 0 or
      not siblingDirExists(candidate) or not siblingDirExists(root):
    return false
  let candidateAbs = normalizedPath(candidate)
  let rootAbs = normalizedPath(root)
  if candidateAbs == rootAbs:
    return false
  let candidateTop = checkoutTopOf(candidateAbs)
  let rootTop = checkoutTopOf(rootAbs)
  if candidateTop.len == 0 or rootTop.len == 0 or candidateTop == rootTop:
    return false
  if relativePath(candidateAbs, candidateTop) != relativePath(rootAbs, rootTop):
    return false
  let candidateCommon = commonGitDirOf(candidateTop)
  let rootCommon = commonGitDirOf(rootTop)
  if candidateCommon.len > 0 and candidateCommon == rootCommon:
    return true
  if candidateCommon.len == 0 or rootCommon.len == 0:
    return false
  let rootRemotes = remoteIdentitiesOf(rootCommon)
  for identity in remoteIdentitiesOf(candidateCommon):
    if identity in rootRemotes:
      return true
  false
